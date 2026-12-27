import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Carries out keep / maybe / skip on disk. Nothing here deletes a photo:
/// anything removed from Photos goes to the holding folder first.
public enum Finisher {
    public static let quality = 0.8

    public static func apply(_ item: Item, in folder: LibraryFolder, shrink: Bool) throws -> Item {
        var item = item
        guard !item.gone else { return item }
        guard folder.exists(item.path) else { throw SiftError("\(item.name) is missing from the library") }
        switch item.status {
        case .keep:
            try release(&item, folder)
            try restoreOriginal(&item, folder)
            if item.exports.isEmpty || !item.exports.allSatisfy(folder.exists) { try export(&item, folder) }
        case .maybe:
            try release(&item, folder)
            try removeExports(&item, folder)
            if shrink { try self.shrink(&item, folder) }
        case .skip:
            try removeExports(&item, folder)
            try hold(&item, folder)
        case .unreviewed:
            try release(&item, folder)
            try removeExports(&item, folder)
        }
        return item
    }

    // MARK: Holding

    static func hold(_ item: inout Item, _ folder: LibraryFolder) throws {
        guard item.heldAt == nil else { return }
        try restoreOriginal(&item, folder)
        let to = LibraryFolder.holdPath(item.path)
        try folder.move(item.path, to)
        item.path = to
        try moveCompanions(&item, folder, LibraryFolder.holdPath)
        item.heldAt = Date()
    }

    static func release(_ item: inout Item, _ folder: LibraryFolder) throws {
        guard item.heldAt != nil else { return }
        let to = LibraryFolder.unholdPath(item.path)
        try folder.move(item.path, to)
        item.path = to
        try moveCompanions(&item, folder, LibraryFolder.unholdPath)
        item.heldAt = nil
    }

    static func moveCompanions(_ item: inout Item, _ folder: LibraryFolder, _ map: (String) -> String) throws {
        for i in item.companions.indices where folder.exists(item.companions[i]) {
            let to = map(item.companions[i])
            try folder.move(item.companions[i], to)
            item.companions[i] = to
        }
    }

    /// Changing your mind about a shrunk photo brings back the full-quality file while it's still held.
    static func restoreOriginal(_ item: inout Item, _ folder: LibraryFolder) throws {
        guard let original = item.heldOriginal, folder.exists(original) else { return }
        let small = item.path
        try folder.move(original, item.home)
        item.path = item.home
        item.heldOriginal = nil
        item.shrunkAt = nil
        item.bytes = item.originalBytes
        if small != item.home { try? FileManager.default.removeItem(at: folder.url(small)) } // our own smaller copy
    }

    // MARK: Google Photos folder

    static func export(_ item: inout Item, _ folder: LibraryFolder) throws {
        try removeExports(&item, folder)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let base = "\(LibraryFolder.google)/\(f.string(from: item.captured)) \(item.device) \((item.name as NSString).deletingPathExtension)"
        // RAW files and sidecars stay in the library; a Live Photo's clip goes along.
        let files = [item.path] + (item.isLivePhoto ? item.companions.filter { $0.lowercased().hasSuffix(".mov") } : [])
        let targets = { (suffix: String) in files.map { "\(base)\(suffix).\(($0 as NSString).pathExtension)" } }
        var suffix = "", n = 1
        while targets(suffix).contains(where: folder.exists) { n += 1; suffix = "-\(n)" }
        for (from, to) in zip(files, targets(suffix)) {
            try folder.duplicate(from, to)
            item.exports.append(to)
        }
    }

    /// These are duplicates of files we've just confirmed are in the library.
    static func removeExports(_ item: inout Item, _ folder: LibraryFolder) throws {
        for path in item.exports where path.hasPrefix(LibraryFolder.google + "/") && folder.exists(path) {
            try FileManager.default.removeItem(at: folder.url(path))
        }
        item.exports = []
    }

    // MARK: Shrinking

    static func shrink(_ item: inout Item, _ folder: LibraryFolder) throws {
        guard item.kind == .photo, item.isJPEG, !item.shrinkDeclined else { return }
        let source = folder.url(item.path)
        let heic = LibraryFolder.replacingExtension(item.home, "heic")
        let hold = LibraryFolder.holdPath(item.home)
        guard !folder.exists(heic), !folder.exists(hold) else { item.shrinkDeclined = true; return }
        let temp = source.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString).heic")
        defer { try? FileManager.default.removeItem(at: temp) }

