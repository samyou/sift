import AppKit
import ImageCaptureCore
import SiftCore

/// Something you can import from: an iPhone or camera on USB, or a mounted memory card.
@MainActor
final class Source: Identifiable, ObservableObject {
    enum Origin { case card(URL), device(ICCameraDevice) }
    let id: String
    let origin: Origin
    @Published var name: String
    @Published var note: String?
    init(id: String, name: String, origin: Origin) { self.id = id; self.name = name; self.origin = origin }
    var isPhone: Bool { name.lowercased().contains("iphone") || { if case .device(let d) = origin { return d.productKind == "iPhone" }; return false }() }
}

struct DeviceFile: @unchecked Sendable {
    let file: ICCameraFile
    let name: String
    let folder: String
    let size: Int64
    let date: Date
    var fingerprint: String { Importer.fingerprint(name: name, size: size, date: date) }
}

@MainActor
final class DeviceWatcher: NSObject, ObservableObject {
    @Published var sources: [Source] = []
    private let browser = ICDeviceBrowser()
    private var waiting: [ObjectIdentifier: CheckedContinuation<Void, Error>] = [:]

    func start() {
        browser.delegate = self
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
        browser.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCards() }
            }
        }
        refreshCards()
    }

    private func refreshCards() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: [.skipHiddenVolumes]) ?? []
        let cards = volumes.filter { v in
            v.path.hasPrefix("/Volumes/") && ["DCIM", "PRIVATE/M4ROOT"].contains {
                FileManager.default.fileExists(atPath: v.appendingPathComponent($0).path)
            }
        }
        sources.removeAll { if case .card(let u) = $0.origin { return !cards.contains(u) }; return false }
        for card in cards where !sources.contains(where: { $0.id == card.path }) {
            let name = (try? card.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? card.lastPathComponent
            sources.append(Source(id: card.path, name: name, origin: .card(card)))
        }
    }

    /// Opens the device and waits until it has listed everything on it.
    func files(on source: Source) async throws -> [DeviceFile] {
        guard case .device(let camera) = source.origin else { return [] }
        source.note = "Unlock it and tap Trust if asked"
        defer { source.note = nil }
        camera.delegate = self
        // Ask for the real HEIC/HEVC files, not JPEG conversions.
        camera.mediaPresentation = .originalAssets
        if !(camera.hasOpenSession && camera.contentCatalogPercentCompleted == 100) {
            let key = ObjectIdentifier(camera)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { c in
                    waiting[key] = c
                    camera.requestOpenSession()
                }
            } onCancel: {
                Task { @MainActor in self.finish(key, CancellationError()) }
            }
        }
        var seen = Set<ObjectIdentifier>()
        var result: [DeviceFile] = []
        func add(_ item: ICCameraItem?) {
            guard let file = item as? ICCameraFile, seen.insert(ObjectIdentifier(file)).inserted, let name = file.name else { return }
            result.append(DeviceFile(file: file, name: name, folder: file.parentFolder?.name ?? "", size: Int64(file.fileSize),
                                     date: file.creationDate ?? file.modificationDate ?? .distantPast))
            file.sidecarFiles?.forEach(add)
            add(file.pairedRawImage)
        }
        camera.mediaFiles?.forEach(add)
        return result
    }

    private func finish(_ key: ObjectIdentifier, _ error: Error?) {
        guard let c = waiting.removeValue(forKey: key) else { return }
        if let error { c.resume(throwing: error) } else { c.resume() }
    }

    nonisolated static func download(_ f: DeviceFile, to dir: URL) async throws -> URL {
        let saved: String = try await withCheckedThrowingContinuation { c in
            _ = f.file.requestDownload(options: [.downloadsDirectoryURL: dir, .saveAsFilename: f.name, .overwrite: true]) { name, error in
                if let error { c.resume(throwing: error) } else { c.resume(returning: name ?? f.name) }
            }
        }
        let url = dir.appendingPathComponent((saved as NSString).lastPathComponent)
        guard f.size == 0 || LibraryFolder.size(url) == f.size else { throw SiftError("\(f.name) didn't download completely") }
        return url
    }
}

extension DeviceWatcher: @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICCameraDeviceDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        // Memory cards also show up here; they're handled as folders, where every copy can be checksummed.
        guard let camera = device as? ICCameraDevice, camera.transportType != ICDeviceTransport.transportTypeMassStorage.rawValue else { return }
        let id = camera.uuidString ?? camera.name ?? UUID().uuidString
        guard !sources.contains(where: { $0.id == id }) else { return }
        sources.append(Source(id: id, name: camera.name ?? "Camera", origin: .device(camera)))
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) { drop(device) }
    func didRemove(_ device: ICDevice) { drop(device) }
    private func drop(_ device: ICDevice) {
        sources.removeAll { if case .device(let d) = $0.origin { return d === device }; return false }
        finish(ObjectIdentifier(device), SiftError("The device was disconnected"))
    }
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error { finish(ObjectIdentifier(device), error) }
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        finish(ObjectIdentifier(device), SiftError("The device closed the connection"))
    }
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) { finish(ObjectIdentifier(device), nil) }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        sources.first { if case .device(let d) = $0.origin { return d === device }; return false }?.note = "Unlock it and tap Trust"
    }
}
