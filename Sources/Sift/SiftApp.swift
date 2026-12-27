import SwiftUI
import SiftCore

@main
struct SiftApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    @StateObject private var model = AppModel()
    @StateObject private var updater = Updater()
    @AppStorage("autoUpdateCheck") private var autoUpdateCheck = true

    var body: some Scene {
        Window("Sift", id: "main") {
            RootView()
                .environmentObject(model)
                .environmentObject(updater)
                .frame(minWidth: 900, minHeight: 600)
                .onAppear { delegate.model = model; model.launch(); updater.checkQuietly() }
        }
        .defaultSize(width: 1240, height: 820)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.check() }.disabled(model.progress != nil)
                Toggle("Check for Updates Automatically", isOn: $autoUpdateCheck)
            }
            CommandGroup(replacing: .newItem) {
                Button("Import Everything New") { model.importFirstDevice(since: nil) }
                    .keyboardShortcut("i", modifiers: [.command, .shift]).disabled(model.folder == nil || model.progress != nil)
                Button("Import Last 7 Days") { model.importFirstDevice(since: Calendar.current.date(byAdding: .day, value: -7, to: Date())) }
                    .disabled(model.folder == nil || model.progress != nil)
                Button("Import a Folder…") { model.importFolder() }.keyboardShortcut("i").disabled(model.folder == nil || model.progress != nil)
                Button("Open Another Library…") { model.chooseLibrary() }.disabled(model.progress != nil)
                Divider()
                Button("Show Google Photos Folder") { model.showGoogleFolder() }.disabled(model.folder == nil)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo Choice") { model.undo() }.keyboardShortcut("z").disabled(!model.canUndo)
            }
        }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { model?.saveNow() } }
}

extension Status {
    var label: String { switch self { case .unreviewed: "Not reviewed"; case .keep: "Keep"; case .maybe: "Maybe"; case .skip: "Skip" } }
    var icon: String { switch self { case .unreviewed: "circle"; case .keep: "checkmark.circle.fill"; case .maybe: "questionmark.circle.fill"; case .skip: "xmark.circle.fill" } }
    var color: Color { switch self { case .unreviewed: .secondary; case .keep: .green; case .maybe: .orange; case .skip: .red } }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater
    var body: some View {
        Group {
            if model.folder == nil { Welcome() } else {
                NavigationSplitView {
                    Sidebar(devices: model.devices).navigationSplitViewColumnWidth(min: 210, ideal: 235, max: 300)
                } detail: {
                    if model.viewing { Viewer() } else { Library() }
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.progress != nil }, set: { _ in })) { ProgressSheet() }
        .sheet(isPresented: $model.showFinish) { FinishSheet() }
        .sheet(item: $model.report) { ReportSheet(report: $0) }
        .sheet(isPresented: $updater.showSheet) { UpdateSheet(updater: updater) }
    }
}

