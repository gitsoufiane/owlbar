import AppKit

let fanHelperInstalledPath = "/Library/PrivilegedHelperTools/local.soufiane.owlbar.fan"
let fanHelperSudoersPath = "/etc/sudoers.d/owlbar-fan"

let fanAutoBoostEnabledKey = "fanAutoBoostEnabled"
let fanAutoBoostTriggerKey = "fanAutoBoostTriggerTempC"

let autoBoostPresets: [(trigger: Int, release: Int, label: String)] = [
    (80, 65, "Cool"),
    (85, 70, "Balanced"),
    (90, 75, "Quiet"),
]
let autoBoostDefaultTriggerTempC = 85
let autoBoostTriggerSustainSeconds: TimeInterval = 6
let autoBoostReleaseSustainSeconds: TimeInterval = 3
let autoBoostMinimumHoldSeconds: TimeInterval = 30

func normalizedAutoBoostTrigger(_ raw: Int) -> Int {
    autoBoostPresets.contains(where: { $0.trigger == raw }) ? raw : autoBoostDefaultTriggerTempC
}

func autoBoostReleaseTemp(for trigger: Int) -> Int {
    autoBoostPresets.first(where: { $0.trigger == trigger })?.release ?? (trigger - 15)
}

func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "Nominal"
    case .fair: return "Fair"
    case .serious: return "Serious (throttling)"
    case .critical: return "Critical (throttling)"
    @unknown default: return "Unknown"
    }
}

func thermalStateColor(_ state: ProcessInfo.ThermalState) -> NSColor? {
    switch state {
    case .serious: return .systemOrange
    case .critical: return .systemRed
    default: return nil
    }
}

enum FanMode: Equatable {
    case automatic
    case autoBoost
    case fullPower
}

enum FanControlState: Equatable {
    case automatic
    case starting
    case full
    case stopping
}

/// Smooths temperature spikes and applies hysteresis + minimum hold time to prevent fan hunting.
struct ThermalBoostController {
    var triggerTempC: Double
    var releaseTempC: Double
    let triggerSustainSeconds: TimeInterval
    let releaseSustainSeconds: TimeInterval
    let minimumHoldSeconds: TimeInterval
    let smoothingWindow: Int

    private var samples: [Double] = []
    private var hotSince: TimeInterval?
    private var coolSince: TimeInterval?
    private var boostStartedAt: TimeInterval?
    private(set) var isBoosting = false

    init(
        triggerTempC: Double = Double(autoBoostDefaultTriggerTempC),
        releaseTempC: Double = Double(autoBoostReleaseTemp(for: autoBoostDefaultTriggerTempC)),
        triggerSustainSeconds: TimeInterval = autoBoostTriggerSustainSeconds,
        releaseSustainSeconds: TimeInterval = autoBoostReleaseSustainSeconds,
        minimumHoldSeconds: TimeInterval = autoBoostMinimumHoldSeconds,
        smoothingWindow: Int = 4
    ) {
        self.triggerTempC = triggerTempC
        self.releaseTempC = releaseTempC
        self.triggerSustainSeconds = triggerSustainSeconds
        self.releaseSustainSeconds = releaseSustainSeconds
        self.minimumHoldSeconds = minimumHoldSeconds
        self.smoothingWindow = max(1, smoothingWindow)
    }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        hotSince = nil
        coolSince = nil
        boostStartedAt = nil
        isBoosting = false
    }

    mutating func adoptActiveBoost(now: TimeInterval) {
        hotSince = nil
        coolSince = nil
        boostStartedAt = now
        isBoosting = true
    }

    mutating func setThreshold(triggerTempC: Double, releaseTempC: Double) {
        self.triggerTempC = triggerTempC
        self.releaseTempC = releaseTempC
        hotSince = nil
        coolSince = nil
    }

    mutating func update(tempC: Double, now: TimeInterval) -> Bool {
        samples.append(tempC)
        if samples.count > smoothingWindow {
            samples.removeFirst(samples.count - smoothingWindow)
        }
        let smoothed = samples.reduce(0, +) / Double(samples.count)

        if !isBoosting {
            if smoothed >= triggerTempC {
                if hotSince == nil { hotSince = now }
                if let since = hotSince, now - since >= triggerSustainSeconds {
                    isBoosting = true
                    boostStartedAt = now
                    hotSince = nil
                    coolSince = nil
                }
            } else {
                hotSince = nil
            }
        } else {
            let heldLongEnough = boostStartedAt.map { now - $0 >= minimumHoldSeconds } ?? true
            if heldLongEnough && smoothed <= releaseTempC {
                if coolSince == nil { coolSince = now }
                if let since = coolSince, now - since >= releaseSustainSeconds {
                    isBoosting = false
                    boostStartedAt = nil
                    coolSince = nil
                }
            } else {
                coolSince = nil
            }
        }
        return isBoosting
    }
}

