import Foundation
import KnifeKit

/// Which store this run talks to. A simulator never reaches iCloud unless it is told to, a device does unless it
/// is told not to, and a demo or a test run never can.
///   build setting  CHIEF_CLOUD_STORE = auto | real | fake   (Info.plist ChiefCloudStore)
///   launch         -ChiefCloud real | fake
enum CloudChoice: String {
    case real, fake

    static func pick(arguments: [String], setting: String?, simulator: Bool, sealed: Bool) -> CloudChoice {
        if sealed { return .fake }
        if let i = arguments.firstIndex(of: "-ChiefCloud"), arguments.indices.contains(i + 1),
           let asked = CloudChoice(rawValue: arguments[i + 1]) { return asked }
        if let setting, let built = CloudChoice(rawValue: setting) { return built }
        return simulator ? .fake : .real
    }

    /// `sealed`: a demo scene or a test run.
    static func current(sealed: Bool) -> CloudChoice {
        #if targetEnvironment(simulator)
        let simulator = true
        #else
        let simulator = false
        #endif
        return pick(arguments: ProcessInfo.processInfo.arguments,
                    setting: Bundle.main.object(forInfoDictionaryKey: "ChiefCloudStore") as? String,
                    simulator: simulator, sealed: sealed)
    }

    func make() -> any ChiefCloudStore {
        switch self {
        case .real: return ChiefCloud(role: "ios")
        case .fake: return FakeChiefCloud()
        }
    }
}
