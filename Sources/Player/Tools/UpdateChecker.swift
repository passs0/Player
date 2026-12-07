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
                let dmgURL = release.assets.first(where: { $0.name.hasSuffix(".dmg") })
                    .flatMap { URL(string: $0.browser_download_url) }
                let releaseURL = URL(string: release.html_url)

                if isVersion(latest, newerThan: current), let actionURL = dmgURL ?? releaseURL {
                    let alert = NSAlert()
                    alert.messageText = "A new version of \(appName) is available."
                    alert.informativeText = "\(appName) \(latest) is available — you have \(current)."
                    alert.alertStyle = .informational
                    alert.addButton(withTitle: dmgURL != nil ? "Install Update" : "Download")
                    alert.addButton(withTitle: "View on GitHub")
                    alert.addButton(withTitle: "Later")
                    NSApp.activate(ignoringOtherApps: true)
                    let choice = alert.runModal()
                    if choice == .alertFirstButtonReturn {
                        if let dmgURL {
                            await downloadAndInstallDMG(from: dmgURL, appName: appName, fallbackURL: releaseURL)
                        } else {
                            NSWorkspace.shared.open(actionURL)
                        }
                    } else if choice == .alertSecondButtonReturn, let releaseURL {
                        NSWorkspace.shared.open(releaseURL)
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
                presentError(title: "Unable to Check for Updates", message: error.localizedDescription, fallbackURL: nil)
            }
        }
    }

    private static func downloadAndInstallDMG(from dmgURL: URL, appName: String, fallbackURL: URL?) async {
        do {
            let (downloadedURL, response) = try await URLSession.shared.download(from: dmgURL)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                throw URLError(.badServerResponse)
            }

            let tempDMG = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-\(dmgURL.lastPathComponent)")
            try? FileManager.default.removeItem(at: tempDMG)
            try FileManager.default.moveItem(at: downloadedURL, to: tempDMG)
            defer { try? FileManager.default.removeItem(at: tempDMG) }

            let installTarget = try await Task.detached(priority: .userInitiated) {
                try installApp(fromDMG: tempDMG)
            }.value

            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            try await NSWorkspace.shared.openApplication(at: installTarget, configuration: config)
            NSApp.terminate(nil)
        } catch {
            presentError(
                title: "Update Installation Failed",
                message: "Could not install \(appName) automatically: \(error.localizedDescription)",
                fallbackURL: fallbackURL
            )
        }
    }

    private nonisolated static func installApp(fromDMG dmgURL: URL) throws -> URL {
        let mountOut = try runProcess("/usr/bin/hdiutil", args: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-plist"])
        guard let plist = try PropertyListSerialization.propertyList(from: mountOut, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPath = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw NSError(domain: "UpdateChecker", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to mount update disk image."])
        }
        let mountURL = URL(fileURLWithPath: mountPath)
        defer {
            _ = try? runProcess("/usr/bin/hdiutil", args: ["detach", mountPath, "-quiet"])
        }

        let contents = try FileManager.default.contentsOfDirectory(at: mountURL, includingPropertiesForKeys: nil)
        guard let sourceApp = contents.first(where: { $0.pathExtension == "app" }) else {
            throw NSError(domain: "UpdateChecker", code: 2, userInfo: [NSLocalizedDescriptionKey: "No application bundle found in disk image."])
        }

        let currentBundle = Bundle.main.bundleURL
        let destURL: URL
        if currentBundle.pathExtension == "app",
           !currentBundle.path.contains("/AppTranslocation/"),
           FileManager.default.isWritableFile(atPath: currentBundle.deletingLastPathComponent().path) {
            destURL = currentBundle
        } else {
            destURL = URL(fileURLWithPath: "/Applications").appendingPathComponent(sourceApp.lastPathComponent)
        }

        let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent("update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let stagedApp = stagingDir.appendingPathComponent(sourceApp.lastPathComponent)
        try FileManager.default.copyItem(at: sourceApp, to: stagedApp)

        if FileManager.default.fileExists(atPath: destURL.path) {
            _ = try FileManager.default.replaceItemAt(destURL, withItemAt: stagedApp)
        } else {
            try FileManager.default.moveItem(at: stagedApp, to: destURL)
        }
        return destURL
    }

    private nonisolated static func runProcess(_ path: String, args: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "UpdateChecker", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Command \(path) failed with status \(proc.terminationStatus)."
            ])
        }
        return data
    }

    private static func presentError(title: String, message: String, fallbackURL: URL?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        if let fallbackURL {
            alert.addButton(withTitle: "Open GitHub")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(fallbackURL)
            }
        } else {
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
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