struct Welcome: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.stack").font(.system(size: 52, weight: .light)).foregroundStyle(.secondary)
            if let error = model.openError {
                Text("Library not available").font(.title2.bold())
                Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
                HStack {
                    Button("Choose Another Folder…") { model.chooseLibrary() }
                    Button("Try Again") { model.retryOpen() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("Where should your photos live?").font(.title2.bold())
                Text("Pick a folder on your external hard drive. Sift files everything there by day and camera.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 400)
                Button("Choose a Folder…") { model.chooseLibrary() }.controlSize(.large).keyboardShortcut(.defaultAction)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct Sidebar: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var updater: Updater
    @ObservedObject var devices: DeviceWatcher

    var body: some View {
        List(selection: Binding(get: { model.section }, set: { if let s = $0 { if s == model.section { model.openSection() } else { model.section = s } } })) {
            SwiftUI.Section("Import from") {
                ForEach(devices.sources) { SourceRow(source: $0) }
                if devices.sources.isEmpty {
                    Text("Plug in your iPhone, camera or memory card").font(.callout).foregroundStyle(.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                Button { model.importFolder() } label: { Label("Choose a folder…", systemImage: "folder") }.buttonStyle(.plain)
            }
            SwiftUI.Section("Photos") {
                row("To review", "rectangle.stack", .review)
                row("All", "photo.on.rectangle", .all)
                row("Keepers", "checkmark.circle", .keepers)
                row("Maybes", "questionmark.circle", .maybes)
                row("Skipped", "xmark.circle", .skipped)
            }
            if !model.deviceNames.isEmpty {
                SwiftUI.Section("Taken with") {
                    ForEach(model.deviceNames, id: \.self) { name in
                        row(name, name.contains("iPhone") ? "iphone" : name == "Screenshots" ? "camera.viewfinder" : name == "Other" ? "photo" : "camera", .device(name))
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if let update = updater.update {
                    Button { updater.showSheet = true } label: { Label("Update to \(update.version)", systemImage: "arrow.down.circle.fill").frame(maxWidth: .infinity) }
                        .controlSize(.large).tint(.blue).buttonStyle(.borderedProminent).disabled(model.progress != nil)
                }
                Button { model.showFinish = true } label: { Text("Finish…").frame(maxWidth: .infinity) }
                    .controlSize(.large)
                    .disabled(model.items.isEmpty)
                    .help("Store your keepers, shrink the maybes and set the skipped ones aside")
                if let folder = model.folder {
                    Text("\(model.live.reduce(Int64(0)) { $0 + $1.bytes }.fileSize) in \(folder.root.lastPathComponent)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(folder.root.path)
                }
            }
            .padding(12)
        }
    }

    private func row(_ title: String, _ icon: String, _ s: Section) -> some View {
        Label(title, systemImage: icon).badge(model.count(s)).tag(s)
    }
}

struct SourceRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var source: Source
    var body: some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(source.name).lineLimit(1)
                    if let note = source.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                }
            } icon: { Image(systemName: source.isPhone ? "iphone" : { if case .card = source.origin { return "sdcard" }; return "camera" }()) }
            Spacer(minLength: 4)
            Menu("Import") {
                Button("Everything new") { model.importFrom(source, since: nil) }
                Divider()
                ForEach([(7, "Last 7 days"), (30, "Last 30 days"), (365, "Last year")], id: \.0) { days, label in
                    Button(label) { model.importFrom(source, since: Calendar.current.date(byAdding: .day, value: -days, to: Date())) }
                }
            } primaryAction: { model.importFrom(source, since: nil) }
            .menuStyle(.button).controlSize(.small).fixedSize()
            .help("Import everything new. Open the menu to limit by date.")
        }
    }
}

// MARK: Library grid

struct Library: View {
    @EnvironmentObject var model: AppModel
    private var title: String {
        switch model.section {
        case .review: "To review"; case .all: "All"; case .keepers: "Keepers"; case .maybes: "Maybes"; case .skipped: "Skipped"
        case .device(let d): d
        }
    }
    var body: some View {
        let days = model.days(model.section)
        ScrollView {
            if model.section == .skipped || model.section == .maybes, !model.expired.isEmpty { ExpiredBanner().padding([.horizontal, .top], 20) }
            LazyVStack(alignment: .leading, spacing: 26) {
                ForEach(days, id: \.day) { day in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(day.day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())).font(.headline)
                            Text(Set(day.items.map(\.device)).sorted().joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 230), spacing: 6)], spacing: 6) {
                            ForEach(day.items) { Cell(item: $0) }
                        }
                    }
                }
            }
            .padding(20)
        }
        .overlay {
            if days.isEmpty {
                ContentUnavailableView("Nothing here yet", systemImage: "photo", description: Text(model.items.isEmpty
                    ? "Plug in a device or choose a folder to import." : "Photos you mark while reviewing show up here."))
            }
        }
        .navigationTitle(title)
        .navigationSubtitle("\(model.count(model.section)) items")
        .toolbar { if model.section == .keepers { Button("Show Google Photos Folder", systemImage: "folder") { model.showGoogleFolder() } } }
    }
}

struct ExpiredBanner: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let list = model.expired
        let bytes = model.folder.map { f in list.reduce(Int64(0)) { $0 + Finisher.heldBytes($1, f) } } ?? 0
        HStack {
            Text("\(list.count) held items are past \(LibraryFolder.holdDays) days (\(bytes.fileSize)).")
            Spacer()
            Button("Move to Trash") { model.trashExpired() }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct Cell: View {
    @EnvironmentObject var model: AppModel
    let item: Item
    var body: some View {
        Button { model.view(item.id) } label: {
            Thumb(item: item).aspectRatio(3 / 2, contentMode: .fit)
                .overlay(alignment: .bottomLeading) { if item.kind == .video { Tag(item.isLog ? "S-Log video" : "Video").padding(6) } }
                .overlay(alignment: .topTrailing) { StatusDot(status: item.status).padding(6) }
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(item.name) · \(item.device)")
        .accessibilityLabel("\(item.name), \(item.device), \(item.status.label)")
        .contextMenu { ItemMenu(item: item) }
    }
}

struct ItemMenu: View {
    @EnvironmentObject var model: AppModel
    let item: Item
    var body: some View {
        Button("Keep") { model.setStatus([item.id], .keep) }
        Button("Maybe") { model.setStatus([item.id], .maybe) }
        Button("Skip") { model.setStatus([item.id], .skip) }
        Divider()
        if let folder = model.folder { ShareLink("Share…", item: folder.url(item.path)) }
        Button("Show in Finder") { model.reveal(item) }
    }
}

struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.caption.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
    }
}

