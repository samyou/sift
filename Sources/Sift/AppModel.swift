import SwiftUI
import AVFoundation
import ImageCaptureCore
import SiftCore

enum Section: Hashable {
    case review, all, keepers, maybes, skipped
    case device(String)
}

struct Progress {
    var title: String
    var detail = ""
    var done = 0
    var total = 0
}

struct Report: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var problems: [String] = []
}

@MainActor
final class AppModel: ObservableObject {
    @Published var folder: LibraryFolder?
    @Published var openError: String?
    @Published private(set) var items: [UUID: Item] = [:]
    @Published var section: Section = .review { didSet { if section != oldValue { openSection() } } }
    @Published var progress: Progress?
    @Published var report: Report?
    @Published var showFinish = false
    let devices = DeviceWatcher()

    // Viewer
    @Published var queue: [[UUID]] = []
    @Published var groupIndex = 0
    @Published var photoIndex = 0
    @Published var viewing = false
    @Published var zoomed = false
    /// The player of the video on screen, if there is one.
    var player: AVPlayer?

    private var seen: Set<String> = []
    private var undoStack: [[(UUID, Status)]] = []
    private var work: Task<Void, Never>?
    private var saveSoon: Task<Void, Never>?
    private var keyMonitor: Any?

    // MARK: Opening

