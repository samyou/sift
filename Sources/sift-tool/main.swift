import Foundation
import SiftCore
import Vision
typealias VNPrint = VNFeaturePrintObservation

// Small command-line harness for trying the engine without the app.
// sift-tool try <source folder> <library folder>
let args = CommandLine.arguments
if args.count >= 4, args[1] == "shrink" {
    // sift-tool shrink <output folder> <jpeg>...  compares HEIC quality settings
    for path in args[3...] {
        let source = URL(fileURLWithPath: path), before = LibraryFolder.size(source)
        for q in [0.5, 0.6, 0.7, 0.8] {
            let out = URL(fileURLWithPath: args[2]).appendingPathComponent("\(source.deletingPathExtension().lastPathComponent)-\(q).heic")
            let ok = Finisher.convert(source, to: out, quality: q)
            print(source.lastPathComponent, q, "\(before / 1024)K -> \(LibraryFolder.size(out) / 1024)K",
                  "\(100 * LibraryFolder.size(out) / max(before, 1))%", "converted \(ok) matches \(Finisher.matches(source, out))")
        }
    }
    exit(0)
}
if args.count == 5, args[1] == "verify" {
    // sift-tool verify <app> <team> <version>  runs the updater's security check
    do { try Update.verify(URL(fileURLWithPath: args[2]), team: args[3], version: args[4]); print("accepted") } catch { print("refused:", error.localizedDescription) }
    exit(0)
}
guard args.count == 4, args[1] == "try" else { print("usage: sift-tool try <source> <library> | shrink <out> <jpeg>..."); exit(1) }
let folder = LibraryFolder(URL(fileURLWithPath: args[3]))
try folder.create()
var catalog = try folder.load()
let start = Date()
var added = 0, duplicates = 0
for c in await Importer.scan(URL(fileURLWithPath: args[2])) where !catalog.seen.contains(c.fingerprint) {
    switch try await Importer.add(c, to: folder, known: Set(catalog.items.map(\.sha256))) {
    case .added(let item): catalog.items.append(item); added += 1
    case .duplicate: duplicates += 1
    }
    catalog.seen.insert(c.fingerprint)
}
print("added \(added), duplicates \(duplicates), \(String(format: "%.1f", -start.timeIntervalSinceNow))s")
let t = Date()
var analyses: [UUID: Analysis] = [:]
let fresh = catalog.items.filter { $0.group == nil }
for item in fresh { analyses[item.id] = await Analyzer.analyze(item, in: folder) }
let grouped = Grouper.group(fresh, analyses)
print("analyzed \(fresh.count) in \(String(format: "%.1f", -t.timeIntervalSinceNow))s")
let ids = Set(grouped.map(\.id))
catalog.items = catalog.items.filter { !ids.contains($0.id) } + grouped
try folder.save(catalog)
var last: VNPrint?
for item in grouped.sorted(by: { ($0.device, $0.captured) < ($1.device, $1.captured) }) {
    let p = analyses[item.id]?.print
    let d = last.flatMap { l in p.map { Grouper.distance(l, $0) } }
    print(item.group!.uuidString.prefix(4), item.isBest ? "*" : " ", item.blurry ? "BLUR" : "    ",
          String(format: "sharp %7.1f score %5.2f dist %5.2f", item.sharpness, item.score, d ?? -1), item.path)
    last = p
}
