import AppKit

/// True when `latest` is a higher dotted version than `current`.
func isNewer(_ latest: String, than current: String) -> Bool {
    latest.compare(current, options: .numeric) == .orderedDescending
}

/// The version of a release tag such as "v1.2.0"; nil for any other text.
func releaseVersion(fromTag tag: String) -> String? {
    guard tag.range(of: #"^v\d+(\.\d+)*$"#, options: .regularExpression) != nil else { return nil }
    return String(tag.dropFirst())
}

/// Looks for a newer GitHub release once a day. It installs only after a click, with Homebrew.
@MainActor
final class Updater: NSObject {
    let item = NSMenuItem(title: "Check for Updates…", action: #selector(clicked), keyEquivalent: "")

    private let latestRelease = URL(string: "https://api.github.com/repos/gitsoufiane/owlbar/releases/latest")
    private let brew = "/opt/homebrew/bin/brew"
    private let app = "/Applications/Owlbar.app"
    private let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private var available: String?

    func start() {
        item.target = self
        item.toolTip = "Owlbar \(current)"
        Timer.scheduledTimer(timeInterval: 86_400, target: self, selector: #selector(checkQuietly), userInfo: nil, repeats: true)
        checkQuietly()
    }

    @objc private func checkQuietly() {
        Task { try? await check() }
    }

    @objc private func clicked() {
        if let available {
            install(available)
            return
        }
        Task {
            do {
                try await check()
                if available == nil { tell("Owlbar \(current) is the newest version.") }
            } catch {
                tell("Could not check for updates.", error.localizedDescription)
            }
        }
    }

    private func check() async throws {
        struct Release: Decodable {
            let tag: String
            enum CodingKeys: String, CodingKey { case tag = "tag_name" }
        }
        guard let latestRelease else { throw URLError(.badURL) }
        let request = URLRequest(url: latestRelease, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let latest = releaseVersion(fromTag: try JSONDecoder().decode(Release.self, from: data).tag)
        else { throw URLError(.badServerResponse) }
        available = isNewer(latest, than: current) ? latest : nil
        item.title = available.map { "Update to \($0)" } ?? "Check for Updates…"
    }

    private func install(_ wanted: String) {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("owlbar-update.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "\(brew) update && \(brew) upgrade gitsoufiane/tap/owlbar && /opt/homebrew/bin/owlbar --copy-only"]
        process.terminationHandler = { finished in
            let status = finished.terminationStatus
            Task { @MainActor in self.finishInstall(wanted, status: status, log: log) }
        }
        do {
            let output = try FileHandle(forWritingTo: log)
            process.standardOutput = output
            process.standardError = output
            try process.run()
            item.title = "Updating…"
            item.action = nil
        } catch {
            tell("Could not start the update.", error.localizedDescription)
        }
    }

    private func finishInstall(_ wanted: String, status: Int32, log: URL) {
        item.action = #selector(clicked)
        item.title = "Update to \(wanted)"
        let installed = NSDictionary(contentsOfFile: app + "/Contents/Info.plist")?["CFBundleShortVersionString"] as? String
        guard status == 0, let installed, !isNewer(wanted, than: installed) else {
            tell("The update to \(wanted) failed.", "Details: \(log.path)")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app), configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    self.tell("Updated, but the new version did not start.", error.localizedDescription)
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }

    private func tell(_ message: String, _ detail: String = "") {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        NSApp.activate()
        alert.runModal()
    }
}