        let before = LibraryFolder.size(source)
        guard convert(source, to: temp, quality: quality), matches(source, temp),
              LibraryFolder.size(temp) < before * 9 / 10 else {
            item.shrinkDeclined = true // keep the original as it is
            return
        }
        LibraryFolder.copyDates(from: source, to: temp)
        let after = LibraryFolder.size(temp)
        try FileManager.default.moveItem(at: temp, to: folder.url(heic))
        do { try folder.move(item.path, hold) } catch {
            try? FileManager.default.removeItem(at: folder.url(heic))
            throw error
        }
        item.path = heic
        item.heldOriginal = hold
        item.shrunkAt = Date()
        item.bytes += after - before
    }

    public static func convert(_ from: URL, to: URL, quality: Double) -> Bool {
        guard let source = CGImageSourceCreateWithURL(from as CFURL, nil),
              let dest = CGImageDestinationCreateWithURL(to as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImageFromSource(dest, source, 0, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    /// Opens the new file and checks size, date, camera, location and the picture itself against the original.
    public static func matches(_ a: URL, _ b: URL) -> Bool {
        func facts(_ url: URL) -> [String]? {
            guard let s = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any] else { return nil }
            let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any], tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any]
            let place = (gps?[kCGImagePropertyGPSLatitude] as? Double).map { String(format: "%.4f", $0) } ?? ""
            return ["\(p[kCGImagePropertyPixelWidth] ?? "")", "\(p[kCGImagePropertyPixelHeight] ?? "")",
                    "\(p[kCGImagePropertyOrientation] ?? 1)", "\(exif?[kCGImagePropertyExifDateTimeOriginal] ?? "")",
                    "\(tiff?[kCGImagePropertyTIFFModel] ?? "")", place]
        }
        guard let fa = facts(a), let fb = facts(b), fa == fb,
              let ia = Analyzer.thumbnail(a, 1024), let ib = Analyzer.thumbnail(b, 1024) else { return false }
        // The JPEG and HEIC decoders can round a preview's height differently (683 vs 682 for a 3:2 photo),
        // so both are drawn at one exact size before comparing.
        guard abs(ia.width - ib.width) <= 1, abs(ia.height - ib.height) <= 1 else { return false }
        let ga = Analyzer.gray(ia, width: ia.width, height: ia.height), gb = Analyzer.gray(ib, width: ia.width, height: ia.height)
        let total = zip(ga, gb).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(ga.count) < 3
    }

    // MARK: Emptying

    public static func heldBytes(_ item: Item, _ folder: LibraryFolder) -> Int64 {
        var paths: [String] = []
        if item.heldAt != nil, !item.gone { paths += [item.path] + item.companions }
        if let o = item.heldOriginal { paths.append(o) }
        return paths.reduce(0) { $0 + LibraryFolder.size(folder.url($1)) }
    }

    public static func isExpired(_ item: Item, now: Date = Date()) -> Bool {
        let limit = now.addingTimeInterval(-Double(LibraryFolder.holdDays) * 86_400)
        if let held = item.heldAt, !item.gone, item.status == .skip { return held < limit }
        if item.heldOriginal != nil, let shrunk = item.shrunkAt, item.status == .maybe { return shrunk < limit }
        return false
    }

    /// Moves one expired item's held files to the Mac's Trash. Only ever called from a button press.
    public static func trashHeld(_ item: Item, in folder: LibraryFolder) throws -> Item {
        var item = item
        guard isExpired(item) else { return item }
        func trash(_ path: String) throws {
            guard path.hasPrefix(LibraryFolder.held + "/"), folder.exists(path) else { return }
            try FileManager.default.trashItem(at: folder.url(path), resultingItemURL: nil)
        }
        if item.heldAt != nil {
            for path in [item.path] + item.companions { try trash(path) }
            item.gone = true
        } else if let original = item.heldOriginal {
            try trash(original)
            item.heldOriginal = nil
        }
        return item
    }
}
