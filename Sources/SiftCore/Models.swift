import Foundation

public enum Status: String, Codable, CaseIterable, Sendable {
    case unreviewed, keep, maybe, skip
}

public enum Kind: String, Codable, Sendable { case photo, video }

/// One photo or video, plus any files that belong to it
/// (Live Photo clip, RAW twin, Sony XML sidecar).
public struct Item: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID()
    /// Where the main file is now, relative to the library folder.
    public var path: String
    /// Where the original was filed on import. Never changes.
    public var home: String
    public var companions: [String] = []
    public var kind: Kind
    public var device: String
    public var captured: Date
    /// True when the file had no capture date and we fell back to its name or file date.
    public var dateIsGuess = false
    public var isLog = false
    public var width = 0
    public var height = 0
    public var bytes: Int64
    public var originalBytes: Int64
    /// Checksum of the original main file, used to spot duplicates.
    public var sha256: String

    public var status: Status = .unreviewed
    public var group: UUID?
    public var isBest = false
    public var score: Double = 0
    public var sharpness: Double = 0
    public var blurry = false
    public var isUtility = false

    /// Set while the item sits in the holding folder.
    public var heldAt: Date?
    /// Full-quality original, still in the holding folder after shrinking.
    public var heldOriginal: String?
    public var shrunkAt: Date?
    /// Shrinking was tried and wasn't worth it, so don't try again.
    public var shrinkDeclined = false
    public var exports: [String] = []
    /// Removed for good. The record stays so it is never imported again.
    public var gone = false

    public init(path: String, kind: Kind, device: String, captured: Date, bytes: Int64, sha256: String) {
        self.path = path
        self.home = path
        self.kind = kind
        self.device = device
        self.captured = captured
        self.bytes = bytes
        self.originalBytes = bytes
        self.sha256 = sha256
    }

    public var name: String { (home as NSString).lastPathComponent }
    public var isJPEG: Bool { ["jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased()) }
    public var isLivePhoto: Bool {
        kind == .photo && companions.contains { ($0 as NSString).pathExtension.lowercased() == "mov" }
    }

    /// Whether "Finish" would do something to this item.
    public func needsFinish(shrink: Bool) -> Bool {
        if gone { return false }
        switch status {
        case .keep: return exports.isEmpty || heldAt != nil || heldOriginal != nil
        case .maybe: return heldAt != nil || !exports.isEmpty || (shrink && isJPEG && !shrinkDeclined)
        case .skip: return heldAt == nil
        case .unreviewed: return heldAt != nil || !exports.isEmpty
        }
    }
}

public struct Catalog: Codable, Sendable {
    public var version = 1
    public var items: [Item] = []
    /// name|size|date of every file already imported, so a device only gives us what's new.
    public var seen: Set<String> = []
    public init() {}
}

public struct SiftError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