func isValidUsername(_ username: String) -> Bool {
    !username.isEmpty && username.range(of: #"^[a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func appleScriptQuote(_ value: String) -> String {
    let escaped = value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
    return "\"\(escaped)\""
}

func sudoersRule(username: String, helperPath: String = fanHelperInstalledPath) -> String? {
    guard isValidUsername(username) else { return nil }
    return "\(username) ALL=(root) NOPASSWD: \(helperPath) full, \(helperPath) auto"
}

func fanHelperInstallScript(
    sourcePath: String,
    username: String,
    destinationPath: String = fanHelperInstalledPath,
    sudoersPath: String = fanHelperSudoersPath
) -> String? {
    guard let rule = sudoersRule(username: username, helperPath: destinationPath) else { return nil }
    let parent = URL(fileURLWithPath: destinationPath).deletingLastPathComponent().path
    return [
        "set -eu",
        "tmp=$(mktemp /tmp/owlbar-fan-sudoers.XXXXXX)",
        "trap 'rm -f \"$tmp\"' EXIT",
        "install -d -m 755 -o root -g wheel \(shellQuote(parent))",
        "install -m 755 -o root -g wheel \(shellQuote(sourcePath)) \(shellQuote(destinationPath))",
        "printf '%s\\n' \(shellQuote(rule)) > \"$tmp\"",
        "chown root:wheel \"$tmp\"",
        "chmod 440 \"$tmp\"",
        "/usr/sbin/visudo -cf \"$tmp\"",
        "mv -f \"$tmp\" \(shellQuote(sudoersPath))",
    ].joined(separator: "; ")
}

func fanHelperUninstallScript(
    destinationPath: String = fanHelperInstalledPath,
    sudoersPath: String = fanHelperSudoersPath
) -> String {
    "rm -f \(shellQuote(destinationPath)) \(shellQuote(sudoersPath))"
}

func fanHelperNeedsInstall(installedVersion: String?, bundledVersion: String, sudoAllowed: Bool) -> Bool {
    !sudoAllowed || installedVersion != bundledVersion
}

func fanTemperatureLine(_ temperature: TemperatureSnapshot?) -> String? {
    guard let temperature else { return nil }
    var parts: [String] = []
    if let cpu = temperature.cpu { parts.append("CPU \(formatTemp(cpu))") }
    if let gpu = temperature.gpu { parts.append("GPU \(formatTemp(gpu))") }
    return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
}

func fanMenuTitle(
    snapshot: FanSnapshot?,
    temperature: TemperatureSnapshot? = nil,
    mode: FanMode = .automatic,
    state: FanControlState,
    thermalState: ProcessInfo.ThermalState = .nominal
) -> String {
    guard let snapshot else { return "Fan: Unavailable" }
    var metrics: [String] = []
    if let peak = temperature?.peak { metrics.append(formatTemp(peak)) }
    if let avg = snapshot.averageRPM { metrics.append(formatRPM(avg)) }
    let detail = metrics.isEmpty ? "" : " (\(metrics.joined(separator: " · ")))"
    let throttleSuffix = (thermalState == .serious || thermalState == .critical) ? " · Throttling" : ""

    switch state {
    case .starting:
        return "Fan: Turning on…"
    case .stopping:
        return "Fan: Switching to Auto…"
    case .full:
        let base = mode == .autoBoost ? "Fan: Auto-Boost • Full\(detail)" : "Fan: Full Power\(detail)"
        return base + throttleSuffix
    case .automatic:
        let base = mode == .autoBoost ? "Fan: Auto-Boost\(detail)" : "Fan: Auto\(detail)"
        return base + throttleSuffix
    }
}

private enum AdminScriptResult {
    case ok
    case cancelled
    case failed(String)
}

private func runAdminScript(_ shellCommand: String) -> AdminScriptResult {
    let process = Process()
    let stderrPipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = ["-e", "do shell script \(appleScriptQuote(shellCommand)) with administrator privileges"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = stderrPipe
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return .failed(error.localizedDescription)
    }
    if process.terminationStatus == 0 {
        return .ok
    }
    let message = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "Authorization failed."
    if message.contains("(-128)") {
        return .cancelled
    }
    return .failed(message)
}

private func commandOutput(_ path: String, _ arguments: [String]) -> (status: Int32, output: String)? {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
    } catch {
        return nil
    }
    let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return (process.terminationStatus, output)
}