struct StatusDot: View {
    let status: Status
    var body: some View {
        if status != .unreviewed {
            Image(systemName: status.icon).symbolRenderingMode(.palette).foregroundStyle(.white, status.color)
                .font(.system(size: 17)).shadow(color: .black.opacity(0.35), radius: 1.5)
        }
    }
}

// MARK: Viewer

struct Viewer: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if let item = model.current { content(item) } else { Done() }
        }
        .navigationTitle(model.current.map { $0.captured.formatted(.dateTime.weekday(.wide).day().month(.wide).year()) } ?? "To review")
        .navigationSubtitle(model.current.map(subtitle) ?? "")
        .toolbar {
            if model.section != .review {
                ToolbarItem(placement: .navigation) { Button("Back", systemImage: "chevron.left") { model.viewing = false }.help("Back to the grid (Esc)") }
            }
            if let item = model.current, let folder = model.folder {
                ToolbarItemGroup {
                    if model.section == .review {
                        Text("\(model.groupIndex + 1) of \(model.queue.count)").monospacedDigit().foregroundStyle(.secondary).padding(.horizontal, 8)
                    }
                    ShareLink(item: folder.url(item.path))
                    Button("Show in Finder", systemImage: "folder") { model.reveal(item) }
                }
            }
        }
    }

    private func subtitle(_ i: Item) -> String {
        let time = i.dateIsGuess ? "date is a guess" : i.captured.formatted(date: .omitted, time: .shortened)
        return [i.device, time, i.name].joined(separator: " · ")
    }

    private func content(_ item: Item) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                Color(white: 0.09)
                if item.kind == .video, let folder = model.folder { Clip(url: folder.url(item.path)).id(item.id) } else { BigPhoto(item: item).id(item.id) }
                HStack(spacing: 6) {
                    if item.isBest { Tag("★ Suggested") }
                    if item.blurry { Tag("Looks blurry") }
                    if item.isLivePhoto { Tag("Live") }
                    if item.isLog { Tag("S-Log") }
                }
                .padding(12)
            }
            if model.currentGroup.count > 1 { strip }
            controls(item)
        }
    }

    private var strip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(model.currentGroup.enumerated()), id: \.element.id) { i, item in
                        Button { model.photoIndex = i; model.zoomed = false } label: {
                            Thumb(item: item).frame(width: 108, height: 72)
                                .overlay(alignment: .topTrailing) { StatusDot(status: item.status).padding(4) }
                                .overlay(alignment: .bottomLeading) { if item.isBest { Tag("★").padding(4) } }
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                                .padding(3)
                                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(i == model.photoIndex ? Color.accentColor : .clear, lineWidth: 2.5) }
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                        .accessibilityLabel("\(item.name)\(item.isBest ? ", suggested" : ""), \(item.status.label)")
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center)
            .onChange(of: model.current?.id) { _, id in if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } } }
        }
        .frame(height: 94)
    }

    private func controls(_ item: Item) -> some View {
        HStack(spacing: 10) {
            choice(.keep, "K", item)
            choice(.maybe, "M", item)
            choice(.skip, "X", item)
            Spacer()
            if item.kind == .video {
                Button { model.playPause() } label: { HStack(spacing: 6) { Image(systemName: "playpause.fill"); Text("Play or pause"); Key("Space") } }
                    .controlSize(.large)
            }
            if model.currentGroup.count > 1 {
                Button { model.keepBest() } label: { HStack { Text("Keep best, skip the other \(model.currentGroup.count - 1)"); Key("↩") } }
                    .controlSize(.large).buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
        .background(.bar)
    }

    private func choice(_ s: Status, _ key: String, _ item: Item) -> some View {
        Button { model.mark(s) } label: {
            HStack(spacing: 6) {
                Image(systemName: s.icon).foregroundStyle(item.status == s ? s.color : .secondary)
                Text(s.label)
                Key(key)
            }
        }
        .controlSize(.large)
        .accessibilityAddTraits(item.status == s ? .isSelected : [])
    }
}

struct Key: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption.monospaced()).opacity(0.6) }
}

