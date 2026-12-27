import XCTest
import ImageIO
import UniformTypeIdentifiers
@testable import SiftCore

final class EngineTests: XCTestCase {
    var temp: URL!
    var card: URL!
    var folder: LibraryFolder!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("sift-\(UUID().uuidString)")
        card = temp.appendingPathComponent("card/DCIM")
        folder = LibraryFolder(temp.appendingPathComponent("library"))
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try folder.create()
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: temp) }

    @discardableResult
    func photo(_ name: String, seed: Int = 1, date: String? = "2026:12:24 23:30:00", model: String? = "ILCE-6700", dir: URL? = nil, w: Int = 900, h: Int = 600) throws -> URL {
        var rng = UInt64(seed) &* 0x9E3779B97F4A7C15
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            let i = (y * w + x) * 4, n = Int(rng >> 60)
            px[i] = UInt8((x / 4 + seed * 40 + n) % 240); px[i + 1] = UInt8((y / 3 + n) % 240); px[i + 2] = UInt8((x + y) / 7 % 240)
        } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        var tiff: [CFString: Any] = [:], exif: [CFString: Any] = [:]
        if let model { tiff = [kCGImagePropertyTIFFMake: "SONY", kCGImagePropertyTIFFModel: model] }
        if let date { exif[kCGImagePropertyExifDateTimeOriginal] = date }
        let url = (dir ?? card).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let d = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(d, ctx.makeImage()!, [
            kCGImagePropertyExifDictionary: exif, kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 10.77, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImageDestinationLossyCompressionQuality: 0.97] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(d))
        return url
    }

    func add(known: Set<String> = []) async throws -> [Item] {
        var items: [Item] = [], known = known
        for c in await Importer.scan(card) {
            if case .added(let i) = try await Importer.add(c, to: folder, known: known) { items.append(i); known.insert(i.sha256) }
        }
        return items
    }

    func testFilesByDayAndCameraAndLeavesSourceAlone() async throws {
        let source = try photo("DSC00001.JPG")
        let before = try LibraryFolder.sha256(source)
        let items = try await add()
        XCTAssertEqual(items.map(\.path), ["Photos/2026/2026-12-24/Sony A6700/DSC00001.JPG"])
        XCTAssertEqual(try LibraryFolder.sha256(source), before)
        XCTAssertEqual(try LibraryFolder.sha256(folder.url(items[0].path)), before)
    }

    func testDuplicateContentIsSkippedAndSameNameIsNot() async throws {
        let a = try photo("a/DSC00001.JPG", seed: 1)
        try photo("b/DSC00001.JPG", seed: 2)
        try FileManager.default.copyItem(at: a, to: card.appendingPathComponent("a/copy.JPG"))
        let items = try await add()
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items.map(\.path)).count, 2)
        XCTAssertTrue(items.allSatisfy { folder.exists($0.path) })
    }

    func testDateFallsBackToFileName() async throws {
        try photo("IMG-20251103-WA0001.JPG", date: nil, model: nil)
        let items = try await add()
        XCTAssertEqual(items[0].path, "Photos/2025/2025-11-03/Other/IMG-20251103-WA0001.JPG")
        XCTAssertTrue(items[0].dateIsGuess)
    }

    func testShrinkThenChangeMindRestoresExactOriginal() async throws {
        try photo("DSC00001.JPG")
        var item = try await add()[0]
        item.status = .maybe
        item = try Finisher.apply(item, in: folder, shrink: true)
        XCTAssertTrue(item.path.hasSuffix(".heic"), "expected HEIC, declined=\(item.shrinkDeclined)")
        XCTAssertLessThan(item.bytes, item.originalBytes)
        XCTAssertFalse(folder.exists(item.home))
        let info = await Metadata.read(folder.url(item.path), kind: .photo, originalName: "", sidecar: nil)
        XCTAssertEqual(info.device, "Sony A6700")
        XCTAssertEqual(info.captured, item.captured)

        item.status = .keep
        item = try Finisher.apply(item, in: folder, shrink: true)
        XCTAssertEqual(item.path, item.home)
        XCTAssertEqual(try LibraryFolder.sha256(folder.url(item.path)), item.sha256)
        XCTAssertEqual(item.exports, ["For Google Photos/2026-12-24 Sony A6700 DSC00001.JPG"])
        XCTAssertEqual(try LibraryFolder.sha256(folder.url(item.exports[0])), item.sha256)
        XCTAssertFalse(item.needsFinish(shrink: true))
    }

    /// Real 3:2 camera files once failed the check because their previews rounded to different heights.
    func testShrinksFullSizeCameraShapes() async throws {
        try photo("DSC00001.JPG", seed: 1, w: 3000, h: 2000)
        try photo("DSC00002.JPG", seed: 2, w: 2000, h: 3000)
        try photo("DSC00003.JPG", seed: 3, w: 2400, h: 1350)
        for var item in try await add() {
            item.status = .maybe
            item = try Finisher.apply(item, in: folder, shrink: true)
            XCTAssertNotNil(item.shrunkAt, item.name)
        }
    }

    func testCheckRejectsADifferentPicture() throws {
        let a = try photo("a.JPG", seed: 1), b = try photo("b.JPG", seed: 4)
        let out = temp.appendingPathComponent("b.heic")
        XCTAssertTrue(Finisher.convert(b, to: out, quality: 0.8))
        XCTAssertFalse(Finisher.matches(a, out))
        XCTAssertTrue(Finisher.matches(b, out))
    }

    func testEveryStatusChangePreservesTheOriginal() async throws {
        try photo("DSC00001.JPG")
        var item = try await add()[0]
        for a in Status.allCases { for b in Status.allCases {
            for s in [a, b] { item.status = s; item = try Finisher.apply(item, in: folder, shrink: true) }
            let original = item.heldOriginal ?? item.path
            XCTAssertEqual(try LibraryFolder.sha256(folder.url(original)), item.sha256, "\(a) → \(b)")
            XCTAssertEqual(item.path.hasPrefix("Held"), b == .skip)
            XCTAssertEqual(item.exports.count, b == .keep ? 1 : 0)
        } }
    }

    func testOnlyExpiredSkipsCanBeTrashed() async throws {
        try photo("DSC00001.JPG")
        var item = try await add()[0]
        item.status = .skip
        item = try Finisher.apply(item, in: folder, shrink: true)
        XCTAssertFalse(Finisher.isExpired(item))
        let same = try Finisher.trashHeld(item, in: folder)
        XCTAssertFalse(same.gone)
        XCTAssertTrue(folder.exists(same.path))
        item.heldAt = Date().addingTimeInterval(-31 * 86_400)
        XCTAssertTrue(Finisher.isExpired(item))
        item.status = .keep // changed their mind but hasn't pressed Finish yet
        XCTAssertFalse(Finisher.isExpired(item))
    }

    func testCatalogHealsAfterInterruptedMoveAndNeverLoadsDamage() async throws {
        try photo("DSC00001.JPG")
        let item = try await add()[0]
        var catalog = Catalog()
        catalog.items = [item]
        try folder.save(catalog)
        var moved = item
        moved.status = .maybe
        moved = try Finisher.apply(moved, in: folder, shrink: true) // files moved, catalog not saved
        let healed = try folder.load().items[0]
        XCTAssertEqual(healed.path, moved.path)
        XCTAssertEqual(healed.heldOriginal, moved.heldOriginal)

        try Data("{oops".utf8).write(to: folder.catalogURL)
        XCTAssertThrowsError(try folder.load())
    }

    func testDeviceNames() {
        XCTAssertEqual(Metadata.friendlyDevice(make: "SONY", model: "ILCE-6700"), "Sony A6700")
        XCTAssertEqual(Metadata.friendlyDevice(make: "SONY", model: "ILCE-7M4"), "Sony A7 IV")
        XCTAssertEqual(Metadata.friendlyDevice(make: "FUJIFILM", model: "X100V"), "Fujifilm X100V")
        XCTAssertEqual(Metadata.friendlyDevice(make: "Apple", model: "iPhone 16 Pro"), "iPhone 16 Pro")
        XCTAssertNil(Metadata.friendlyDevice(make: nil, model: nil))
    }

    func testVersionsCompareByNumber() {
        XCTAssertTrue(Update.isNewer("0.10.0", than: "0.9.0"))
        XCTAssertTrue(Update.isNewer("1.0", than: "0.9.9"))
        XCTAssertFalse(Update.isNewer("0.1.0", than: "0.1.0"))
        XCTAssertFalse(Update.isNewer("0.1", than: "0.1.0"))
        XCTAssertFalse(Update.isNewer("0.1.0", than: "0.2.0"))
    }

    func testReleaseFeedOnlyAcceptsDownloadsFromGitHub() throws {
        func feed(_ url: String) -> Data {
            Data("""
            {"tag_name":"v0.2.0","html_url":"https://github.com/samyou/sift/releases/tag/v0.2.0",
             "assets":[{"name":"notes.txt","browser_download_url":"https://github.com/n"},{"name":"Sift-0.2.0.dmg","browser_download_url":"\(url)"}]}
            """.utf8)
        }
        let update = try Update.parse(feed("https://github.com/samyou/sift/releases/download/v0.2.0/Sift-0.2.0.dmg"))
        XCTAssertEqual(update.version, "0.2.0")
        XCTAssertEqual(update.download.lastPathComponent, "Sift-0.2.0.dmg")
        XCTAssertThrowsError(try Update.parse(feed("https://example.com/Sift-0.2.0.dmg")))
        XCTAssertThrowsError(try Update.parse(feed("http://github.com/Sift-0.2.0.dmg")))
    }
}