    func launch() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) == true } ? nil : event
        }
        devices.start()
        // The app's ID changed after the first prototype; carry the library choice over.
        if UserDefaults.standard.string(forKey: "library") == nil,
           let old = UserDefaults(suiteName: "local.sift.prototype")?.string(forKey: "library") {
            UserDefaults.standard.set(old, forKey: "library")
        }
        let path = ProcessInfo.processInfo.environment["SIFT_LIBRARY"] ?? UserDefaults.standard.string(forKey: "library")
        if let path { open(URL(fileURLWithPath: path)) }
    }

    func chooseLibrary() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Choose where your photos should live. Your external hard drive is a good place."
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if !LibraryFolder.isLibrary(url) {
            let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
            if !contents.isEmpty { url.appendPathComponent("Sift Library") }
            do { try LibraryFolder(url).create() } catch { openError = error.localizedDescription; return }
        }
        UserDefaults.standard.set(url.path, forKey: "library")
        open(url)
    }

    func open(_ url: URL) {
        saveNow()
        folder = nil
        openError = nil
        // Never create a library here: the usual reason it's missing is an unplugged drive.
        guard LibraryFolder.isLibrary(url) else {
            openError = "Your library at \(url.path) isn't available. If it's on an external drive, plug the drive in and try again."
            return
        }
        do {
            let library = LibraryFolder(url)
            let catalog = try library.load()
            items = Dictionary(uniqueKeysWithValues: catalog.items.map { ($0.id, $0) })
            seen = catalog.seen
            folder = library
            Importer.clearStages(library)
            undoStack = []
            if items.values.contains(where: { $0.group == nil && !$0.gone }) { run { await self.analyzeNew() } }
            openSection()
        } catch { openError = error.localizedDescription }
    }

    func retryOpen() {
        if let path = UserDefaults.standard.string(forKey: "library") { open(URL(fileURLWithPath: path)) }
    }

    func saveNow() {
        saveSoon?.cancel()
        saveSoon = nil
        guard let folder else { return }
        var catalog = Catalog()
        catalog.items = Array(items.values)
        catalog.seen = seen
        do { try folder.save(catalog) } catch {
            report = Report(title: "Couldn't save your choices", message: "Check that the library drive is still connected. (\(error.localizedDescription))")
        }
    }

    private func saveLater() {
        saveSoon?.cancel()
        saveSoon = Task { try? await Task.sleep(for: .seconds(1)); if !Task.isCancelled { saveNow() } }
    }

    // MARK: Lists

    var live: [Item] { items.values.filter { !$0.gone } }
    func count(_ s: Section) -> Int { live.reduce(0) { $0 + (belongs($1, s) ? 1 : 0) } }
    var deviceNames: [String] { Set(live.map(\.device)).sorted() }

    private func belongs(_ i: Item, _ s: Section) -> Bool {
        switch s {
        case .review: return i.status == .unreviewed
        case .all: return i.status != .skip
        case .keepers: return i.status == .keep
        case .maybes: return i.status == .maybe
        case .skipped: return i.status == .skip
        case .device(let d): return i.device == d && i.status != .skip
        }
    }

    func list(_ s: Section) -> [Item] {
        live.filter { belongs($0, s) }.sorted { ($0.captured, $0.name) > ($1.captured, $1.name) }
    }

    func days(_ s: Section) -> [(day: Date, items: [Item])] {
        Dictionary(grouping: list(s)) { Calendar.current.startOfDay(for: $0.captured) }
            .map { ($0.key, $0.value.sorted { ($0.captured, $0.name) < ($1.captured, $1.name) }) }
            .sorted { $0.0 > $1.0 }
    }

    /// Similar shots side by side, oldest first, so you relive the day in order.
    private func groups(_ list: [Item]) -> [[UUID]] {
        Dictionary(grouping: list) { $0.group ?? $0.id }.values
            .map { $0.sorted { ($0.captured, $0.name) < ($1.captured, $1.name) } }
            .sorted { ($0[0].captured, $0[0].name) < ($1[0].captured, $1[0].name) }
            .map { $0.map(\.id) }
    }

    // MARK: Viewer

    func openSection() {
        zoomed = false
        guard section == .review else { viewing = false; return }
        let open = Set(live.filter { $0.status == .unreviewed }.map { $0.group ?? $0.id })
        queue = groups(live.filter { open.contains($0.group ?? $0.id) && $0.heldAt == nil })
        viewing = true
        go(toGroup: 0)
    }

    func view(_ id: UUID) {
        queue = groups(list(section))
        guard let g = queue.firstIndex(where: { $0.contains(id) }) else { return }
        groupIndex = g
        photoIndex = queue[g].firstIndex(of: id) ?? 0
        zoomed = false
        viewing = true
    }

    var currentGroup: [Item] { queue.indices.contains(groupIndex) ? queue[groupIndex].compactMap { items[$0] } : [] }
    var current: Item? { currentGroup.indices.contains(photoIndex) ? currentGroup[photoIndex] : nil }
    /// The app's pick, unless you've already skipped it.
    var suggested: Item? { currentGroup.first { $0.isBest && $0.status != .skip } }

    func go(toGroup g: Int) {
        zoomed = false
        groupIndex = min(max(0, g), queue.count)
        let group = currentGroup
        photoIndex = group.firstIndex { $0.isBest && $0.status == .unreviewed } ?? group.firstIndex { $0.status == .unreviewed } ?? 0
    }

    func step(_ by: Int) {
        zoomed = false
        let next = photoIndex + by
        if currentGroup.indices.contains(next) { photoIndex = next; return }
        guard queue.indices.contains(groupIndex + by) else { return }
        groupIndex += by
        photoIndex = by > 0 ? 0 : currentGroup.count - 1
    }

    func playPause() {
        guard let player else { return }
        if player.timeControlStatus != .paused { player.pause(); return }
        // At the end, space plays it again from the start.
        if let end = player.currentItem?.duration, end.isNumeric, player.currentTime() >= end { player.seek(to: .zero) }
        player.play()
    }

    func mark(_ status: Status) {
        guard let current, progress == nil else { return }
        change([(current.id, status)])
        advance()
    }

    func keepBest() {
        guard progress == nil, !currentGroup.isEmpty else { return }
        let best = suggested ?? current
        change(currentGroup.map { ($0.id, $0.id == best?.id ? .keep : .skip) })
        go(toGroup: groupIndex + 1)
    }

    private func advance() {
        let group = currentGroup
        if let next = group.indices.first(where: { $0 > photoIndex && group[$0].status == .unreviewed })
            ?? group.firstIndex(where: { $0.status == .unreviewed }) {
            photoIndex = next
            zoomed = false
        } else if section == .review {
            go(toGroup: groupIndex + 1)
        } else { step(1) }
    }

    func setStatus(_ ids: [UUID], _ status: Status) { if progress == nil { change(ids.map { ($0, status) }) } }

    private func change(_ changes: [(UUID, Status)]) {
        undoStack.append(changes.compactMap { id, _ in items[id].map { (id, $0.status) } })
        for (id, status) in changes { items[id]?.status = status }
        saveLater()
    }

    var canUndo: Bool { !undoStack.isEmpty && progress == nil }
    func undo() {
        guard canUndo, let last = undoStack.popLast() else { return }
        for (id, status) in last { items[id]?.status = status }
        if viewing, let id = last.first?.0, let g = queue.firstIndex(where: { $0.contains(id) }) {
            groupIndex = g
            photoIndex = queue[g].firstIndex(of: last.count == 1 ? id : (suggested?.id ?? id)) ?? 0
        }
        saveLater()
    }

    private func handle(_ e: NSEvent) -> Bool {
        guard viewing, progress == nil, report == nil, !showFinish, folder != nil, NSApp.modalWindow == nil,
              e.window?.attachedSheet == nil, !(e.window?.firstResponder is NSText),
              e.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        switch e.keyCode {
        case 123: step(-1)
        case 124: step(1)
        case 126: go(toGroup: groupIndex - 1)
        case 125: if groupIndex < queue.count { go(toGroup: groupIndex + 1) }
        case 36, 76: if current == nil { return false }; keepBest()
        case 49:
            guard current?.kind == .video, player != nil else { return false }
            if !e.isARepeat { playPause() } // holding space shouldn't flicker
        case 53: if section == .review { return false }; viewing = false
        default:
            switch e.charactersIgnoringModifiers?.lowercased() {
            case "k": mark(.keep)
            case "m": mark(.maybe)
            case "x": mark(.skip)
            case "z": if current?.kind == .photo { zoomed.toggle() }
            default: return false
            }
        }
        return true
    }

    // MARK: Long-running work

    private func run(_ job: @escaping () async -> Void) {
        guard work == nil else { return }
        work = Task { await job(); progress = nil; work = nil; saveNow() }
    }
    func cancel() { work?.cancel() }

    func importFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Import"
        panel.message = "Photos are copied. The folder you choose is not changed."
        if panel.runModal() == .OK, let url = panel.url { importFrom(url, name: url.lastPathComponent, since: nil) }
    }

    func importFirstDevice(since: Date?) {
        if let source = devices.sources.first { importFrom(source, since: since) } else {
            report = Report(title: "No device found yet", message: "Plug in your iPhone, camera or memory card and wait for it to appear in the sidebar. This can take a few seconds.")
        }
    }

    func importFrom(_ source: Source, since: Date?) {
        switch source.origin {
        case .card(let url): importFrom(url, name: source.name, since: since)
        case .device: run { await self.importDevice(source, since: since) }
        }
    }

    func importFrom(_ url: URL, name: String, since: Date?) {
        guard let folder else { return }
        let a = url.standardizedFileURL.path + "/", b = folder.root.path + "/"
        guard !a.hasPrefix(b), !b.hasPrefix(a) else {
            report = Report(title: "That folder contains your library", message: "Choose a different folder to import from.")
            return
        }
        run {
            self.progress = Progress(title: "Looking at \(name)")
            let found = await Task.detached { await Importer.scan(url) }.value
            let fresh = found.filter { !self.seen.contains($0.fingerprint) && $0.date >= since ?? .distantPast }
            var tally = Tally(found: found.count)
            do { try Importer.checkSpace(folder, needed: fresh.reduce(0) { $0 + $1.bytes }) } catch {
                self.report = Report(title: "Import didn't start", message: error.localizedDescription)
                return
            }
            var known = Set(self.items.values.map(\.sha256))
            self.progress = Progress(title: "Copying from \(name)", total: fresh.count)
            for c in fresh {
                if Task.isCancelled { tally.stopped = true; break }
                self.progress?.detail = c.main.lastPathComponent
                do {
                    let snapshot = known
                    let result = try await Task.detached { try await Importer.add(c, to: folder, known: snapshot) }.value
                    self.record(result, &known, &tally)
                    self.seen.insert(c.fingerprint)
                } catch {
                    tally.problems.append("\(c.main.lastPathComponent): \(error.localizedDescription)")
                    if !LibraryFolder.isLibrary(folder.root) { break }
                }
                self.progress?.done += 1
                if self.progress!.done % 50 == 0 { self.saveNow() }
            }
            await self.wrapUp(tally, name: name, checked: "Every copy was read back and matches the original.")
        }
    }

    private struct Tally { var found = 0, added = 0, duplicates = 0, stopped = false, problems: [String] = [] }

    private func record(_ result: ImportResult, _ known: inout Set<String>, _ tally: inout Tally) {
        switch result {
        case .added(let item):
            items[item.id] = item
            known.insert(item.sha256)
            tally.added += 1
        case .duplicate: tally.duplicates += 1
        }
    }

    private func importDevice(_ source: Source, since: Date?) async {
        guard let folder else { return }
        progress = Progress(title: "Reading \(source.name)")
        defer { devices.close(source) }
        var tally = Tally()
        do {
            devices.onLocked = { [weak self] in self?.progress?.detail = $0 }
            let all = try await devices.files(on: source)
            tally.found = all.count
            let fresh = all.filter { !seen.contains($0.fingerprint) && $0.date >= since ?? .distantPast }
            try Importer.checkSpace(folder, needed: fresh.reduce(0) { $0 + $1.size })
            // Download files that share a name together, so a Live Photo and its clip stay a pair.
            let sets = Dictionary(grouping: fresh) { $0.folder + "/" + ($0.name as NSString).deletingPathExtension.lowercased() }
                .values.sorted { $0[0].date < $1[0].date }
            var known = Set(items.values.map(\.sha256))
            progress = Progress(title: "Copying from \(source.name)", total: sets.count)
            for set in sets {
                if Task.isCancelled { tally.stopped = true; break }
                progress?.detail = set[0].name
                do {
                    let snapshot = known
                    let results = try await Task.detached { () -> [ImportResult] in
                        let stage = try Importer.newStage(folder)
                        defer { try? FileManager.default.removeItem(at: stage) }
                        var urls: [URL] = []
                        for f in set { urls.append(try await DeviceWatcher.download(f, to: stage)) }
                        var results: [ImportResult] = []
                        for group in await Importer.pair(urls) {
                            let sha = try LibraryFolder.sha256(group.main)
                            if snapshot.contains(sha) { results.append(.duplicate); continue }
                            let staged = ([group.main] + group.companions).map { Staged(url: $0, name: $0.lastPathComponent) }
                            results.append(.added(try await Importer.commit(staged, kind: group.kind, sha: sha, folder: folder)))
                        }
                        return results
                    }.value
                    for r in results { record(r, &known, &tally) }
                    for f in set { seen.insert(f.fingerprint) }
                } catch {
                    tally.problems.append("\(set[0].name): \(error.localizedDescription)")
                    if !devices.sources.contains(where: { $0.id == source.id }) || !LibraryFolder.isLibrary(folder.root) { break }
                }
                progress?.done += 1
                if progress!.done % 50 == 0 { saveNow() }
            }
        } catch is CancellationError {
            return
        } catch {
            report = Report(title: "Couldn't import from \(source.name)", message: error.localizedDescription)
            return
        }
        await wrapUp(tally, name: source.name, checked: "Every file arrived at its full size.")
    }

    private func wrapUp(_ t: Tally, name: String, checked: String) async {
        saveNow()
        if !Task.isCancelled { await analyzeNew() }
        section = .review
        openSection()
        var parts: [String] = []
        if t.added > 0 { parts.append("\(t.added) new. \(checked)") }
        if t.duplicates > 0 { parts.append("\(t.duplicates) already in your library under another name.") }
        if t.added == 0 && t.duplicates == 0 && t.problems.isEmpty { parts.append(t.found == 0 ? "No photos or videos found." : "Nothing new since last time.") }
        if t.stopped { parts.append("You stopped early. Import again to continue where it left off.") }
        if !t.problems.isEmpty { parts.append("\(t.problems.count) couldn't be copied, so don't erase \(name) yet.") }
        report = Report(title: t.problems.isEmpty ? "Import finished" : "Import finished with problems", message: parts.joined(separator: "\n"), problems: t.problems)
    }

    private func analyzeNew() async {
        guard let folder else { return }
        let fresh = live.filter { $0.group == nil }
        guard !fresh.isEmpty else { return }
        progress = Progress(title: "Grouping similar shots", total: fresh.count)
        var analyses: [UUID: Analysis] = [:]
        await withTaskGroup(of: (UUID, Analysis).self) { group in
            var next = fresh.makeIterator()
            func add() {
                guard !Task.isCancelled, let item = next.next() else { return }
                group.addTask(priority: .userInitiated) { (item.id, await Analyzer.analyze(item, in: folder)) }
            }
            for _ in 0..<4 { add() }
            for await (id, analysis) in group {
                analyses[id] = analysis
                progress?.done += 1
                add()
            }
        }
        if Task.isCancelled { return } // picked up again next time the library opens
        let done = analyses
        for item in await Task.detached(operation: { Grouper.group(fresh, done) }).value { items[item.id] = item }
        openSection()
    }

    // MARK: Finish

    func finish(shrink: Bool, includeUnreviewed: Bool) {
        guard let folder else { return }
        run {
            if includeUnreviewed { for i in self.live where i.status == .unreviewed { self.items[i.id]?.status = .maybe } }
            let todo = self.live.filter { $0.needsFinish(shrink: shrink) }
            self.progress = Progress(title: "Storing your photos", total: todo.count)
            var kept = 0, shrunk = 0, held = 0, unshrunk = 0, saved: Int64 = 0
            var problems: [String] = []
            for item in todo {
                if Task.isCancelled { break }
                self.progress?.detail = item.name
                do {
                    let done = try await Task.detached { try Finisher.apply(item, in: folder, shrink: shrink) }.value
                    self.items[item.id] = done
                    if done.status == .keep { kept += 1 }
                    if done.status == .skip { held += 1 }
                    if done.shrinkDeclined && !item.shrinkDeclined { unshrunk += 1 }
                    if done.shrunkAt != nil && item.shrunkAt == nil { shrunk += 1; saved += item.bytes - done.bytes }
                } catch { problems.append("\(item.name): \(error.localizedDescription)") }
                self.progress?.done += 1
                if self.progress!.done % 50 == 0 { self.saveNow() }
            }
            self.undoStack = []
            self.openSection()
            var lines: [String] = []
            if kept > 0 { lines.append("\(kept) keepers are in the “\(LibraryFolder.google)” folder, ready to upload.") }
            if shrunk > 0 { lines.append("\(shrunk) maybes shrunk. That frees \(saved.fileSize) once you clear the held originals.") }
            if unshrunk > 0 { lines.append("\(unshrunk) maybes left as they were, because shrinking wouldn't save enough or didn't pass the quality check.") }
            if held > 0 { lines.append("\(held) skipped photos moved to “\(LibraryFolder.held)”.") }
            if lines.isEmpty { lines.append("Everything was already in place.") }
            self.report = Report(title: problems.isEmpty ? "All stored" : "Stored, with problems", message: lines.joined(separator: "\n"), problems: problems)
        }
    }

    var expired: [Item] { live.filter { Finisher.isExpired($0) } }

    func trashExpired() {
        guard let folder else { return }
        let list = expired
        run {
            self.progress = Progress(title: "Moving to Trash", total: list.count)
            var problems: [String] = []
            for item in list {
                do { self.items[item.id] = try Finisher.trashHeld(item, in: folder) } catch { problems.append("\(item.name): \(error.localizedDescription)") }
                self.progress?.done += 1
            }
            self.report = Report(title: "Moved to Trash", message: "The space is freed when you empty the Trash.", problems: problems)
        }
    }

    func reveal(_ item: Item) { if let folder { NSWorkspace.shared.activateFileViewerSelecting([folder.url(item.path)]) } }
    func showGoogleFolder() { if let folder { NSWorkspace.shared.open(folder.url(LibraryFolder.google)) } }
}

extension Int64 { var fileSize: String { ByteCountFormatter.string(fromByteCount: self, countStyle: .file) } }