private func uptimeSeconds() -> TimeInterval {
    TimeInterval(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
}

/// Manages read-only SMC fan/temperature monitoring, Auto-Boost, and the root helper for Full Power.
@MainActor
final class FanController: NSObject, NSMenuDelegate {
    let item = NSMenuItem(title: "Fan", action: nil, keyEquivalent: "")
    var onStateChange: (() -> Void)?

    private let smc: SMCClient?
    private let defaults: UserDefaults
    private let bundledHelperVersion = owlbarHelperVersion
    private let bundledHelperPath = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/OwlbarFan").path

    private(set) var mode: FanMode = .automatic
    private(set) var state: FanControlState = .automatic
    private(set) var triggerTempC: Int
    private var thermalBoost: ThermalBoostController
    private var snapshot: FanSnapshot?
    private var temperature: TemperatureSnapshot?
    private var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    private var helperProcess: Process?
    private var helperInput: FileHandle?
    private var stdoutRemainder = ""
    private var stderrText = ""
    private var lastHelperError: String?
    private var stopRequested = false
    private var isSubmenuOpen = false
    private var isBusyAuthorizing = false

    var isFullPowerActive: Bool {
        state == .full
    }

    init(smc: SMCClient? = SMCClient(), defaults: UserDefaults = .standard) {
        self.smc = smc
        self.defaults = defaults
        let savedTrigger = normalizedAutoBoostTrigger(defaults.integer(forKey: fanAutoBoostTriggerKey))
        self.triggerTempC = savedTrigger
        self.thermalBoost = ThermalBoostController(
            triggerTempC: Double(savedTrigger),
            releaseTempC: Double(autoBoostReleaseTemp(for: savedTrigger))
        )
        super.init()
        let submenu = NSMenu(title: "Fan")
        submenu.delegate = self
        submenu.autoenablesItems = false
        item.submenu = submenu
        refreshMenu()
        restoreAutoBoostIfAuthorized()
    }

    /// Re-arms Auto-Boost silently on launch if the user left it enabled and the helper is ready.
    private func restoreAutoBoostIfAuthorized() {
        guard defaults.bool(forKey: fanAutoBoostEnabledKey),
              snapshot != nil,
              temperature?.peak != nil
        else { return }
        let expectedVersion = bundledHelperVersion
        Task {
            let installedVersion = await Task.detached { installedFanHelperVersion() }.value
            let sudoAllowed = await Task.detached { isFanHelperSudoAllowed() }.value
            guard !fanHelperNeedsInstall(installedVersion: installedVersion, bundledVersion: expectedVersion, sudoAllowed: sudoAllowed),
                  self.mode == .automatic,
                  self.defaults.bool(forKey: fanAutoBoostEnabledKey)
            else { return }
            self.mode = .autoBoost
            self.thermalBoost.reset()
            self.onStateChange?()
            self.refreshMenu()
        }
    }

    /// Called once per second from the main timer to poll sensors and drive Auto-Boost.
    func tick(menuOpen: Bool) {
        thermalState = ProcessInfo.processInfo.thermalState
        let shouldPoll = menuOpen || isSubmenuOpen || state != .automatic || mode == .autoBoost
        guard shouldPoll else { return }
        snapshot = smc?.fanSnapshot()
        temperature = smc?.temperatureSnapshot()

        if mode == .autoBoost, let peak = temperature?.peak {
            let wantBoost = thermalBoost.update(tempC: peak, now: uptimeSeconds())
            if wantBoost && helperProcess == nil && state == .automatic && !isBusyAuthorizing {
                startFullPowerHelper()
                return
            } else if !wantBoost && helperProcess != nil && state != .stopping {
                stopHelper()
                return
            }
        }
        updateMenuUI()
    }

    /// Refreshes displayed readings without advancing the Auto-Boost smoothing window.
    func refreshMenu() {
        thermalState = ProcessInfo.processInfo.thermalState
        snapshot = smc?.fanSnapshot()
        temperature = smc?.temperatureSnapshot()
        updateMenuUI()
    }

    private func updateMenuUI() {
        item.title = fanMenuTitle(
            snapshot: snapshot,
            temperature: temperature,
            mode: mode,
            state: state,
            thermalState: thermalState
        )
        item.isEnabled = snapshot != nil
        if isSubmenuOpen, let submenu = item.submenu {
            rebuildSubmenu(submenu)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMenu()
        rebuildSubmenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isSubmenuOpen = true
        refreshMenu()
        rebuildSubmenu(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        isSubmenuOpen = false
    }

    private func rebuildSubmenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let snapshot else {
            let unavailable = NSMenuItem(title: "No fans detected", action: nil, keyEquivalent: "")
            unavailable.isEnabled = false
            menu.addItem(unavailable)
            return
        }

        if let tempLine = fanTemperatureLine(temperature) {
            let tempItem = NSMenuItem(title: tempLine, action: nil, keyEquivalent: "")
            tempItem.isEnabled = false
            tempItem.attributedTitle = NSAttributedString(
                string: tempLine,
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)]
            )
            menu.addItem(tempItem)
        }

        let thermalTitle = "Thermal — \(thermalStateLabel(thermalState))"
        let thermalItem = NSMenuItem(title: thermalTitle, action: nil, keyEquivalent: "")
        thermalItem.isEnabled = false
        var thermalAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: thermalStateColor(thermalState) != nil ? .semibold : .regular),
        ]
        if let color = thermalStateColor(thermalState) {
            thermalAttrs[.foregroundColor] = color
        }
        thermalItem.attributedTitle = NSAttributedString(string: thermalTitle, attributes: thermalAttrs)
        menu.addItem(thermalItem)

        for fan in snapshot.fans {
            let title = "Fan \(fan.index + 1) — \(formatRPM(fan.actual)) / \(formatRPM(fan.max))"
            let reading = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            reading.isEnabled = false
            reading.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)]
            )
            menu.addItem(reading)
        }

        menu.addItem(.separator())

        let autoItem = NSMenuItem(title: "Automatic", action: #selector(chooseAutomatic), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = mode == .automatic ? .on : .off
        autoItem.isEnabled = !isBusyAuthorizing && state != .stopping
        menu.addItem(autoItem)

        let releaseTemp = autoBoostReleaseTemp(for: triggerTempC)
        let autoBoostTitle: String
        if mode == .autoBoost && state == .full {
            autoBoostTitle = "Auto-Boost (≥ \(triggerTempC) °C · active)"
        } else if mode == .autoBoost && state == .starting {
            autoBoostTitle = "Auto-Boost (starting…)"
        } else {
            autoBoostTitle = "Auto-Boost (≥ \(triggerTempC) °C)"
        }
        let autoBoostItem = NSMenuItem(title: autoBoostTitle, action: #selector(chooseAutoBoost), keyEquivalent: "")
        autoBoostItem.target = self
        autoBoostItem.state = mode == .autoBoost ? .on : .off
        autoBoostItem.isEnabled = !isBusyAuthorizing && temperature?.peak != nil && state != .stopping
        autoBoostItem.toolTip = "Switches to Full Power at \(triggerTempC) °C (sustained \(Int(autoBoostTriggerSustainSeconds))s) and returns to Automatic at \(releaseTemp) °C."
        menu.addItem(autoBoostItem)

        let thresholdItem = NSMenuItem(title: "Auto-Boost Threshold", action: nil, keyEquivalent: "")
        let thresholdMenu = NSMenu(title: "Auto-Boost Threshold")
        thresholdMenu.autoenablesItems = false
        for preset in autoBoostPresets {
            let entry = NSMenuItem(
                title: "\(preset.trigger) °C — \(preset.label) (off ≤ \(preset.release) °C)",
                action: #selector(chooseThreshold(_:)),
                keyEquivalent: ""
            )
            entry.target = self
            entry.tag = preset.trigger
            entry.state = triggerTempC == preset.trigger ? .on : .off
            entry.isEnabled = !isBusyAuthorizing
            thresholdMenu.addItem(entry)
        }
        thresholdItem.submenu = thresholdMenu
        menu.addItem(thresholdItem)

        let fullTitle = (mode == .fullPower && state == .starting) ? "Full Power (starting…)" : "Full Power"
        let fullItem = NSMenuItem(title: fullTitle, action: #selector(chooseFullPower), keyEquivalent: "")
        fullItem.target = self
        fullItem.state = mode == .fullPower ? .on : .off
        fullItem.isEnabled = !isBusyAuthorizing && state != .stopping && !(mode == .fullPower && state == .starting)
        menu.addItem(fullItem)

        if FileManager.default.isExecutableFile(atPath: fanHelperInstalledPath) {
            menu.addItem(.separator())
            let uninstallItem = NSMenuItem(title: "Uninstall Fan Helper…", action: #selector(chooseUninstall), keyEquivalent: "")
            uninstallItem.target = self
            uninstallItem.isEnabled = !isBusyAuthorizing
            menu.addItem(uninstallItem)
        }
    }

    @objc private func chooseAutomatic() {
        defaults.set(false, forKey: fanAutoBoostEnabledKey)
        mode = .automatic
        thermalBoost.reset()
        stopHelper()
    }

    @objc private func chooseAutoBoost() {
        guard !isBusyAuthorizing, mode != .autoBoost else { return }
        guard smc?.fanSnapshot() != nil, smc?.temperatureSnapshot()?.peak != nil else { return }
        ensureHelperReady { [weak self] in
            guard let self else { return }
            self.defaults.set(true, forKey: fanAutoBoostEnabledKey)
            self.mode = .autoBoost
            if self.helperProcess != nil && (self.state == .full || self.state == .starting) {
                self.thermalBoost.adoptActiveBoost(now: uptimeSeconds())
            } else {
                self.thermalBoost.reset()
            }
            self.onStateChange?()
            self.refreshMenu()
        }
    }

    @objc private func chooseThreshold(_ sender: NSMenuItem) {
        let chosen = normalizedAutoBoostTrigger(sender.tag)
        triggerTempC = chosen
        defaults.set(chosen, forKey: fanAutoBoostTriggerKey)
        thermalBoost.setThreshold(
            triggerTempC: Double(chosen),
            releaseTempC: Double(autoBoostReleaseTemp(for: chosen))
        )
        refreshMenu()
    }

    @objc private func chooseFullPower() {
        guard !isBusyAuthorizing, mode != .fullPower else { return }
        guard smc?.fanSnapshot() != nil else { return }
        ensureHelperReady { [weak self] in
            guard let self else { return }
            self.defaults.set(false, forKey: fanAutoBoostEnabledKey)
            self.mode = .fullPower
            self.thermalBoost.reset()
            if self.helperProcess == nil {
                self.startFullPowerHelper()
            } else {
                self.onStateChange?()
                self.refreshMenu()
            }
        }
    }

    private func ensureHelperReady(onReady: @escaping @MainActor () -> Void) {
        guard FileManager.default.isExecutableFile(atPath: bundledHelperPath) else {
            tell("Fan helper is missing from Owlbar.app.", "Rebuild or reinstall Owlbar and try again.")
            return
        }
        isBusyAuthorizing = true
        refreshMenu()
        let expectedVersion = bundledHelperVersion
        Task {
            let installedVersion = await Task.detached { installedFanHelperVersion() }.value
            let sudoAllowed = await Task.detached { isFanHelperSudoAllowed() }.value
            if fanHelperNeedsInstall(installedVersion: installedVersion, bundledVersion: expectedVersion, sudoAllowed: sudoAllowed) {
                let updating = installedVersion != nil
                guard confirmInstall(updating: updating) else {
                    isBusyAuthorizing = false
                    refreshMenu()
                    return
                }
                guard let script = fanHelperInstallScript(sourcePath: bundledHelperPath, username: NSUserName()) else {
                    isBusyAuthorizing = false
                    refreshMenu()
                    tell("Could not prepare fan helper setup.", "Invalid username for sudoers configuration.")
                    return
                }
                let result = await Task.detached { runAdminScript(script) }.value
                switch result {
                case .ok:
                    break
                case .cancelled:
                    isBusyAuthorizing = false
                    refreshMenu()
                    return
                case let .failed(message):
                    isBusyAuthorizing = false
                    refreshMenu()
                    tell("Could not install fan helper.", message)
                    return
                }
            }
            isBusyAuthorizing = false
            onReady()
        }
    }

    @objc private func chooseUninstall() {
        guard !isBusyAuthorizing else { return }
        let alert = NSAlert()
        alert.messageText = "Uninstall Fan Helper?"
        alert.informativeText = "This returns the fan to Automatic and removes \(fanHelperInstalledPath) and \(fanHelperSudoersPath)."
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        defaults.set(false, forKey: fanAutoBoostEnabledKey)
        mode = .automatic
        thermalBoost.reset()
        if state != .automatic || helperProcess != nil {
            stopSynchronously(keepAutoBoost: false)
        }
        isBusyAuthorizing = true
        refreshMenu()
        let script = fanHelperUninstallScript()
        Task {
            let result = await Task.detached { runAdminScript(script) }.value
            isBusyAuthorizing = false
            refreshMenu()
            if case let .failed(message) = result {
                tell("Could not uninstall fan helper.", message)
            }
        }
    }

    private func confirmInstall(updating: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = updating ? "Update Fan Helper?" : "Set up Fan Control?"
        alert.informativeText = "macOS requires root access to change fan speed. Owlbar will ask for your admin password once to install a small helper at \(fanHelperInstalledPath) allowed only to switch between Full Power and Automatic.\n\nYou can uninstall it anytime from the Fan menu."
        alert.addButton(withTitle: updating ? "Update" : "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func startFullPowerHelper() {
        guard helperProcess == nil else { return }
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", fanHelperInstalledPath, "full"]
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        stopRequested = false
        lastHelperError = nil
        stdoutRemainder = ""
        stderrText = ""
        state = .starting
        onStateChange?()
        refreshMenu()

        outputPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.handleHelperOutput(text)
            }
        }

        errorPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.stderrText.append(text)
            }
        }

        process.terminationHandler = { [weak self] finished in
            let status = finished.terminationStatus
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            let remainingOut = String(decoding: outputPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let remainingErr = String(decoding: errorPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.handleHelperExit(status: status, remainingOut: remainingOut, remainingErr: remainingErr)
            }
        }

        do {
            try process.run()
            helperProcess = process
            helperInput = inputPipe.fileHandleForWriting
        } catch {
            outputPipe.fileHandleForReading.readabilityHandler = nil
            errorPipe.fileHandleForReading.readabilityHandler = nil
            mode = .automatic
            thermalBoost.reset()
            state = .automatic
            onStateChange?()
            refreshMenu()
            tell("Could not start fan helper.", error.localizedDescription)
        }
    }

    private func handleHelperOutput(_ chunk: String) {
        stdoutRemainder.append(chunk)
        while let newline = stdoutRemainder.firstIndex(of: "\n") {
            let line = String(stdoutRemainder[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
            stdoutRemainder.removeSubrange(...newline)
            if line == "STATE starting" {
                if !stopRequested { state = .starting }
            } else if line == "STATE full" {
                if !stopRequested { state = .full }
            } else if line == "STATE auto" {
                state = .automatic
            } else if line.hasPrefix("ERROR ") {
                lastHelperError = String(line.dropFirst(6))
            }
        }
        onStateChange?()
        refreshMenu()
    }

    private func handleHelperExit(status: Int32, remainingOut: String, remainingErr: String) {
        if !remainingOut.isEmpty {
            handleHelperOutput(remainingOut)
        }
        if !remainingErr.isEmpty {
            stderrText.append(remainingErr)
        }
        let wasStopping = stopRequested
        let errorMessage = lastHelperError ?? stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        try? helperInput?.close()
        helperInput = nil
        helperProcess = nil
        stopRequested = false
        state = .automatic

        if !wasStopping && status != 0 {
            mode = .automatic
            thermalBoost.reset()
            onStateChange?()
            refreshMenu()
            let detail = errorMessage.isEmpty ? "Helper exited with status \(status)." : errorMessage
            tell("Could not turn fan to Full Power.", detail)
            return
        }

        if mode == .fullPower {
            mode = .automatic
        }
        onStateChange?()
        refreshMenu()
    }

    private func stopHelper() {
        guard let input = helperInput else {
            if helperProcess == nil {
                state = .automatic
                onStateChange?()
                refreshMenu()
            }
            return
        }
        stopRequested = true
        state = .stopping
        onStateChange?()
        refreshMenu()
        try? input.write(contentsOf: Data("auto\n".utf8))
        try? input.close()
        helperInput = nil
    }

    /// Used on app quit and system sleep so the helper restores Automatic before the process ends.
    func stopSynchronously(keepAutoBoost: Bool = false) {
        if !keepAutoBoost || mode != .autoBoost {
            mode = .automatic
        }
        thermalBoost.reset()
        let process = helperProcess
        stopHelper()
        guard let process else { return }
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if process.isRunning {
            _ = commandOutput("/usr/bin/sudo", ["-n", fanHelperInstalledPath, "auto"])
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

private func installedFanHelperVersion() -> String? {
    guard FileManager.default.isExecutableFile(atPath: fanHelperInstalledPath),
          let result = commandOutput(fanHelperInstalledPath, ["version"]),
          result.status == 0,
          !result.output.isEmpty
    else { return nil }
    return result.output
}

private func isFanHelperSudoAllowed() -> Bool {
    guard let full = commandOutput("/usr/bin/sudo", ["-n", "-l", fanHelperInstalledPath, "full"]),
          full.status == 0,
          let auto = commandOutput("/usr/bin/sudo", ["-n", "-l", fanHelperInstalledPath, "auto"]),
          auto.status == 0
    else { return false }
    return true
}
