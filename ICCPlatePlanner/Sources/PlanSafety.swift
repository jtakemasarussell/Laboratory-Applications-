import SwiftUI
import AppKit
import Compression

// MARK: - Never losing a plan
//
// Three safety nets, whatever goes wrong:
//  1. Every exported workbook carries the whole plan inside it (a custom XML part, the standard Office place
//     for an app's own data: Excel keeps it and never shows it). Open Plate… reads it straight back.
//  2. A history of the plan: a dated copy is kept as you work, and always before anything replaces the plan
//     (opening a plate, a new experiment, clearing, restoring), before quitting, at every export, and whenever
//     another copy of the app has changed the saved plan. Restore Earlier Plan… brings any of them back.
//  3. A saved plan that cannot be read at launch is kept (state.unreadable-…), never written over.

// MARK: the plan inside the workbook

let planNamespace = "urn:lab.icc.plateplanner:plan"

/// The custom XML part holding the plan (the plate file's JSON, base64 so nothing in it can break the XML).
func planXML(_ plate: Data) -> String {
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<iccPlatePlan xmlns=\"\(planNamespace)\" version=\"1\">"
        + plate.base64EncodedString(options: [.lineLength76Characters]) + "</iccPlatePlan>"
}

/// The plan carried inside an exported workbook, or nil if it has none (exported by an older version, or not
/// one of this app's workbooks).
func planInWorkbook(_ xlsx: Data) -> Experiment? {
    guard let entries = try? ZipReader(xlsx).entries() else { return nil }
    for (name, data) in entries where name.hasPrefix("customXml/item") && !name.contains("Props") && name.hasSuffix(".xml") {
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains(planNamespace) else { continue }
        let reader = PlanTextReader()
        let p = XMLParser(data: data)
        p.shouldProcessNamespaces = true
        p.delegate = reader
        p.parse()
        let b64 = reader.text.filter { !$0.isWhitespace }
        if let plate = Data(base64Encoded: b64), let e = try? decodePlate(plate) { return e }
    }
    return nil
}

private final class PlanTextReader: NSObject, XMLParserDelegate {
    var text = ""
    private var inside = false
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        if name == "iccPlatePlan" { inside = true }
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "iccPlatePlan" { inside = false }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { if inside { text += string } }
}

/// Reads a zip archive (an .xlsx): entries stored as they are, or compressed the way Excel saves them.
struct ZipReader {
    let data: Data
    init(_ data: Data) { self.data = data }

    private func u16(_ o: Int) -> Int { Int(data[data.startIndex + o]) | Int(data[data.startIndex + o + 1]) << 8 }
    private func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

    func entries() throws -> [(String, Data)] {
        let bad = NSError(domain: "ICCPlatePlanner", code: 2, userInfo: [NSLocalizedDescriptionKey: "That file is not a readable workbook."])
        guard data.count > 22 else { throw bad }
        // the end of the central directory, searched for from the back
        var eocd = -1
        var i = data.count - 22
        while i >= max(0, data.count - 66_000) {
            if u32(i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw bad }
        let count = u16(eocd + 10)
        var at = u32(eocd + 16)
        var out: [(String, Data)] = []
        for _ in 0..<count {
            guard at + 46 <= data.count, u32(at) == 0x0201_4b50 else { throw bad }
            let method = u16(at + 10)
            let packed = u32(at + 20), size = u32(at + 24)
            let nameLen = u16(at + 28), extraLen = u16(at + 30), commentLen = u16(at + 32)
            let local = u32(at + 42)
            let name = String(decoding: data.subdata(in: (data.startIndex + at + 46)..<(data.startIndex + at + 46 + nameLen)), as: UTF8.self)
            at += 46 + nameLen + extraLen + commentLen
            guard local + 30 <= data.count, u32(local) == 0x0403_4b50 else { continue }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + packed <= data.count else { continue }
            let raw = data.subdata(in: (data.startIndex + start)..<(data.startIndex + start + packed))
            switch method {
            case 0: out.append((name, raw))
            case 8:
                if size == 0 { out.append((name, Data())); continue }
                var buf = Data(count: size)
                let n = buf.withUnsafeMutableBytes { dst in
                    raw.withUnsafeBytes { src in
                        compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                                  src.bindMemory(to: UInt8.self).baseAddress!, packed, nil, COMPRESSION_ZLIB)
                    }
                }
                if n == size { out.append((name, buf)) }
            default: continue
            }
        }
        return out
    }
}

// MARK: the plan's history

struct PlanSnapshot: Codable {
    var date: Date
    var reason: String
    var exp: Experiment
}

