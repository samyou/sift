import SwiftUI
import SiftCore

@MainActor
final class Updater: ObservableObject {
    enum Phase: Equatable { case idle, checking, upToDate, available, downloading, installing, failed(String) }
    @Published var phase: Phase = .idle
    @Published var update: Update?
    @Published var showSheet = false
    /// The sheet can't be closed while the app is being replaced.
    var isBusy: Bool { phase == .downloading || phase == .installing }

    static let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    private var task: Task<Void, Never>?

    /// Looks at most once a day while up to date, and stays silent unless there's something new.
    func checkQuietly() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: "autoUpdateCheck") as? Bool ?? true,
              Date().timeIntervalSince(defaults.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast) > 86_400 else { return }
        Task { if let found = try? await fetch() { update = found; phase = .available } }
    }

    func check() {
        guard !isBusy else { showSheet = true; return }
        showSheet = true
        phase = .checking
        task = Task {
            do {
                update = try await fetch()
                phase = update == nil ? .upToDate : .available
            } catch { if !Task.isCancelled { phase = .failed("Couldn't check for updates. \(error.localizedDescription)") } }
        }
    }

    private func fetch() async throws -> Update? {
        var request = URLRequest(url: Update.feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SiftError("GitHub didn't answer as expected. Try again later.") }
        let latest = try Update.parse(data)
        guard Update.isNewer(latest.version, than: Self.current) else {
            UserDefaults.standard.set(Date(), forKey: "lastUpdateCheck")
            return nil
        }
        // Not counted as today's check, so the button comes back on every launch until the update is installed.
        UserDefaults.standard.removeObject(forKey: "lastUpdateCheck")
        return latest
    }

    /// Why this copy can't replace itself, if it can't.
    var obstacle: String? {
        let app = Bundle.main.bundleURL
        if Update.runningTeam == nil { return "This copy was built from source, so it can't update itself. Download the new version instead." }
        if app.path.contains("/AppTranslocation/") || app.path.hasPrefix("/Volumes/") || !FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path) {
            return "Sift can't update itself from where it is now. Drag it into Applications and open it from there, or download the new version."
        }
        return nil
    }

    func install() {
        guard let update, let team = Update.runningTeam, obstacle == nil, !isBusy else { return }
        phase = .downloading
        task = Task {
            do {
                let (temp, response) = try await URLSession.shared.download(from: update.download)
                let dmg = temp.deletingLastPathComponent().appendingPathComponent("Sift-\(UUID().uuidString).dmg")
                try FileManager.default.moveItem(at: temp, to: dmg)
                defer { try? FileManager.default.removeItem(at: dmg) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SiftError("The download failed. Try again later.") }
                try Task.checkCancellation()
                phase = .installing
                let app = Bundle.main.bundleURL
                try await Task.detached { try Update.install(dmg, over: app, team: team, version: update.version) }.value
                relaunch(app)
            } catch {
                phase = Task.isCancelled ? .available : .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        guard phase != .installing else { return }
        task?.cancel()
        showSheet = false
        phase = update == nil ? .idle : .available
    }

    /// Waits for this copy to quit, which saves the library, then opens the new one.
    private func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$2\"", "sh",
                       "\(ProcessInfo.processInfo.processIdentifier)", app.path]
        try? p.run()
        showSheet = false
        // A sheet that is still closing can hold up quitting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { NSApp.terminate(nil) }
    }
}

struct UpdateSheet: View {
    @ObservedObject var updater: Updater

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch updater.phase {
            case .idle, .checking:
                Text("Checking for updates").font(.headline)
                ProgressView().progressViewStyle(.linear)
                buttons { Button("Cancel") { updater.cancel() }.keyboardShortcut(.cancelAction) }
            case .upToDate:
                Text("Sift is up to date").font(.headline)
                Text("You have version \(Updater.current).").foregroundStyle(.secondary)
                buttons { Button("OK") { updater.cancel() }.keyboardShortcut(.defaultAction) }
            case .available:
                Text("Sift \(updater.update?.version ?? "") is available").font(.headline)
                Text(updater.obstacle ?? "You have \(Updater.current). Sift will close and reopen. Your library isn't touched.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                buttons {
                    if let page = updater.update?.page { Link("What's New", destination: page) }
                    Spacer()
                    Button("Later") { updater.cancel() }.keyboardShortcut(.cancelAction)
                    if updater.obstacle == nil {
                        Button("Update and Reopen") { updater.install() }.keyboardShortcut(.defaultAction)
                    } else if let page = updater.update?.page {
                        Button("Open Download Page") { NSWorkspace.shared.open(page); updater.cancel() }.keyboardShortcut(.defaultAction)
                    }
                }
            case .downloading:
                Text("Downloading Sift \(updater.update?.version ?? "")").font(.headline)
                ProgressView().progressViewStyle(.linear)
                buttons { Button("Cancel") { updater.cancel() }.keyboardShortcut(.cancelAction) }
            case .installing:
                Text("Checking and installing").font(.headline)
                ProgressView().progressViewStyle(.linear)
                Text("Sift will reopen in a moment.").foregroundStyle(.secondary)
            case .failed(let message):
                Text("The update didn't finish").font(.headline)
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                buttons {
                    if let page = updater.update?.page { Link("Download Page", destination: page) }
                    Spacer()
                    Button("OK") { updater.cancel() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20).frame(width: 420)
        .interactiveDismissDisabled(updater.isBusy)
    }

    private func buttons<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        HStack { content() }.frame(maxWidth: .infinity, alignment: .trailing)
    }
}
