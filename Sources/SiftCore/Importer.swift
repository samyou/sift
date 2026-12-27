import Foundation
import AVFoundation

/// A photo or video found on a card or in a folder, with the files that belong to it.
public struct Candidate: Sendable {
    public var main: URL
    public var companions: [URL]
    public var kind: Kind
    public var date: Date
    public var bytes: Int64
    public var fingerprint: String
}

/// A file already copied into the library's private staging folder.
public struct Staged: Sendable {
    public var url: URL
    public var name: String
    public init(url: URL, name: String) { self.url = url; self.name = name }
}

public enum ImportResult: Sendable { case added(Item), duplicate }

public enum Importer {
    static let photoTypes: Set = ["jpg", "jpeg", "heic", "heif", "hif", "png", "tif", "tiff", "webp"]
    static let rawTypes: Set = ["arw", "raf", "dng", "cr2", "cr3", "nef", "rw2", "orf"]
    static let videoTypes: Set = ["mov", "mp4", "m4v", "mts", "m2ts", "avi"]

    public static func fingerprint(name: String, size: Int64, date: Date) -> String {
        "\(name.lowercased())|\(size)|\(Int(date.timeIntervalSince1970))"
    }

    public static func scan(_ folder: URL) async -> [Candidate] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [URL] = []
        while let url = walker.nextObject() as? URL {
            if url.lastPathComponent == "THMBNL" { walker.skipDescendants(); continue } // Sony's video thumbnails
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { files.append(url) }
        }
        var result: [Candidate] = []
        for (_, siblings) in Dictionary(grouping: files, by: { $0.deletingLastPathComponent().path }) {
            for set in await pair(siblings) {
                let v = try? set.main.resourceValues(forKeys: Set(keys))
                let date = v?.contentModificationDate ?? .distantPast
                result.append(Candidate(
                    main: set.main, companions: set.companions, kind: set.kind, date: date,
                    bytes: ([set.main] + set.companions).reduce(0) { $0 + LibraryFolder.size($1) },
                    fingerprint: fingerprint(name: set.main.lastPathComponent, size: Int64(v?.fileSize ?? 0), date: date)))
            }
        }
        return result.sorted { ($0.date, $0.main.path) < ($1.date, $1.main.path) }
    }

    /// Works out which files in one folder belong together.
    public static func pair(_ files: [URL]) async -> [(main: URL, companions: [URL], kind: Kind)] {
        let ext = { (u: URL) in u.pathExtension.lowercased() }
        let stem = { (u: URL) in u.deletingPathExtension().lastPathComponent.lowercased() }
        let xml = files.filter { ext($0) == "xml" }
        var result: [(main: URL, companions: [URL], kind: Kind)] = []
        for (name, set) in Dictionary(grouping: files, by: stem) {
            let photos = set.filter { photoTypes.contains(ext($0)) }.sorted { $0.path < $1.path }
            let raws = set.filter { rawTypes.contains(ext($0)) }
            var videos = set.filter { videoTypes.contains(ext($0)) }
            if let main = photos.first {
                var companions = raws + set.filter { ext($0) == "aae" }
                if let clip = videos.first(where: { ext($0) == "mov" }), await isLiveClip(clip) {
                    companions.append(clip)
                    videos.removeAll { $0 == clip }
                }
                result.append((main, companions, .photo))
                for extra in photos.dropFirst() { result.append((extra, [], .photo)) }
            } else {
                for raw in raws { result.append((raw, [], .photo)) }
            }
            for (i, video) in videos.enumerated() {
                // Sony names the sidecar of C0001.MP4 "C0001M01.XML".
                let side = i == 0 ? xml.filter { stem($0) == name || stem($0).hasPrefix(name + "m0") } : []
                result.append((video, side, .video))
            }
        }
        return result
    }

    static func isLiveClip(_ url: URL) async -> Bool {
        guard let seconds = try? await AVURLAsset(url: url).load(.duration).seconds else { return false }
        return seconds < 6
    }

    public static func checkSpace(_ folder: LibraryFolder, needed: Int64) throws {
        guard let free = folder.freeSpace, free < needed + 500_000_000 else { return }
        let f = ByteCountFormatter()
        throw SiftError("Not enough room: this import needs \(f.string(fromByteCount: needed)) and the library drive has \(f.string(fromByteCount: free)) free.")
    }

    public static func newStage(_ folder: LibraryFolder) throws -> URL {
        let dir = folder.incoming.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func clearStages(_ folder: LibraryFolder) { try? FileManager.default.removeItem(at: folder.incoming) }

    /// Copies one candidate into the library. The source is only ever read.
    public static func add(_ c: Candidate, to folder: LibraryFolder, known: Set<String>) async throws -> ImportResult {
        let stage = try newStage(folder)
        defer { try? FileManager.default.removeItem(at: stage) }
        var staged: [Staged] = []
        var sha = ""
        for file in [c.main] + c.companions {
            let copy = stage.appendingPathComponent(file.lastPathComponent)
            let sum = try LibraryFolder.verifiedCopy(from: file, to: copy)
            if staged.isEmpty {
                sha = sum
                if known.contains(sha) { return .duplicate }
            }
            staged.append(Staged(url: copy, name: file.lastPathComponent))
        }
        return .added(try await commit(staged, kind: c.kind, sha: sha, folder: folder))
    }

    /// Files a staged item under Photos/year/day/device.
    public static func commit(_ staged: [Staged], kind: Kind, sha: String, folder: LibraryFolder) async throws -> Item {
        let main = staged[0]
        let sidecar = staged.first { $0.url.pathExtension.lowercased() == "xml" }?.url
        let info = await Metadata.read(main.url, kind: kind, originalName: main.name, sidecar: sidecar)
        let day = Calendar.current.dateComponents([.year, .month, .day], from: info.captured)
        let dir = String(format: "%@/%04d/%04d-%02d-%02d/%@", LibraryFolder.photos, day.year!, day.year!, day.month!, day.day!, info.device)

        // Cameras restart numbering, so the same name can mean a different photo.
        // Every place the item might later live has to be free.
        let base = (main.name as NSString).deletingPathExtension
        func target(_ s: Staged, _ suffix: String) -> String {
            let n = s.name as NSString
            return "\(dir)/\(n.deletingPathExtension)\(suffix).\(n.pathExtension)"
        }
        var suffix = ""
        var n = 1
        while staged.contains(where: { folder.exists(target($0, suffix)) || folder.exists(LibraryFolder.holdPath(target($0, suffix))) })
                || ["jpg", "jpeg", "heic", "png"].contains(where: { folder.exists("\(dir)/\(base)\(suffix).\($0)") }) {
            n += 1
            suffix = "-\(n)"
        }

        let bytes = staged.reduce(Int64(0)) { $0 + LibraryFolder.size($1.url) }
        var item = Item(path: target(main, suffix), kind: kind, device: info.device, captured: info.captured, bytes: bytes, sha256: sha)
        item.companions = staged.dropFirst().map { target($0, suffix) }
        item.dateIsGuess = info.dateIsGuess
        item.isLog = info.isLog
        item.width = info.width
        item.height = info.height
        for (file, path) in zip(staged, [item.path] + item.companions) {
            let dest = folder.url(path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: file.url, to: dest)
        }
        return item
    }
}
