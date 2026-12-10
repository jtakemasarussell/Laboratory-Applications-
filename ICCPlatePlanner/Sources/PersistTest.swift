import SwiftUI
import AppKit

/// Development: the plan must survive exporting. A store that saves (to ICC_STATE_DIR, never the real file)
/// gets a plan as a user builds it, is exported for real (workbook written, export window run to its end and
/// closed), the app leaves and comes back to the front, and quits as an update would; then a new store reads
/// the saved file. After every step the plan is compared with what was built.
func persistTest() {
    guard ProcessInfo.processInfo.environment["ICC_STATE_DIR"] != nil else { print("set ICC_STATE_DIR"); return }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    try? FileManager.default.removeItem(at: Store.stateURL)
    let store = Store()
    let host = NSHostingView(rootView: ContentView().environmentObject(store).frame(width: 1360, height: 900))
    let win = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 1360, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    win.contentView = host
    win.orderFrontRegardless()
    store.appActive = true
    func wait(_ t: Double) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
    wait(1.0)
    var failures = 0
    func summary(_ e: Experiment) -> String {
        let combos = e.sets.map { s in s.primaries.map { $0.name }.joined(separator: "+") + "→" + s.secondaries.map { $0.name }.sorted().joined(separator: "+") }
        return "\(e.sets.count) stains [\(combos.joined(separator: " | "))], \(e.wells.compactMap { $0 }.count) wells, \(e.samples.count) samples"
    }
    func same(_ a: Experiment, _ b: Experiment) -> Bool {
        // the plan, ignoring the order secondaries are shown in (they are put in their primaries' order)
        var x = a, y = b
        for k in x.sets.indices { x.sets[k].secondaries.sort { $0.id.uuidString < $1.id.uuidString } }
        for k in y.sets.indices { y.sets[k].secondaries.sort { $0.id.uuidString < $1.id.uuidString } }
        return x == y
    }
    func check(_ step: String, _ got: Experiment, against want: Experiment) {
        let ok = same(got, want)
        if !ok { failures += 1 }
        print(ok ? "PASS" : "FAIL", step, "·", summary(got))
    }

    // 1. a plan as a user builds it: the sample plan, plus a new stain made from the fridge, in the wrong order
    store.exp = sampleExperiment()
    store.addSet()
    let k = store.exp.sets.count - 1
    if let sec = store.library.secondaries.first(where: { $0.name.contains("594") }) { var n = sec; n.id = UUID(); store.exp.sets[k].secondaries.append(n) }
    if let p = store.library.primaries.first(where: { $0.name.lowercased().contains("pitx3") }) { var n = p; n.id = UUID(); store.exp.sets[k].primaries.append(n) }
    for w in [60, 61, 62] { store.exp.wells[w] = store.exp.sets[k].id }
    store.exp.samples.append(Sample(code: "#999", name: "persist test", hasDay0: true, day0: Date(), day: "14"))
    wait(1.5)                       // typing pauses: arranging, the fridge sync and saving settle
    let built = store.exp
    print("built:", summary(built))
    check("on disk after building", loadSaved() ?? Experiment(), against: built)

    // 2. export for real
    let url = URL(fileURLWithPath: NSTemporaryDirectory() + "persist-test.xlsx")
    store.exportTo(url)
    check("right after export", store.exp, against: built)
    wait(1.0)
    ExportScanController.shared.devSkip()
    wait(2.0)                       // the scan ends: confetti, toast, the workbook's flight, the Dock icon
    check("export finished", store.exp, against: built)
    ExportScanController.shared.close()   // Done
    wait(1.0)
    check("export window closed", store.exp, against: built)

    // 3. leave the app (Excel opens the workbook) and come back
    NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
    wait(0.5)
    NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
    wait(2.5)
    check("after leaving and coming back", store.exp, against: built)
    check("on disk after leaving", loadSaved() ?? Experiment(), against: built)

    // 4. quit as an update does, and start again from the saved file
    NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
    wait(0.3)
    let again = Store()
    check("a new launch reads it back", again.exp, against: built)

    // 5. undo and redo across the export still work
    store.undo()
    let undone = store.exp
    store.redo()
    check("undo then redo returns to it", store.exp, against: built)
    print("undo went back one step:", undone != built ? "yes" : "no")

    // 6. the exported workbook carries the plan
    if let d = try? Data(contentsOf: url), let inside = planInWorkbook(d) {
        check("the workbook gives the plan back", inside, against: built)
    } else { failures += 1; print("FAIL the workbook gives the plan back · no plan found inside") }

    // 7. the history kept copies: at launch and at the export
    let kept = PlanHistory.list()
    let reasons = kept.map { $0.snapshot.reason }
    let exported = kept.first { $0.snapshot.reason.hasPrefix("Exported to") }
    print(exported.map { same($0.snapshot.exp, built) } == true ? "PASS" : "FAIL", "the history kept the exported plan ·", reasons.prefix(6).joined(separator: " / "))
    if exported.map({ same($0.snapshot.exp, built) }) != true { failures += 1 }

    // 8. another copy of the app writes the saved file: its plan is kept before this copy writes over it
    var otherPlan = Experiment()
    otherPlan.sets = [StainSet(primaries: [Antibody(name: "OTHER COPY (rab)", company: "", cat: "", dilution: 1000)], secondaries: [])]
    otherPlan.wells[0] = otherPlan.sets[0].id
    struct Other: Encodable { var exp: Experiment; var settings: Settings; var library: Library }
    wait(1.2)
    if let d = try? JSONEncoder().encode(Other(exp: otherPlan, settings: Settings(), library: .seed)) { try? d.write(to: Store.stateURL, options: .atomic) }
    store.writeNow()
    let rescued = PlanHistory.list().first { $0.snapshot.reason == "Saved by another copy of the app" }
    print(rescued.map { $0.snapshot.exp == otherPlan } == true ? "PASS" : "FAIL", "another copy's plan was kept before saving over it")
    if rescued.map({ $0.snapshot.exp == otherPlan }) != true { failures += 1 }

    // 9. restoring an earlier plan, and Undo taking it back
    if let early = PlanHistory.list().first(where: { $0.snapshot.reason == "Saved by another copy of the app" }) {
        store.restorePlan(early.snapshot.exp, from: early.snapshot.date)
        let ok1 = store.exp == otherPlan
        store.undo()
        let ok2 = same(store.exp, built)
        print(ok1 && ok2 ? "PASS" : "FAIL", "restore an earlier plan, then Undo returns to the current one")
        if !(ok1 && ok2) { failures += 1 }
    }

    // 10. plates opened from Finder (double-clicked): each opens the plate that was clicked, not the last one
    let delegate = AppDelegate()
    delegate.store = store
    var plates: [URL] = []
    if let user = ProcessInfo.processInfo.environment["ICC_TEST_PLATE"] { plates.append(URL(fileURLWithPath: user)) }
    let second = URL(fileURLWithPath: NSTemporaryDirectory() + "persist-second.iccplate")
    if let d = try? encodePlate(sampleExperiment()) { try? d.write(to: second) }
    plates.append(second)
    if let first = plates.first { plates.append(first) }      // and back to the first again
    for url in plates {
        delegate.application(NSApp, open: [url])
        wait(0.4)
        if let d = try? Data(contentsOf: url), let want = try? decodePlate(d) {
            let ok = store.exp == want
            if !ok { failures += 1 }
            print(ok ? "PASS" : "FAIL", "opening \(url.lastPathComponent) from Finder shows that plate ·", summary(store.exp))
        }
    }

    // 11. a saved state whose fridge cannot be read: the plan is still recovered, and the file is kept
    let good = sampleExperiment()
    if var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(Other(exp: good, settings: Settings(), library: .seed)))) as? [String: Any] {
        json["library"] = ["primaries": "not a list"]           // something the fridge cannot read
        if let d = try? JSONSerialization.data(withJSONObject: json) { try? d.write(to: Store.stateURL, options: .atomic) }
        let relaunched = Store()
        let ok1 = relaunched.exp == good
        let backups = ((try? FileManager.default.contentsOfDirectory(atPath: Store.stateURL.deletingLastPathComponent().path)) ?? []).filter { $0.hasPrefix("state.unreadable-") }
        let listed = PlanHistory.list().contains { $0.snapshot.reason.hasPrefix("A saved plan the app could not") && $0.snapshot.exp == good }
        print(ok1 ? "PASS" : "FAIL", "an unreadable fridge still gives the plan back ·", summary(relaunched.exp))
        print(!backups.isEmpty && listed ? "PASS" : "FAIL", "the unreadable file is kept and listed in Restore Earlier Plan ·", backups.joined(separator: ", "))
        if !ok1 { failures += 1 }
        if backups.isEmpty || !listed { failures += 1 }
        relaunched.persist = false
    }
    print(failures == 0 ? "ALL PERSISTENCE CHECKS PASSED" : "\(failures) PERSISTENCE CHECKS FAILED")
}

/// The plan as saved on disk, or nil if the file is missing or unreadable.
private func loadSaved() -> Experiment? {
    struct Saved: Decodable { var exp: Experiment }
    guard let d = try? Data(contentsOf: Store.stateURL) else { return nil }
    return (try? JSONDecoder().decode(Saved.self, from: d))?.exp
}

/// Development: Restore Earlier Plan… as it looks, from the history in ICC_STATE_DIR.
func historyShot(_ path: String) {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let store = Store(inMemory: sampleExperiment())
    let host = NSHostingView(rootView: PlanHistoryView().environmentObject(store))
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
    win.appearance = NSAppearance(named: CommandLine.arguments.contains("--dark") ? .darkAqua : .aqua)
    win.contentView = host
    win.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(1.0))
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}
