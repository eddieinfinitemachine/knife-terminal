import AppKit
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import KnifeKit
import SystemConfiguration

/// Chief for iPhone, this Mac's side: Shell → Chief Phone Requests. What happens between iCloud and Chief is in
/// KnifeKit (ChiefBridgeEngine); here is what makes it run in the app: the setting, the timing, sleep and power.
/// Off (the default) starts nothing: no container, no timer, no iCloud call.
@MainActor
final class ChiefBridge {
    static let shared = ChiefBridge()
    /// The second Knife and builds without the iCloud entitlement don't have this at all.
    static var available: Bool { AppModel.syncAllowed }

    private static let roleKey = "chief.phoneRole"
    static var role: TalkMachineRole { UserDefaults.standard.string(forKey: roleKey).flatMap(TalkMachineRole.init) ?? .off }

    private(set) var status = ChiefBridgeStatus.off
    private var runner: Runner?

    func start() {
        let before = runner?.stop(); runner = nil
        guard Self.available, Self.role != .off else { status = .off; return }
        status = .starting
        NSApp.registerForRemoteNotifications()
        runner = Runner(role: Self.role) { [weak self] r, s in
            Task { @MainActor in if self?.runner === r { self?.status = s } }
        }
        runner?.start(after: before)
    }

    func set(_ role: TalkMachineRole) {
        guard role != Self.role else { return }
        UserDefaults.standard.set(role.rawValue, forKey: Self.roleKey)
        start()
    }

    func pushReceived() { runner?.poke() }

    // ─── Everything below is off the main thread ───

    private final class Runner: @unchecked Sendable {
        private let role: TalkMachineRole
        private let report: @Sendable (Runner, ChiefBridgeStatus) -> Void
        private let power = PowerWatch()
        private let lock = NSLock()
        private var work: Task<Void, Never>?, nap: Task<Void, Never>?, poked = false, stopped = false

        init(role: TalkMachineRole, report: @escaping @Sendable (Runner, ChiefBridgeStatus) -> Void) { self.role = role; self.report = report }

        /// `before`: the runner this one replaces. They share a file, so it finishes first.
        @MainActor func start(after before: Task<Void, Never>?) {
            let machine = Manifest.machine
            let t = Task.detached(priority: .utility) { [self] in
                await before?.value
                guard !Task.isCancelled else { return }
                let store = ChiefBridgeFile(url: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent(Instance.supportFolder).appendingPathComponent("chief-bridge.json"))
                let cloud = ChiefCloud(role: "mac")
                if !ChiefBridgeEngine.hasState(in: store) { cloud.forgetToken() } // what it had fetched is gone: fetch it again
                let engine = ChiefBridgeEngine(me: .init(machine: machine, displayName: Self.displayName(role), role: role),
                                               cloud: cloud, chief: ChiefSocket(path: ChiefClient.socketPath), git: ChiefGit(), store: store,
                                               projects: { Self.projects() }, awake: { [power] in power.awake },
                                               log: { CloudSync.log("chief bridge: " + $0) })
                power.start(onSleep: { await Self.beforeSleep(engine, self.role) }, onWake: { [weak self] in self?.poke() })
                async let fresh: Void = keepFresh(engine)
                await loop(engine)
                await fresh
            }
            lock.withLock { work = t }
        }

        func stop() -> Task<Void, Never>? {
            power.stop()
            return lock.withLock { stopped = true; work?.cancel(); nap?.cancel(); return work }
        }

        /// Something changed in iCloud, or the Mac woke up: look now.
        func poke() { lock.withLock { poked = true; nap?.cancel() } }

        private func loop(_ engine: ChiefBridgeEngine) async {
            var last = ChiefBridgeStatus.starting
            while !Task.isCancelled {
                let s = await engine.tick(fetch: lock.withLock { defer { poked = false }; return poked })
                if s != last { CloudSync.log("chief bridge: \(s.line)"); last = s }
                report(self, s)
                let busy = await engine.keepsAwake
                power.hold(busy)
                try? await Task.sleep(for: .seconds(2)) // pushes come in bursts (every tab the other Mac publishes is one)
                if !busy { await rest(8) }
            }
            power.hold(false)
        }

        private func rest(_ seconds: Double) async {
            let t = Task<Void, Never> { try? await Task.sleep(for: .seconds(seconds)) }
            let now = lock.withLock { () -> Bool in nap = t; return poked || stopped }
            if now { t.cancel() }
            await t.value
        }

        /// The main Mac: how fresh its projects are, every 10 minutes.
        private func keepFresh(_ engine: ChiefBridgeEngine) async {
            guard role == .primary else { return }
            try? await Task.sleep(for: .seconds(20)) // let a launch settle
            while !Task.isCancelled {
                var sent = false
                if power.awake {
                    let seen = await ChiefGit.look(at: Self.projects())
                    if !Task.isCancelled { sent = (try? await engine.publish(projects: seen)) != nil }
                }
                try? await Task.sleep(for: .seconds(sent ? 600 : 60))
            }
        }

        private static func beforeSleep(_ engine: ChiefBridgeEngine, _ role: TalkMachineRole) async {
            await engine.willSleep()
            guard role == .primary else { return }
            // the ones worked on last are the ones that changed since the last look
            let seen = await ChiefGit.look(at: projects(), limit: 20, timeout: 2, deadline: Date().addingTimeInterval(3))
            try? await engine.publish(updating: seen)
        }

