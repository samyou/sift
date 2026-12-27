import Foundation
import Security

/// A newer version published on GitHub.
public struct Update: Sendable, Equatable {
    public let version: String
    public let page: URL
    public let download: URL

    public static let feed = URL(string: "https://api.github.com/repos/samyou/sift/releases/latest")!

    /// Reads GitHub's "latest release" answer. Drafts and pre-releases never appear there.
    public static func parse(_ data: Data) throws -> Update {
        struct Release: Decodable {
            struct Asset: Decodable { let name: String; let browser_download_url: URL }
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        let r = try JSONDecoder().decode(Release.self, from: data)
        guard let dmg = r.assets.first(where: { $0.name.hasSuffix(".dmg") }),
              dmg.browser_download_url.scheme == "https", dmg.browser_download_url.host == "github.com" else {
            throw SiftError("The latest release has no download yet.")
        }
        return Update(version: r.tag_name.hasPrefix("v") ? String(r.tag_name.dropFirst()) : r.tag_name,
                      page: r.html_url, download: dmg.browser_download_url)
    }

    /// Compares version numbers part by part, so 0.10.0 is newer than 0.9.0.
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let parts = { (s: String) in s.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 } }
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The developer team that signed the running app, or nil for a copy built from source.
    public static var runningTeam: String? {
        var code: SecCode?
        var still: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &still) == errSecSuccess, let still,
              SecCodeCopySigningInformation(still, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess else { return nil }
        return (info as? [CFString: Any])?[kSecCodeInfoTeamIdentifier] as? String
    }

    /// Accepts an app only if it's undamaged, is Sift, comes from the same developer and was notarized by Apple.
    public static func verify(_ app: URL, team: String, version: String) throws {
        guard team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil else { throw SiftError("Unexpected developer team") }
        let rule = "anchor apple generic and identifier \"xyz.samyou.sift\" and certificate leaf[subject.OU] = \"\(team)\""
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and notarized"
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else {
            throw SiftError("The download didn't pass the security check, so it wasn't installed.")
        }
        let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard plist?["CFBundleShortVersionString"] as? String == version else {
            throw SiftError("The download isn't the version it claims to be, so it wasn't installed.")
        }
    }

    /// Copies the app out of a downloaded disk image, checks it, and swaps it in for the installed one.
    public static func install(_ dmg: URL, over app: URL, team: String, version: String) throws {
        let fm = FileManager.default
        let mount = fm.temporaryDirectory.appendingPathComponent("sift-update-\(UUID().uuidString)")
        try run("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", mount.path, dmg.path])
        defer { try? run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        // Same drive as the installed app, so the final swap is a single step that can't half-finish.
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: staging) }
        let fresh = staging.appendingPathComponent("Sift.app")
        try run("/usr/bin/ditto", [mount.appendingPathComponent("Sift.app").path, fresh.path])
        try verify(fresh, team: team, version: version)
        _ = try fm.replaceItemAt(app, withItemAt: fresh)
    }

    static func run(_ tool: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw SiftError("The update couldn't be unpacked.") }
    }
}
