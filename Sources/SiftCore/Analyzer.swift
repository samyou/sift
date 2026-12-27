import Foundation
import ImageIO
import Vision
import AVFoundation
import UniformTypeIdentifiers

public struct Analysis: @unchecked Sendable {
    public var print: VNFeaturePrintObservation?
    public var score = 0.0
    public var sharpness = 0.0
    public var isUtility = false
}

public enum Analyzer {
    public static func thumbnail(_ url: URL, _ maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }

    static func videoFrame(_ url: URL) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        return try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
    }

    /// Runs entirely on this Mac using Apple's Vision framework.
    public static func analyze(_ item: Item, in folder: LibraryFolder) async -> Analysis {
        var result = Analysis()
        let url = folder.url(item.path)
        let image = item.kind == .photo ? thumbnail(url, 1024) : await videoFrame(url)
        guard let image else { return result }
        writeJPEG(image, to: folder.thumbURL(item.id), maxPixels: 512)
        guard item.kind == .photo else { return result }

        // Similarity is judged on a tiny version, so a blurry frame still matches its sharp neighbours.
        let feature = VNGenerateImageFeaturePrintRequest()
        if let small = shrunk(image, maxPixels: 112) { try? VNImageRequestHandler(cgImage: small).perform([feature]) }
        let look = VNCalculateImageAestheticsScoresRequest()
        let faces = VNDetectFaceCaptureQualityRequest()
        let handler = VNImageRequestHandler(cgImage: image)
        for request in [look, faces] as [VNRequest] { try? handler.perform([request]) }

        result.print = feature.results?.first
        result.sharpness = sharpness(image)
        result.isUtility = look.results?.first?.isUtility ?? false
        result.score = Double(look.results?.first?.overallScore ?? 0)
        // Only faces big enough to matter should sway the choice.
        let quality = (faces.results ?? []).filter { $0.boundingBox.width > 0.05 }.compactMap { $0.faceCaptureQuality }
        if !quality.isEmpty { result.score += Double(quality.reduce(0, +)) / Double(quality.count) }
        return result
    }

    static func writeJPEG(_ image: CGImage, to url: URL, maxPixels: Int) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [
            kCGImageDestinationImageMaxPixelSize: maxPixels,
            kCGImageDestinationLossyCompressionQuality: 0.8,
        ] as CFDictionary)
        CGImageDestinationFinalize(dest)
    }

    static func shrunk(_ image: CGImage, maxPixels: Int) -> CGImage? {
        let scale = Double(maxPixels) / Double(max(image.width, image.height))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        ctx?.interpolationQuality = .high
        ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx?.makeImage()
    }

    static func gray(_ image: CGImage, maxPixels: Int) -> (pixels: [UInt8], width: Int, height: Int) {
        let scale = min(1, Double(maxPixels) / Double(max(image.width, image.height)))
        let w = max(1, Int(Double(image.width) * scale)), h = max(1, Int(Double(image.height) * scale))
        return (gray(image, width: w, height: h), w, h)
    }

    static func gray(_ image: CGImage, width w: Int, height h: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: w * h)
        pixels.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            ctx?.interpolationQuality = .high
            ctx?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return pixels
    }

    /// Edge strength in the sharpest part of the frame, so a soft background isn't mistaken for a blurry photo.
    static func sharpness(_ image: CGImage) -> Double {
        let (p, w, h) = gray(image, maxPixels: 1024)
        let tiles = 8, tw = w / tiles, th = h / tiles
        guard tw > 4, th > 4 else { return 0 }
        var values: [Double] = []
        for ty in 0..<tiles {
            for tx in 0..<tiles {
                var sum = 0.0, squares = 0.0, n = 0.0
                for y in max(1, ty * th)..<min(h - 1, (ty + 1) * th) {
                    for x in max(1, tx * tw)..<min(w - 1, (tx + 1) * tw) {
                        let i = y * w + x
                        let v = Double(4 * Int(p[i]) - Int(p[i - 1]) - Int(p[i + 1]) - Int(p[i - w]) - Int(p[i + w]))
                        sum += v; squares += v * v; n += 1
                    }
                }
                values.append(squares / n - (sum / n) * (sum / n))
            }
        }
        values.sort()
        return values[Int(Double(values.count) * 0.9)]
    }
}

public enum Grouper {
    /// Below this the shots are near-identical; between the two they must also be seconds apart.
    static let sameScene: Float = 0.35
    static let sameBurst: Float = 0.55

    public static func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float {
        var d: Float = .greatestFiniteMagnitude
        try? a.computeDistance(&d, to: b)
        return d
    }

    /// Puts similar shots from the same camera, taken close together, into one group and picks the best of each.
    public static func group(_ items: [Item], _ analyses: [UUID: Analysis]) -> [Item] {
        var out: [Item] = []
        for (_, set) in Dictionary(grouping: items, by: \.device) {
            var current: [Item] = []
            for item in set.sorted(by: { ($0.captured, $0.name) < ($1.captured, $1.name) }) {
                if let last = current.last, !belongs(item, after: last, in: current, analyses) {
                    out += finish(current, analyses)
                    current = []
                }
                current.append(item)
            }
            if !current.isEmpty { out += finish(current, analyses) }
        }
        return out
    }

    static func belongs(_ item: Item, after last: Item, in group: [Item], _ analyses: [UUID: Analysis]) -> Bool {
        guard item.kind == .photo, last.kind == .photo, !item.dateIsGuess, !last.dateIsGuess,
              let print = analyses[item.id]?.print else { return false }
        let gap = item.captured.timeIntervalSince(last.captured)
        guard gap <= 120 else { return false }
        let nearest = group.suffix(4).compactMap { analyses[$0.id]?.print }.map { distance($0, print) }.min() ?? .greatestFiniteMagnitude
        return nearest < sameScene || (gap <= 20 && nearest < sameBurst)
    }

    static func finish(_ group: [Item], _ analyses: [UUID: Analysis]) -> [Item] {
        let id = UUID()
        let sharpest = max(group.compactMap { analyses[$0.id]?.sharpness }.max() ?? 0, 1)
        var best = (index: 0, value: -Double.infinity)
        var out = group
        for i in out.indices {
            let a = analyses[out[i].id] ?? Analysis()
            out[i].group = id
            out[i].score = a.score
            out[i].sharpness = a.sharpness
            out[i].isUtility = a.isUtility
            out[i].blurry = out[i].kind == .photo && !a.isUtility
                && (a.sharpness < 5 || (group.count > 1 && a.sharpness < sharpest * 0.35))
            let value = a.score * 0.5 + (a.sharpness / sharpest).squareRoot()
            if value > best.value { best = (i, value) }
        }
        out[best.index].isBest = group.count > 1
        return out
    }
}
