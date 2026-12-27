import Foundation
import CryptoKit

/// The library folder on disk, and the safe file operations everything else uses.
public struct LibraryFolder: Sendable {
    public static let photos = "Photos"
    public static let held = "Held for 30 days"
    public static let google = "For Google Photos"
    public static let holdDays = 30

    public let root: URL
    public init(_ root: URL) { self.root = root.standardizedFileURL }

    var hidden: URL { root.appendingPathComponent(".sift") }
    var catalogURL: URL { hidden.appendingPathComponent("catalog.json") }
    var incoming: URL { hidden.appendingPathComponent("incoming") }
    public func thumbURL(_ id: UUID) -> URL { hidden.appendingPathComponent("thumbs/\(id.uuidString).jpg") }
    public func url(_ path: String) -> URL { root.appendingPathComponent(path) }
    public func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url(path).path) }

    public static func isLibrary(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(".sift/catalog.json").path)
    }

    public func create() throws {
        let fm = FileManager.default
        for dir in [Self.photos, Self.google, Self.held, ".sift/thumbs"] {
            try fm.createDirectory(at: url(dir), withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: catalogURL.path) { try save(Catalog()) }
    }

    // MARK: Catalog

    /// Throws rather than returning an empty catalog, so a damaged file is never overwritten.
    public func load() throws -> Catalog {
        let decoder = JSONDecoder()
        var catalog: Catalog
        do {
            catalog = try decoder.decode(Catalog.self, from: Data(contentsOf: catalogURL))
        } catch {
            throw SiftError("The library's catalog couldn't be read. Your photos are untouched. A backup copy is in .sift/catalog.previous.json. (\(error.localizedDescription))")
        }
        for i in catalog.items.indices { heal(&catalog.items[i]) }
        return catalog
    }

    public func save(_ catalog: Catalog) throws {
        let data = try JSONEncoder().encode(catalog)
        let fm = FileManager.default
        let backup = hidden.appendingPathComponent("catalog.previous.json")
        if fm.fileExists(atPath: catalogURL.path) {
            let old = try Data(contentsOf: catalogURL)
            try old.write(to: backup, options: .atomic)
        }
        try data.write(to: catalogURL, options: .atomic)
    }

    /// If the app was stopped between moving a file and saving, find where the file went.
    func heal(_ item: inout Item) {
        guard !item.gone, !exists(item.path) else { return }
        let heic = Self.replacingExtension(item.home, "heic")
        let hold = Self.holdPath(item.home)
        if exists(item.home) {
            item.path = item.home
            item.heldAt = nil
        } else if exists(heic) {
            item.path = heic
            item.shrunkAt = item.shrunkAt ?? Date()
            item.heldOriginal = exists(hold) ? hold : nil
            item.heldAt = nil
        } else if exists(hold) {
            item.path = hold
            item.heldAt = item.heldAt ?? Date()
        }
        item.companions = item.companions.map { c in
            if exists(c) { return c }
            if exists(Self.holdPath(c)) { return Self.holdPath(c) }
            let back = Self.unholdPath(c)
            return exists(back) ? back : c
        }
    }

    // MARK: Paths

    static func replacingExtension(_ path: String, _ ext: String) -> String {
        ((path as NSString).deletingPathExtension as NSString).appendingPathExtension(ext)!
    }
    static func holdPath(_ path: String) -> String {
        path.hasPrefix(photos + "/") ? held + path.dropFirst(photos.count) : path
    }
    static func unholdPath(_ path: String) -> String {
        path.hasPrefix(held + "/") ? photos + path.dropFirst(held.count) : path
    }

    // MARK: File operations

    /// Moves a file inside the library. Refuses to overwrite.
    func move(_ from: String, _ to: String) throws {
        guard from != to else { return }
        let dest = url(to)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url(from), to: dest)
    }

    public static func size(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    }

    public static func sha256(_ url: URL, uncached: Bool = false) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if uncached { _ = fcntl(handle.fileDescriptor, F_NOCACHE, 1) }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 4 << 20) }), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Copies a file, then reads the copy back from disk and compares checksums.
    @discardableResult
    static func verifiedCopy(from: URL, to: URL) throws -> String {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: to.path) else { throw SiftError("\(to.lastPathComponent) already exists") }
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        let partial = to.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: partial) }
        fm.createFile(atPath: partial.path, contents: nil)

        let input = try FileHandle(forReadingFrom: from)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: partial)
        var hash = SHA256()
        do {
            defer { try? output.close() }
            while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: 4 << 20) }), !chunk.isEmpty {
                hash.update(data: chunk)
                try output.write(contentsOf: chunk)
            }
            try output.synchronize()
        }
        let expected = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard try sha256(partial, uncached: true) == expected else {
            throw SiftError("The copy of \(from.lastPathComponent) didn't match the original")
        }
        copyDates(from: from, to: partial)
        try fm.moveItem(at: partial, to: to)
        return expected
    }

    static func copyDates(from: URL, to: URL) {
        guard let a = try? FileManager.default.attributesOfItem(atPath: from.path) else { return }
        var dates: [FileAttributeKey: Any] = [:]
        dates[.creationDate] = a[.creationDate]
        dates[.modificationDate] = a[.modificationDate]
        try? FileManager.default.setAttributes(dates, ofItemAtPath: to.path)
    }

    /// Uses an instant, space-free clone when the drive supports it, otherwise a verified copy.
    func duplicate(_ from: String, _ to: String) throws {
        let dest = url(to)
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if clonefile(url(from).path, dest.path, 0) == 0 { return }
        try Self.verifiedCopy(from: url(from), to: dest)
    }

    public var freeSpace: Int64? {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let v = try? root.resourceValues(forKeys: keys) else { return nil }
        // External exFAT drives report 0 for the first key.
        return max(v.volumeAvailableCapacityForImportantUsage ?? 0, Int64(v.volumeAvailableCapacity ?? 0))
    }
}
