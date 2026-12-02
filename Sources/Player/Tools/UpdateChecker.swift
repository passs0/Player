import AppKit
import Foundation

@MainActor
enum UpdateChecker {
    private struct LatestRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
        let tag_name: String
        let html_url: String
        let assets: [Asset]
    }

    static func check(repo: String, appName: String, fallbackURL: URL? = nil) {
        let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        guard let apiURL = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return }

        Task {
            var request = URLRequest(url: apiURL, timeoutInterval: 10)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue(appName, forHTTPHeaderField: "User-Agent")

            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 404, let fallback = fallbackURL ?? URL(string: "https://github.com/\(repo)/releases") {
                    presentFallback(appName: appName, current: current, url: fallback)
                    return
                }
                guard (200..<300).contains(status) else {
                    throw URLError(.badServerResponse)
                }

                let release = try JSONDecoder().decode(LatestRelease.self, from: data)
                let latest = release.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let downloadURL = release.assets.first(where: { $0.name.hasSuffix(".dmg") })
                    .flatMap { URL(string: $0.browser_download_url) }
                    ?? URL(string: release.html_url)

                if isVersion(latest, newerThan: current), let downloadURL {
                    let alert = NSAlert()
                    alert.messageText = "A new version of \(appName) is available."
                    alert.informativeText = "\(appName) \(latest) is available — you have \(current)."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "Download")
                    alert.addButton(withTitle: "Later")
                    NSApp.activate(ignoringOtherApps: true)
                    if alert.runModal() == .alertFirstButtonReturn {
                        NSWorkspace.shared.open(downloadURL)
                    }
                } else {
                    let alert = NSAlert()
                    alert.messageText = "You’re up to date."
                    alert.informativeText = "\(appName) \(current) is currently the newest version available."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: "OK")
                    NSApp.activate(ignoringOtherApps: true)
                    alert.runModal()
                }
            } catch {
                if let fallback = fallbackURL {
                    presentFallback(appName: appName, current: current, url: fallback)
                    return
                }
                let alert = NSAlert()
                alert.messageText = "Unable to Check for Updates"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    private static func presentFallback(appName: String, current: String, url: URL) {
        let alert = NSAlert()
        alert.messageText = "Check for Updates on GitHub"
        alert.informativeText = "Current installed version: \(appName) \(current)."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open GitHub")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(url)
        }
    }

    private static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        let a = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let b = rhs.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av > bv }
        }
        return false
    }
}