struct Done: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if model.items.isEmpty {
            ContentUnavailableView {
                Label("Ready for your first import", systemImage: "square.and.arrow.down")
            } description: {
                Text("Plug in your iPhone or a memory card, or choose a folder. Originals are only copied, never changed or erased.")
            } actions: { Button("Choose a Folder…") { model.importFolder() }.controlSize(.large) }
        } else {
            let left = model.count(.review)
            ContentUnavailableView {
                Label(left == 0 ? "All reviewed" : "End of the list", systemImage: "checkmark.circle")
            } description: {
                Text(left == 0 ? "Finish stores your keepers and sets the skipped photos aside." : "\(left) photos still have no choice.")
            } actions: {
                HStack {
                    if left > 0 { Button("Go Back to Them") { model.openSection() } }
                    Button("Finish…") { model.showFinish = true }.buttonStyle(.borderedProminent)
                }.controlSize(.large)
            }
        }
    }
}

// MARK: Sheets

struct ProgressSheet: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        let p = model.progress ?? Progress(title: "Finishing up")
        VStack(alignment: .leading, spacing: 10) {
            Text(p.title).font(.headline)
            if p.total > 0 { ProgressView(value: Double(min(p.done, p.total)), total: Double(p.total)) } else { ProgressView().progressViewStyle(.linear) }
            HStack {
                Text(p.detail).lineLimit(2).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if p.total > 0 { Text("\(p.done) of \(p.total)").monospacedDigit() }
            }
            .font(.callout).foregroundStyle(.secondary)
            HStack { Spacer(); Button("Stop") { model.cancel() }.keyboardShortcut(.cancelAction) }
        }
        .padding(20).frame(width: 400)
        .interactiveDismissDisabled()
    }
}

struct FinishSheet: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("shrink") private var shrink = true
    @State private var includeUnreviewed = false

    var body: some View {
        let live = model.live
        let unreviewed = live.filter { $0.status == .unreviewed }.count
        let todo = live.filter { $0.needsFinish(shrink: shrink) || (includeUnreviewed && $0.status == .unreviewed) }
        let maybes = live.filter { ($0.status == .maybe || (includeUnreviewed && $0.status == .unreviewed)) && $0.isJPEG && !$0.shrinkDeclined }.count
        VStack(alignment: .leading, spacing: 16) {
            Text("Store your photos").font(.title3.bold())
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 12) {
                line(.keep, todo.filter { $0.status == .keep }.count, "Copied at full quality to “\(LibraryFolder.google)”")
                line(.maybe, shrink ? maybes : 0, shrink ? "JPEGs shrunk to HEIC. Originals are held for \(LibraryFolder.holdDays) days." : "Left as they are")
                line(.skip, todo.filter { $0.status == .skip }.count, "Moved out of the way and held for \(LibraryFolder.holdDays) days")
            }
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Shrink maybes", isOn: $shrink)
                if unreviewed > 0 { Toggle("Treat the \(unreviewed) you haven't reviewed as maybes", isOn: $includeUnreviewed) }
            }
            Text("Nothing is deleted. After \(LibraryFolder.holdDays) days, Sift offers to move held files to the Trash.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { model.showFinish = false }.keyboardShortcut(.cancelAction)
                Button("Store Photos") { model.showFinish = false; model.finish(shrink: shrink, includeUnreviewed: includeUnreviewed) }
                    .keyboardShortcut(.defaultAction).disabled(todo.isEmpty)
            }
        }
        .padding(22).frame(width: 480)
    }

    private func line(_ s: Status, _ n: Int, _ text: String) -> some View {
        GridRow {
            Label("\(n) \(s.label.lowercased())", systemImage: s.icon).foregroundStyle(s.color).monospacedDigit()
            Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct ReportSheet: View {
    @EnvironmentObject var model: AppModel
    let report: Report
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(report.title).font(.headline)
            Text(report.message).fixedSize(horizontal: false, vertical: true)
            if !report.problems.isEmpty {
                ScrollView { Text(report.problems.joined(separator: "\n")).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 160)
            }
            HStack { Spacer(); Button("OK") { model.report = nil }.keyboardShortcut(.defaultAction) }
        }
        .padding(20).frame(width: 420)
    }
}
