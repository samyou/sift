import SwiftUI
import AVKit
import SiftCore

@MainActor
enum ImageStore {
    private static let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 1500; return c }()
    private static let large: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 8; return c }()

    static func cachedThumb(_ item: Item) -> NSImage? { cache.object(forKey: item.id.uuidString as NSString) }

    static func thumb(_ item: Item, _ folder: LibraryFolder) async -> NSImage? {
        if let hit = cachedThumb(item) { return hit }
        let url = folder.thumbURL(item.id), fallback = folder.url(item.path), isPhoto = item.kind == .photo
        let image = await Task.detached(priority: .userInitiated) {
            Analyzer.thumbnail(url, 512) ?? (isPhoto ? Analyzer.thumbnail(fallback, 512) : nil)
        }.value
        guard let image else { return nil }
        let result = NSImage(cgImage: image, size: .zero)
        cache.setObject(result, forKey: item.id.uuidString as NSString)
        return result
    }

    static func full(_ item: Item, _ folder: LibraryFolder) async -> NSImage? {
        let key = item.path as NSString
        if let hit = large.object(forKey: key) { return hit }
        let url = folder.url(item.path)
        guard let image = await Task.detached(priority: .userInitiated, operation: { Analyzer.thumbnail(url, 3600) }).value else { return nil }
        let result = NSImage(cgImage: image, size: .zero)
        large.setObject(result, forKey: key)
        return result
    }
}

struct Thumb: View {
    @EnvironmentObject var model: AppModel
    let item: Item
    @State private var image: NSImage?
    var body: some View {
        // The clear base fixes the cell's size; the photo fills it without affecting layout.
        Color.primary.opacity(0.06)
            .overlay { if let image = image ?? ImageStore.cachedThumb(item) { Image(nsImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: item.id) { if let folder = model.folder { image = await ImageStore.thumb(item, folder) } }
    }
}

struct BigPhoto: View {
    @EnvironmentObject var model: AppModel
    let item: Item
    @State private var image: NSImage?
    @State private var anchor = UnitPoint.center

    var body: some View {
        GeometryReader { geo in
            if let image = image ?? ImageStore.cachedThumb(item) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .scaleEffect(model.zoomed ? 3 : 1, anchor: anchor)
                    .contentShape(Rectangle())
                    .onTapGesture { p in
                        anchor = UnitPoint(x: p.x / geo.size.width, y: p.y / geo.size.height)
                        model.zoomed.toggle()
                    }
                    .onContinuousHover { phase in
                        if model.zoomed, case .active(let p) = phase { anchor = UnitPoint(x: p.x / geo.size.width, y: p.y / geo.size.height) }
                    }
            } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .clipped()
        .task(id: item.path) { if let folder = model.folder { image = await ImageStore.full(item, folder) ?? image } }
    }
}

struct Clip: View {
    @EnvironmentObject var model: AppModel
    let url: URL
    @State private var player = AVPlayer()
    var body: some View {
        PlayerView(player: player)
            .onAppear {
                player.replaceCurrentItem(with: AVPlayerItem(url: url))
                model.player = player
            }
            .onDisappear {
                player.pause()
                player.replaceCurrentItem(with: nil)
                // The next clip may already have taken over.
                if model.player === player { model.player = nil }
            }
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .inline
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {}
}
