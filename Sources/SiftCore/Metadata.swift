import Foundation
import ImageIO
import AVFoundation

public struct FileInfo: Sendable {
    public var device = "Other"
    public var captured = Date()
    public var dateIsGuess = true
    public var isLog = false
    public var width = 0
    public var height = 0
}

public enum Metadata {
    /// Capture times are kept as the camera's own wall-clock time, so a photo taken
    /// at 11pm abroad is filed under that day rather than shifted to home time.
    static func wallClock(_ text: String) -> Date? {
        // "2026:12:24 18:03:11" or "2026-12-24T18:03:11+07:00"
        let digits = text.prefix(19).split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard digits.count == 6, digits[0] > 1970, (1...12).contains(digits[1]), (1...31).contains(digits[2]) else { return nil }
        return Calendar.current.date(from: DateComponents(
            year: digits[0], month: digits[1], day: digits[2], hour: digits[3], minute: digits[4], second: digits[5]))
    }

    public static func friendlyDevice(make: String?, model: String?) -> String? {
        let clean = { (s: String?) in
            (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
                .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        }
        let make = clean(make), model = clean(model)
        guard !model.isEmpty else { return nil }
        let lower = make.lowercased()
        if lower.contains("apple") { return model }
        if lower.contains("sony") || model.hasPrefix("ILCE-") {
            guard model.hasPrefix("ILCE-") else { return "Sony \(model)" }
            var name = "A" + model.dropFirst(5)
            for (code, roman) in [("M2", " II"), ("M3", " III"), ("M4", " IV"), ("M5", " V")] where name.hasSuffix(code) {
                name = name.dropLast(2) + roman
            }
            return "Sony \(name)"
        }
        if lower.contains("fuji") { return "Fujifilm \(model)" }
        if make.isEmpty || model.lowercased().hasPrefix(lower) { return model }
        return "\(make.capitalized) \(model)"
    }

    /// - Parameter originalName: name on the device, since the file may have been staged under another one.
    public static func read(_ url: URL, kind: Kind, originalName: String, sidecar: URL?) async -> FileInfo {
        var info = kind == .photo ? photo(url) : await video(url, sidecar: sidecar)
        if info.dateIsGuess { info.captured = dateFromName(originalName) ?? fileDate(url) }
        return info
    }

    static func photo(_ url: URL) -> FileInfo {
        var info = FileInfo()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return info }
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        info.width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        info.height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let o = props[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&info.width, &info.height) }

        let stamp = exif[kCGImagePropertyExifDateTimeOriginal] ?? exif[kCGImagePropertyExifDateTimeDigitized] ?? tiff[kCGImagePropertyTIFFDateTime]
        if let text = stamp as? String, let date = wallClock(text) {
            let fraction = (exif[kCGImagePropertyExifSubsecTimeOriginal] as? String).flatMap { Double("0." + $0) } ?? 0
            info.captured = date.addingTimeInterval(fraction)
            info.dateIsGuess = false
        }
        if let device = friendlyDevice(make: tiff[kCGImagePropertyTIFFMake] as? String, model: tiff[kCGImagePropertyTIFFModel] as? String) {
            info.device = device
        } else if (exif[kCGImagePropertyExifUserComment] as? String)?.lowercased() == "screenshot" {
            info.device = "Screenshots"
        }
        return info
    }

    static func video(_ url: URL, sidecar: URL?) async -> FileInfo {
        var info = FileInfo()
        let asset = AVURLAsset(url: url)
        let items = (try? await asset.load(.metadata)) ?? []
        func string(_ ids: [AVMetadataIdentifier]) async -> String? {
            for id in ids {
                if let hit = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first,
                   let s = try? await hit.load(.stringValue) { return s }
            }
            return nil
        }
        let make = await string([.quickTimeMetadataMake, .commonIdentifierMake, .quickTimeUserDataMake])
        let model = await string([.quickTimeMetadataModel, .commonIdentifierModel, .quickTimeUserDataModel])
        if let device = friendlyDevice(make: make, model: model) { info.device = device }
        if let text = await string([.quickTimeMetadataCreationDate]), let date = wallClock(text) {
            info.captured = date
            info.dateIsGuess = false
        } else if let date = try? await asset.load(.creationDate)?.load(.dateValue), date.timeIntervalSince1970 > 86_400 {
            info.captured = date
            info.dateIsGuess = false
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let r = CGRect(origin: .zero, size: size).applying(transform)
            info.width = Int(abs(r.width)); info.height = Int(abs(r.height))
        }
        // Sony keeps the camera model and picture profile in a small XML file beside the clip.
        if let sidecar, let xml = try? String(contentsOf: sidecar, encoding: .utf8) {
            func attribute(_ pattern: String) -> String? {
                guard let m = try? NSRegularExpression(pattern: pattern).firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
                      let r = Range(m.range(at: 1), in: xml) else { return nil }
                return String(xml[r])
            }
            if let model = attribute("modelName=\"([^\"]+)\""),
               let device = friendlyDevice(make: attribute("manufacturer=\"([^\"]+)\"") ?? "Sony", model: model) { info.device = device }
            if let text = attribute("CreationDate value=\"([^\"]+)\""), let date = wallClock(text) {
                info.captured = date
                info.dateIsGuess = false
            }
            info.isLog = attribute("CaptureGammaEquation\" value=\"([^\"]+)\"")?.lowercased().contains("log") ?? false
        }
        return info
    }

    /// Messaging apps strip capture data but often keep a date in the name, e.g. IMG-20261224-WA0003.
    static func dateFromName(_ name: String) -> Date? {
        guard let m = try? NSRegularExpression(pattern: "(20[0-3]\\d)[-_]?(0[1-9]|1[0-2])[-_]?(0[1-9]|[12]\\d|3[01])(?!\\d)")
            .firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) else { return nil }
        let n = (1...3).compactMap { Range(m.range(at: $0), in: name).flatMap { Int(name[$0]) } }
        return Calendar.current.date(from: DateComponents(year: n[0], month: n[1], day: n[2], hour: 12))
    }

    static func fileDate(_ url: URL) -> Date {
        let v = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return [v?.creationDate, v?.contentModificationDate].compactMap { $0 }.min() ?? Date()
    }
}