/// Dated copies of the plan, kept next to the saved state in History/.
enum PlanHistory {
    static var folder: URL {
        let dir = Store.stateURL.deletingLastPathComponent().appendingPathComponent("History", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static let keep = 120

    /// Keeps a copy of `e` (unless it is empty, or the same as the newest copy).
    @discardableResult
    static func keepCopy(_ e: Experiment, reason: String, force: Bool = false) -> Bool {
        guard !isEmpty(e) else { return false }
        if !force, let newest = list().first, newest.snapshot.exp == e { return false }
        let snap = PlanSnapshot(date: Date(), reason: reason, exp: e)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        let url = folder.appendingPathComponent("plan-\(f.string(from: snap.date)).json")
        guard let d = try? JSONEncoder().encode(snap), (try? d.write(to: url, options: .atomic)) != nil else { return false }
        prune()
        return true
    }

    /// Newest first: the kept copies, and any saved plan that could not be read at launch.
    static func list() -> [(url: URL, snapshot: PlanSnapshot)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let kept: [(url: URL, snapshot: PlanSnapshot)] = files.filter { $0.lastPathComponent.hasPrefix("plan-") && $0.pathExtension == "json" }
            .compactMap { url in
                guard let d = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(PlanSnapshot.self, from: d) else { return nil }
                return (url, s)
            }
        let stateDir = Store.stateURL.deletingLastPathComponent()
        let unreadable: [(url: URL, snapshot: PlanSnapshot)] = ((try? FileManager.default.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("state.unreadable-") }
            .compactMap { url in
                guard let d = try? Data(contentsOf: url), let e = planOnly(d), !isEmpty(e) else { return nil }
                let stamp = Double(url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "state.unreadable-", with: "")) ?? 0
                return (url, PlanSnapshot(date: Date(timeIntervalSince1970: stamp), reason: "A saved plan the app could not fully read at launch", exp: e))
            }
        return (kept + unreadable).sorted { $0.snapshot.date > $1.snapshot.date }
    }

    /// The plan out of a saved-state file, even when its settings or fridge cannot be read.
    static func planOnly(_ d: Data) -> Experiment? {
        struct PlanOnly: Decodable { var exp: Experiment }
        guard let e = try? JSONDecoder().decode(PlanOnly.self, from: d).exp,
              e.wells.count == 96, e.wellText.count == 96, e.wellTags.count == 96, e.leftLabels.count == 8, e.topLabels.count == 12 else { return nil }
        return e
    }

    private static func prune() {
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("plan-") }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for f in files.dropFirst(keep) { try? FileManager.default.removeItem(at: f) }
    }

    /// A plan with nothing in it is not worth keeping.
    static func isEmpty(_ e: Experiment) -> Bool {
        e.wells.allSatisfy { $0 == nil } && e.sets.allSatisfy { $0.primaries.isEmpty && $0.secondaries.isEmpty }
            && e.wellText.allSatisfy { $0.isEmpty } && e.samples.allSatisfy { $0.code.isEmpty && $0.name.isEmpty }
    }

    static func describe(_ e: Experiment) -> String {
        let wells = e.wells.compactMap { $0 }.count
        let samples = e.samples.filter { !$0.code.isEmpty || !$0.name.isEmpty }.count
        return "\(e.sets.count) stain\(e.sets.count == 1 ? "" : "s") · \(wells) well\(wells == 1 ? "" : "s") · \(samples) sample\(samples == 1 ? "" : "s")"
    }

    static func stains(_ e: Experiment) -> String {
        e.sets.prefix(4).map { s in s.primaries.map { markerName($0.name) }.filter { !$0.isEmpty }.joined(separator: " + ") }
            .filter { !$0.isEmpty }.joined(separator: "  ·  ") + (e.sets.count > 4 ? "  ·  …" : "")
    }
}

// MARK: Restore Earlier Plan…

struct PlanHistoryView: View {
    @EnvironmentObject var store: Store
    private let entries = State(initialValue: PlanHistory.list())
    private let picked = State(initialValue: URL?.none)

    var body: some View {
        let list = entries.wrappedValue
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 18)).foregroundColor(Brand.navy)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Restore Earlier Plan").font(.system(size: 15, weight: .bold))
                    Text("A copy of the plan is kept as you work, at every export, and before anything replaces it. Restoring keeps a copy of the current plan too, and Undo brings it back.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if list.isEmpty {
                Text("No earlier plans yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
            } else {
                List(list, id: \.url) { item in
                    let on = picked.wrappedValue == item.url
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.snapshot.date.formatted(date: .abbreviated, time: .shortened)).font(.system(size: 12, weight: .semibold))
                            Text(item.snapshot.reason).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                        .frame(width: 190, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PlanHistory.describe(item.snapshot.exp)).font(.system(size: 12))
                            Text(PlanHistory.stains(item.snapshot.exp)).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .listRowBackground(on ? Brand.mid.opacity(0.18) : Color.clear)
                    .onTapGesture { picked.wrappedValue = item.url }
                    .onTapGesture(count: 2) { restore(item.snapshot) }
                }
                .frame(minHeight: 280)
            }
            HStack {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([PlanHistory.folder]) }
                Spacer()
                Button("Cancel") { store.showHistory = false }.keyboardShortcut(.cancelAction)
                Button("Restore") {
                    if let u = picked.wrappedValue, let s = list.first(where: { $0.url == u })?.snapshot { restore(s) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.wrappedValue == nil)
            }
        }
        .padding(18)
        .frame(width: 640, height: 440)
    }

    private func restore(_ s: PlanSnapshot) {
        store.restorePlan(s.exp, from: s.date)
        store.showHistory = false
    }
}