        /// This Mac's projects, most recently touched first.
        private static func projects() -> [ChiefLocalProject] {
            Projects.list().sorted { $0.t > $1.t }.map { p in
                ChiefLocalProject(name: p.name, path: p.path,
                                  remote: (try? String(contentsOfFile: p.path + "/.git/config", encoding: .utf8)).flatMap(Manifest.originURL(inConfig:)))
            }
        }

        /// What the phone calls this Mac. `defaults write <bundle id> chief.machineName "HQ mini"` overrides it.
        private static func displayName(_ role: TalkMachineRole) -> String {
            if let s = UserDefaults.standard.string(forKey: "chief.machineName"), !s.isEmpty { return s }
            let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
            if name.localizedCaseInsensitiveContains("macbook") { return "MacBook" }
            return name.replacing(#/^.+?['’]s /#, with: "")
        }
    }
}

/// Awake or not, about to sleep, and keeping it from idling to sleep.
///
/// "Awake" has to mean a full wake. In a dark wake (Power Nap, maintenance) the CPU and network are up for a minute and
/// iCloud pushes arrive, so a request could be claimed by a Mac that is about to be gone again. The kernel publishes
/// which parts of the system are powered as "System Capabilities" on IOPMrootDomain: in a dark wake graphics isn't
/// among them. That holds whether or not the display is on and whether or not anyone is at the Mac; "user is active"
/// would be wrong both for the mini, where nobody ever is, and for a MacBook left open on the desk.
private final class PowerWatch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "knife.chief-power")
    private let lock = NSLock()
    private var port: IONotificationPortRef?, notifier: io_object_t = 0, root: io_connect_t = 0
    private var sleepSince: Date?
    private var onSleep: (@Sendable () async -> Void)?, onWake: (@Sendable () -> Void)?
    private var assertion: IOPMAssertionID = 0
    private var closed = false

    var awake: Bool {
        let since = lock.withLock { sleepSince }
        guard let c = Self.capabilities else { return since == nil }
        // from "will sleep" until "has powered on"; should that message ever be missed, a minute of full power says the same
        return c & UInt64(kIOPMSystemCapabilityGraphics) != 0 && (since.map { Date().timeIntervalSince($0) > 60 } ?? true)
    }

    private static var capabilities: UInt64? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return (IORegistryEntryCreateCFProperty(root, "System Capabilities" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.uint64Value
    }

    // IOMessage.h: iokit_common_msg() macros, which Swift doesn't import
    private static let canSleep: UInt32 = 0xE000_0270, willSleep: UInt32 = 0xE000_0280, hasPoweredOn: UInt32 = 0xE000_0300

    func start(onSleep: @escaping @Sendable () async -> Void, onWake: @escaping @Sendable () -> Void) {
        queue.sync {
            guard !closed, root == 0 else { return }
            self.onSleep = onSleep; self.onWake = onWake
            root = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(), &port, { me, _, type, argument in
                guard let me else { return }
                Unmanaged<PowerWatch>.fromOpaque(me).takeUnretainedValue().heard(type, Int(bitPattern: argument))
            }, &notifier)
            if let port { IONotificationPortSetDispatchQueue(port, queue) }
        }
    }

    func stop() {
        queue.sync {
            closed = true
            guard root != 0 else { return }
            IODeregisterForSystemPower(&notifier)
            IOServiceClose(root); root = 0
            if let port { IONotificationPortDestroy(port) }
            port = nil
        }
        hold(false)
    }

    private func heard(_ type: UInt32, _ id: Int) { // on `queue`
        switch type {
        case Self.canSleep: IOAllowPowerChange(root, id)
        case Self.willSleep:
            let first = lock.withLock { defer { sleepSince = sleepSince ?? Date() }; return sleepSince == nil }
            guard first, let onSleep else { IOAllowPowerChange(root, id); return }
            // Sleep waits for this answer: when the work is done, or after 5 seconds.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            let allow: @Sendable () -> Void = { [self] in
                queue.async { if !once.done, self.root != 0 { once.done = true; IOAllowPowerChange(self.root, id) } }
            }
            Task.detached { await onSleep(); allow() }
            queue.asyncAfter(deadline: .now() + 5, execute: allow)
        case Self.hasPoweredOn:
            lock.withLock { sleepSince = nil }
            onWake?()
        default: break
        }
    }

    /// While Chief works for the phone the Mac doesn't idle to sleep, except on a battery that is nearly empty.
    /// A closed lid still sleeps.
    func hold(_ on: Bool) {
        let on = on && !Self.batteryLow
        lock.withLock {
            if on, assertion == 0 {
                var id: IOPMAssertionID = 0
                if IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                               "Chief is working on a request from your phone" as CFString, &id) == kIOReturnSuccess { assertion = id }
            } else if !on, assertion != 0 {
                IOPMAssertionRelease(assertion); assertion = 0
            }
        }
    }

    private static var batteryLow: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return list.contains { source in
            guard let d = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSTypeKey] as? String == kIOPSInternalBatteryType, d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let has = d[kIOPSCurrentCapacityKey] as? Double, let max = d[kIOPSMaxCapacityKey] as? Double, max > 0 else { return false }
            return has / max < 0.2
        }
    }
}
