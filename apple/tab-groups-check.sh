#!/bin/sh
# The sidebar's grouping rules and folders, tested against the real files. Run it by hand: sh apple/tab-groups-check.sh
set -e
cd "$(dirname "$0")"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cat > "$T/main.swift" <<'S'
import Foundation
struct RepoKey: Hashable { let key: String, name: String }
enum Repos { static func key(for: String) -> RepoKey? { nil } }

var failed = 0, ran = 0
func check(_ what: String, _ ok: Bool) { ran += 1; if !ok { failed += 1; print("FAILED: \(what)") } }
let web = TabGroupID(key: "web", name: "web"), app = TabGroupID(key: "app", name: "app")
let one = TabFolder(id: "1", name: "Suppliers").group, two = TabFolder(id: "2", name: "Email").group
let now = Date()
func m(_ id: Int, _ g: TabGroupID, _ u: TabUrgency = .none, hours: Double = 0, in f: TabGroupID? = nil, watcher: Bool = false) -> TabGroupMember {
    let t = now.addingTimeInterval(-hours * 3600)
    return TabGroupMember(id: id, group: g, urgency: u, lastActivity: t, tier: .of(urgency: u, lastActivity: t, now: now), folder: f, watcher: watcher)
}
func shape(_ t: [TabTierSection]) -> [String] { t.flatMap { x in x.repos.map { "\(x.tier.label)/\($0.group.name):" + $0.ids.map(String.init).joined(separator: ",") } } }

// folders
let mixed = [m(1, web), m(2, app, in: one), m(3, web, hours: 50, in: one), m(4, web, in: one), m(5, web, hours: 50), m(6, app, .needsYou, in: two)]
let tiers = TabGroups.tiers(mixed, folders: [one.key, two.key])
check("folders first, any repo, quiet last", shape(tiers) == ["folders/Suppliers:2,4,3", "folders/Email:6", "active/web:1", "dormant/web:5"])
check("quiet tabs", tiers[0].repos[0].quiet == [3] && tiers[1].repos[0].quiet.isEmpty)
for s in TabGroupSort.allCases {
    check("folders keep their order under \(s)", TabGroups.tiers(mixed, sort: s, folders: [two.key, one.key])[0].repos.map(\.group) == [two, one])
}
check("no folders: as before", shape(TabGroups.tiers([m(1, web), m(2, app, .working), m(3, web, hours: 30)])) == ["active/app:2", "active/web:1", "dormant/web:3"])
check("the watcher stays active while its project's tabs are in a folder",
      shape(TabGroups.tiers([m(9, web, hours: 50, watcher: true), m(1, web, in: one)], folders: [one.key])) == ["folders/Suppliers:1", "active/web:9"])
check("only dormant: no tier headers", !TabGroups.showsTierHeaders(TabGroups.tiers([m(1, web, hours: 30)])))
check("a folder brings the headers", TabGroups.showsTierHeaders(TabGroups.tiers([m(1, web, hours: 30, in: one)])))

// held still under the pointer
let freeze = TabGroupFreeze(tiers)
var later = mixed; later[2] = m(3, web, .working, in: one); later[1] = m(2, app)
check("frozen: nothing moves", shape(TabGroups.tiers(later, folders: [one.key, two.key], frozen: freeze)) == shape(tiers))
check("then it catches up", shape(TabGroups.tiers(later, folders: [one.key, two.key]))[0] == "folders/Suppliers:3,4")

// folds
let open = TabGroups.revealing(active: 3, previous: 1, in: tiers, folded: "filed:folder:1\ntier:filed\nx")
check("going to a quiet tab opens its tier, folder and quiet line", TabGroups.folded(open) == ["x", "quiet:filed:folder:1"])
check("going to a live one leaves the quiet line shut", TabGroups.revealing(active: 2, previous: 1, in: tiers, folded: "") == "")

// order and words
check("urgency order", [TabUrgency.none, .working, .finished, .needsYou].sorted() == [.needsYou, .finished, .working, .none])
check("a question beats a running turn", TabUrgency.of(needsYou: true, working: true, attention: true) == .needsYou)
check("summary", TabUrgency.summary([.needsYou, .finished, .working]) == "1 needs you" && TabUrgency.summary([.needsYou, .needsYou]) == "2 need you"
      && TabUrgency.summary([.finished, .working]) == "1 done" && TabUrgency.summary([.working, .none]) == "")

// the list
var l = TabFolderList()
let a = l.named(" Email ")!, b = l.named("Suppliers")!
check("one folder per name", l.named("email") == a && l.folders.count == 2 && l.named("  ") == nil)
l.move(b.id, by: -1); check("moved up", l.folders.map(\.id) == [b.id, a.id] && !l.canMove(b.id, by: -1) && l.canMove(b.id, by: 1))
l.rename(a.id, to: "Mail"); l.rename(b.id, to: " "); check("renamed", l[a.id]?.name == "Mail" && l[b.id]?.name == "Suppliers")
check("id of its group", TabFolder.id(of: a.group) == a.id && TabFolder.id(of: web) == nil)
l.prune(used: [a.id]); check("an empty folder goes", l.folders.map(\.id) == [a.id] && l[b.id] == nil && l[nil] == nil)

print(failed == 0 ? "tab groups: \(ran) checks passed" : "tab groups: \(failed) of \(ran) FAILED")
exit(failed == 0 ? 0 : 1)
S
xcrun swiftc -swift-version 5 -o "$T/check" "$T/main.swift" macOS/TabGroups.swift macOS/TabFolders.swift
"$T/check"
