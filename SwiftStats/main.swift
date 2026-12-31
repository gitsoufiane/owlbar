import AppKit
import IOKit.pwr_mgt
import ServiceManagement

// Wide enough for "100%".
let columnWidth: CGFloat = 34
let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

func columns(_ stats: Stats) -> [(name: String, value: String, color: NSColor?)] {
    // A full disk changes slowly and is normal far longer, so its limits are higher.
    [("CPU", stats.cpu, 70, 90), ("RAM", stats.ram, 70, 90), ("DISK", stats.disk, 85, 95), ("GPU", stats.gpu, 70, 90)]
        .map { name, load, orange, red in
            (name, load.map { "\($0)%" } ?? "--%", warningColor(for: load, orange: orange, red: red))
        }
}

/// The colour of a high value; nil keeps the menu bar's own colour.
func warningColor(for load: Int?, orange: Int, red: Int) -> NSColor? {
    guard let load, load >= orange else { return nil }
    return load >= red ? .systemRed : .systemOrange
}

/// Four two-line columns, after an owl while the Mac is kept awake and a fan icon at full power.
/// A template image follows the menu bar's light or dark colour but drops all colours,
/// so the image is a template only while there are no status icons and no high values.
func image(for stats: Stats, awake: Bool, fanFull: Bool = false) -> NSImage {
    let fields = columns(stats)
    let colored = awake || fanFull || fields.contains { $0.color != nil }
    let ink = colored ? NSColor.labelColor : NSColor.black
    let owlWidth: CGFloat = awake ? 26 : 0
    let fanWidth: CGFloat = fanFull ? 22 : 0
    let start = owlWidth + fanWidth
    let size = NSSize(width: start + columnWidth * CGFloat(fields.count), height: 22)
    let image = NSImage(size: size, flipped: false) { _ in
        if awake {
            let owl = "🦉"
            let font: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 19)]
            let owlSize = owl.size(withAttributes: font)
            owl.draw(at: NSPoint(x: 0, y: (22 - owlSize.height) / 2), withAttributes: font)
        }
        if fanFull,
           let base = NSImage(systemSymbolName: "fan.fill", accessibilityDescription: "Fan Full Power") {
            let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
                .applying(.init(paletteColors: [.systemCyan]))
            let symbol = base.withSymbolConfiguration(config) ?? base
            let rect = NSRect(
                x: owlWidth + (fanWidth - symbol.size.width) / 2,
                y: (22 - symbol.size.height) / 2,
                width: symbol.size.width,
                height: symbol.size.height
            )
            symbol.draw(in: rect)
        }
        let label: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .medium),
            .foregroundColor: ink.withAlphaComponent(0.65),
        ]
        for (index, field) in fields.enumerated() {
            let value: [NSAttributedString.Key: Any] = [
                .font: valueFont,
                .foregroundColor: field.color ?? ink,
            ]
            for (text, attributes, baseline) in [(field.name, label, 12.0), (field.value, value, 0.0)] {
                let inset = (columnWidth - text.size(withAttributes: attributes).width) / 2
                let origin = NSPoint(x: start + CGFloat(index) * columnWidth + inset, y: baseline)
                text.draw(at: origin, withAttributes: attributes)
            }
        }
        return true
    }
    image.isTemplate = !colored
    return image
}

/// Stops idle sleep of the display and the Mac while on, optionally until a deadline.
/// macOS releases it automatically when the app quits.
struct KeepAwake {
    private var activity: NSObjectProtocol?
    private(set) var expiresAt: Date?
    var isOn: Bool { activity != nil }

    mutating func turnOn(for durationSeconds: TimeInterval? = nil, now: Date = Date()) {
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Keep Mac Awake is on")
        }
        expiresAt = durationSeconds.map { now.addingTimeInterval($0) }
    }

    mutating func turnOff() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        expiresAt = nil
    }

    mutating func toggle() {
        if isOn { turnOff() } else { turnOn(for: nil) }
    }

    @discardableResult
    mutating func expireIfNeeded(now: Date = Date()) -> Bool {
        guard let expiresAt, now >= expiresAt else { return false }
        turnOff()
        return true
    }

    func remainingText(now: Date = Date()) -> String? {
        guard isOn, let expiresAt else { return nil }
        let seconds = expiresAt.timeIntervalSince(now)
        if seconds <= 0 { return "<1m left" }
        if seconds < 60 { return "<1m left" }
        return "\(formatDuration(minutes: Int(ceil(seconds / 60)))) left"
    }
}

func awakeMenuTitle(awake: KeepAwake, now: Date = Date()) -> String {
    guard awake.isOn else { return "Keep Mac Awake" }
    if let remaining = awake.remainingText(now: now) {
        return "Keep Mac Awake (\(remaining))"
    }
    return "Keep Mac Awake (On)"
}

private let awakeChoices: [(title: String, tag: Int, seconds: TimeInterval?)] = [
    ("Off", 0, nil),
    ("30 Minutes", 1800, 1800),
    ("1 Hour", 3600, 3600),
    ("2 Hours", 7200, 7200),
    ("Indefinitely", -1, nil),
]

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var keepAwake = KeepAwake()
    private var activeAwakeTag = 0
    private let awakeItem = NSMenuItem(title: "Keep Mac Awake", action: nil, keyEquivalent: "")
    private let awakeMenu = NSMenu(title: "Keep Mac Awake")
    private let sharedSMC = SMCClient()
    private let sampler = Sampler()
    private let updater = Updater()
    private lazy var fanController = FanController(smc: sharedSMC)
    private lazy var powerMenu = PowerMenu(smc: sharedSMC)
    private let storageMenu = StorageMenu()
    private let networkMenu = NetworkMenu()
    private let processSampler = ProcessSampler()
    private lazy var topCPU = TopMenu(title: "Top CPU", sampler: processSampler, order: { $0.cpu > $1.cpu }) {
        "\($0.cpu.formatted(.number.precision(.fractionLength(1))))%"
    }
    private lazy var topMemory = TopMenu(title: "Top Memory", sampler: processSampler, order: { $0.memory > $1.memory }) {
        ByteCountFormatter.string(fromByteCount: Int64($0.memory), countStyle: .memory)
    }
    private lazy var topGPU = TopMenu(
        title: "Top GPU",
        sampler: processSampler,
        filter: { $0.gpu >= 0.05 },
        order: { $0.gpu > $1.gpu },
        emptyTitle: "No active GPU processes"
    ) {
        "\($0.gpu.formatted(.number.precision(.fractionLength(1))))%"
    }
    private var item: NSStatusItem!
    private var shown: Stats?
    private var isMainMenuOpen = false
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        setupAwakeMenu()

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(topCPU.item)
        menu.addItem(topMemory.item)
        menu.addItem(topGPU.item)
        menu.addItem(.separator())
        fanController.onStateChange = { [weak self] in
            guard let self, let shown = self.shown else { return }
            self.show(shown)
        }
        menu.addItem(fanController.item)
        menu.addItem(powerMenu.item)
        menu.addItem(storageMenu.item)
        menu.addItem(networkMenu.item)
        menu.addItem(.separator())
        menu.addItem(awakeItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(updater.item)
        updater.start()
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Owlbar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil
        )

        update()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(update), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        // Common modes keep the values moving while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
    }

    private func setupAwakeMenu() {
        awakeMenu.autoenablesItems = false
        for choice in awakeChoices {
            let entry = NSMenuItem(title: choice.title, action: #selector(chooseAwake(_:)), keyEquivalent: "")
            entry.target = self
            entry.tag = choice.tag
            awakeMenu.addItem(entry)
        }
        awakeItem.submenu = awakeMenu
        refreshAwakeUI()
    }

    private func refreshAwakeUI() {
        awakeItem.title = awakeMenuTitle(awake: keepAwake)
        for entry in awakeMenu.items {
            entry.state = entry.tag == activeAwakeTag ? .on : .off
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        fanController.stopSynchronously(keepAutoBoost: false)
    }

    @objc private func willSleep() {
        fanController.stopSynchronously(keepAutoBoost: true)
    }

    @objc private func update() {
        if keepAwake.expireIfNeeded() {
            activeAwakeTag = 0
            refreshAwakeUI()
            if let shown { show(shown) }
        } else if isMainMenuOpen && keepAwake.isOn {
            refreshAwakeUI()
        }

        processSampler.refresh()
        fanController.tick(menuOpen: isMainMenuOpen)
        networkMenu.tick(updateMenu: isMainMenuOpen)
        if isMainMenuOpen {
            powerMenu.refresh()
            storageMenu.refresh()
        }
        let stats = sampler.sample()
        if stats != shown { show(stats) }
    }

    private func show(_ stats: Stats) {
        guard let button = item.button else { return }
        shown = stats
        let fanFull = fanController.isFullPowerActive
        button.image = image(for: stats, awake: keepAwake.isOn, fanFull: fanFull)
        var summary = columns(stats).map { "\($0.name) \($0.value)" }.joined(separator: "  ")
        if fanFull { summary = "Fan Full Power  " + summary }
        if keepAwake.isOn {
            let awakeSummary = keepAwake.remainingText().map { "Keep Mac Awake (\($0))  " } ?? "Keep Mac Awake on  "
            summary = awakeSummary + summary
        }
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMainMenuOpen = true
        fanController.refreshMenu()
        powerMenu.refresh()
        storageMenu.refresh()
        networkMenu.updateUI()
        refreshAwakeUI()
        switch SMAppService.mainApp.status {
        case .enabled: loginItem.state = .on
        case .requiresApproval: loginItem.state = .mixed
        default: loginItem.state = .off
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        isMainMenuOpen = false
    }

    @objc private func chooseAwake(_ sender: NSMenuItem) {
        activeAwakeTag = sender.tag
        if sender.tag == 0 {
            keepAwake.turnOff()
        } else if sender.tag < 0 {
            keepAwake.turnOn(for: nil)
        } else {
            keepAwake.turnOn(for: TimeInterval(sender.tag))
        }
        refreshAwakeUI()
        if let shown { show(shown) }
    }

    @objc private func toggleLogin() {
        do {
            switch SMAppService.mainApp.status {
            case .enabled: try SMAppService.mainApp.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try SMAppService.mainApp.register()
            }
        } catch {
            NSApp.activate()
            NSAlert(error: error).runModal()
        }
    }
}

/// The sleep assertions macOS holds for this process.
func sleepAssertions() -> Set<String> {
    var all: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&all) == kIOReturnSuccess,
          let byProcess = all?.takeRetainedValue() as? [Int: [[String: Any]]]
    else { return [] }
    let mine = byProcess[Int(getpid())] ?? []
    return Set(mine.compactMap { $0["AssertType"] as? String })
}

func selfTest() {
    var awake = KeepAwake()
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    awake.turnOn(for: 1800, now: t0)
    precondition(awake.isOn && awakeMenuTitle(awake: awake, now: t0) == "Keep Mac Awake (30m left)")
    precondition(!awake.expireIfNeeded(now: t0.addingTimeInterval(1799)))
    Thread.sleep(forTimeInterval: 1)
    let held = sleepAssertions()
    precondition(held.isSuperset(of: ["PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"]), "held: \(held)")
    precondition(awake.expireIfNeeded(now: t0.addingTimeInterval(1800)))
    precondition(!awake.isOn && awakeMenuTitle(awake: awake, now: t0) == "Keep Mac Awake")
    Thread.sleep(forTimeInterval: 1)
    precondition(sleepAssertions().isEmpty, "still held: \(sleepAssertions())")

    precondition(percent(1, of: 3) == 33 && percent(2, of: 3) == 67)
    precondition(percent(0, of: 0) == nil && percent(2, of: 1) == nil)
    precondition(columns(Stats(cpu: 5, gpu: 100)).map(\.value) == ["5%", "--%", "--%", "100%"])

    precondition(image(for: Stats(), awake: true).size.width == image(for: Stats(), awake: false).size.width + 26)
    precondition(image(for: Stats(), awake: false, fanFull: true).size.width == image(for: Stats(), awake: false).size.width + 22)
    precondition(image(for: Stats(), awake: true, fanFull: true).size.width == image(for: Stats(), awake: false).size.width + 48)

    func colors(_ load: Int?) -> [NSColor?] {
        columns(Stats(cpu: load, ram: load, disk: load, gpu: load)).map(\.color)
    }
    precondition(colors(nil) == [nil, nil, nil, nil] && colors(69) == [nil, nil, nil, nil])
    precondition(colors(70) == [.systemOrange, .systemOrange, nil, .systemOrange])
    precondition(colors(85) == [.systemOrange, .systemOrange, .systemOrange, .systemOrange])
    precondition(colors(90) == [.systemRed, .systemRed, .systemOrange, .systemRed])
    precondition(colors(95) == [.systemRed, .systemRed, .systemRed, .systemRed])
    precondition("100%".size(withAttributes: [.font: valueFont]).width < columnWidth)
    precondition(image(for: Stats(cpu: 69), awake: false).isTemplate)
    precondition(!image(for: Stats(cpu: 70), awake: false).isTemplate)
    precondition(!image(for: Stats(cpu: 5), awake: true).isTemplate)
    precondition(!image(for: Stats(cpu: 5), awake: false, fanFull: true).isTemplate)

    precondition(owlbarHelperVersion.range(of: #"^helper-[0-9a-f]{12}$"#, options: .regularExpression) != nil)
    precondition(MemoryLayout<SMCKeyData>.size == 80)
    precondition(decodeFourCC(fourCC("F0Ac")) == "F0Ac")
    precondition(decodeFloatLE(encodeFloatLE(5777.0)) == 5777.0)
    precondition(decodeFloatLE([0, 0]) == nil)
    precondition(isValidUsername("soufiane") && isValidUsername("a.b_c-1"))
    precondition(!isValidUsername("") && !isValidUsername("a b") && !isValidUsername("a;rm"))
    precondition(shellQuote("a'b") == "'a'\\''b'")
    precondition(appleScriptQuote("a\\\"b") == "\"a\\\\\\\"b\"")
    precondition(
        sudoersRule(username: "alice")
            == "alice ALL=(root) NOPASSWD: /Library/PrivilegedHelperTools/local.soufiane.owlbar.fan full, /Library/PrivilegedHelperTools/local.soufiane.owlbar.fan auto"
    )
    precondition(sudoersRule(username: "bad user") == nil)
    precondition(fanHelperInstallScript(sourcePath: "/tmp/Owlbar Fan", username: "alice")?.contains("'/tmp/Owlbar Fan'") == true)
    precondition(fanHelperInstallScript(sourcePath: "/tmp/OwlbarFan", username: "bad user") == nil)
    precondition(!fanHelperNeedsInstall(installedVersion: "helper-0123456789ab", bundledVersion: "helper-0123456789ab", sudoAllowed: true))
    precondition(fanHelperNeedsInstall(installedVersion: "helper-000000000000", bundledVersion: "helper-0123456789ab", sudoAllowed: true))
    precondition(fanHelperNeedsInstall(installedVersion: "helper-0123456789ab", bundledVersion: "helper-0123456789ab", sudoAllowed: false))
    precondition(fanHelperNeedsInstall(installedVersion: nil, bundledVersion: "helper-0123456789ab", sudoAllowed: false))
    precondition(normalizedAutoBoostTrigger(80) == 80 && normalizedAutoBoostTrigger(85) == 85 && normalizedAutoBoostTrigger(90) == 90)
    precondition(normalizedAutoBoostTrigger(0) == 85 && normalizedAutoBoostTrigger(99) == 85)
    precondition(autoBoostReleaseTemp(for: 80) == 65 && autoBoostReleaseTemp(for: 85) == 70 && autoBoostReleaseTemp(for: 90) == 75)
    precondition(thermalStateLabel(.nominal) == "Nominal" && thermalStateLabel(.serious).contains("throttling"))

    let sampleFans = FanSnapshot(
        fans: [FanReading(index: 0, actual: 3316, min: 1350, max: 5777, target: 3306, mode: 0)],
        testMode: 0
    )
    let sampleTemp = TemperatureSnapshot(cpu: 86.2, gpu: 52.0)
    precondition(sampleTemp.peak == 86.2)
    precondition(fanTemperatureLine(sampleTemp) == "CPU 86 °C  ·  GPU 52 °C")
    precondition(fanMenuTitle(snapshot: nil, state: .automatic) == "Fan: Unavailable")
    precondition(fanMenuTitle(snapshot: sampleFans, temperature: sampleTemp, mode: .automatic, state: .automatic).contains("86 °C"))
    precondition(fanMenuTitle(snapshot: sampleFans, temperature: sampleTemp, mode: .autoBoost, state: .automatic).contains("Auto-Boost"))
    precondition(fanMenuTitle(snapshot: sampleFans, temperature: sampleTemp, mode: .autoBoost, state: .full).contains("Auto-Boost • Full"))
    precondition(fanMenuTitle(snapshot: sampleFans, temperature: sampleTemp, mode: .fullPower, state: .full).contains("Full Power"))
    precondition(fanMenuTitle(snapshot: sampleFans, temperature: sampleTemp, mode: .automatic, state: .automatic, thermalState: .serious).contains("Throttling"))
    precondition(fanMenuTitle(snapshot: sampleFans, state: .starting) == "Fan: Turning on…")
    precondition(fanMenuTitle(snapshot: sampleFans, state: .stopping) == "Fan: Switching to Auto…")

    // Thermal Auto-Boost hysteresis, smoothing, sustain, and minimum hold time.
    var boost = ThermalBoostController(
        triggerTempC: 85,
        releaseTempC: 70,
        triggerSustainSeconds: 6,
        releaseSustainSeconds: 3,
        minimumHoldSeconds: 30,
        smoothingWindow: 4
    )
    precondition(!boost.update(tempC: 60, now: 0))
    precondition(!boost.update(tempC: 92, now: 1))
    precondition(!boost.update(tempC: 62, now: 2))
    precondition(!boost.update(tempC: 88, now: 10))
    precondition(!boost.update(tempC: 88, now: 11))
    precondition(!boost.update(tempC: 88, now: 12))
    precondition(!boost.update(tempC: 88, now: 13))
    precondition(!boost.update(tempC: 88, now: 18))
    precondition(boost.update(tempC: 88, now: 19))
    for second in 20...30 {
        precondition(boost.update(tempC: 60, now: Double(second)))
    }
    for second in 48...55 {
        precondition(boost.update(tempC: 75, now: Double(second)))
    }
    precondition(boost.update(tempC: 65, now: 60))
    precondition(boost.update(tempC: 65, now: 61))
    precondition(boost.update(tempC: 65, now: 63))
    precondition(!boost.update(tempC: 65, now: 64))

    // Power, Storage/Swap, and Network pure helpers.
    precondition(batteryHealthPercent(nominalCapacity: 7869, rawMaxCapacity: 7625, designCapacity: 8579) == 91)
    precondition(batteryHealthPercent(nominalCapacity: nil, rawMaxCapacity: 8579, designCapacity: 8579) == 100)
    precondition(batteryHealthPercent(nominalCapacity: 9000, rawMaxCapacity: nil, designCapacity: 8579) == 100)
    precondition(batteryHealthPercent(nominalCapacity: 7869, rawMaxCapacity: nil, designCapacity: 0) == nil)
    precondition(formatDuration(minutes: 95) == "1h 35m" && formatDuration(minutes: 60) == "1h" && formatDuration(minutes: 30) == "30m")
    precondition(formatNetworkRate(0) == "0 KB/s" && formatNetworkRate(1_500_000) == "1.5 MB/s")
    let pickedIP = selectPrimaryIP(from: [("en13", "169.254.114.59"), ("en5", "10.0.0.5"), ("en0", "192.168.1.102")])
    precondition(pickedIP?.interface == "en0" && pickedIP?.ip == "192.168.1.102")
    let fallbackIP = selectPrimaryIP(from: [("en13", "169.254.114.59"), ("en4", "10.0.0.4")])
    precondition(fallbackIP?.interface == "en4" && fallbackIP?.ip == "10.0.0.4")

    precondition(isNewer("1.10.0", than: "1.9.0") && !isNewer("1.0.0", than: "1.0.0"))
    precondition(releaseVersion(fromTag: "v1.2.0") == "1.2.0" && releaseVersion(fromTag: "1.2.0") == nil && releaseVersion(fromTag: "v1.2; rm") == nil)

    precondition(parseClientPID("pid 1327, Herdr") == 1327)
    precondition(parseClientPID("pid 42") == 42)
    precondition(parseClientPID("nope") == nil && parseClientPID("pid -1, x") == nil)
    precondition(accumulatedGPUTime(from: [["accumulatedGPUTime": UInt64(100)], ["accumulatedGPUTime": Int64(250)]]) == 350)
    precondition(gpuPercent(deltaNs: 500_000_000, elapsedNs: 1_000_000_000) == 50)
    precondition(gpuPercent(deltaNs: 100, elapsedNs: 0) == 0)
    let gpuClients = sampleGPUTimeByPID()
    precondition(gpuClients.keys.allSatisfy { $0 > 0 })

    let processSampler = ProcessSampler()
    processSampler.refresh()
    precondition(!processSampler.processes.contains { $0.pid == getpid() })
    precondition(processSampler.processes.allSatisfy { $0.pid > 0 && $0.started > 0 && $0.gpu >= 0 })
    func spawn(_ path: String, _ arguments: [String]) -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: path)
        child.arguments = arguments
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { preconditionFailure("cannot start \(path): \(error)") }
        return child
    }
    // Stop test children before any assertion, so a failure does not leave them running.
    let sleeper = spawn("/bin/sleep", ["30"])
    processSampler.refresh(force: true)
    let sleeping = processSampler.processes.first(where: { $0.pid == sleeper.processIdentifier })
    let sleepStopped = sleeping.map { stop($0, force: false) } ?? false
    if sleeping == nil { kill(sleeper.processIdentifier, SIGKILL) }
    sleeper.waitUntilExit()
    guard let sleeping else { preconditionFailure("sleep is not in the process list") }
    let sleepGone = !stillRunning(sleeping)
    let sleepInfo = sleeping.command == "sleep" && sleeping.memory > 0 && displayName(for: sleeping) == "sleep"
    let fake = ProcessUse(pid: sleeping.pid, command: "sleep", cpu: 0, gpu: 0, memory: 0, started: sleeping.started &+ 1)
    let fakeGone = !stillRunning(fake)
    precondition(sleepInfo)
    precondition(sleepStopped && sleepGone && fakeGone)

    let busy = spawn("/usr/bin/yes", [])
    processSampler.refresh(force: true)
    Thread.sleep(forTimeInterval: 0.5)
    processSampler.refresh(force: true)
    let worker = processSampler.processes.first(where: { $0.pid == busy.processIdentifier })
    let workerStopped = worker.map { stop($0, force: true) } ?? false
    if worker == nil { kill(busy.processIdentifier, SIGKILL) }
    busy.waitUntilExit()
    guard let worker else { preconditionFailure("yes is not in the process list") }
    let workerGone = !stillRunning(worker)
    precondition(worker.cpu > 50, "cpu: \(worker.cpu)")
    precondition(workerStopped && workerGone)

    let helperURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/OwlbarFan")
    func runHelper(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        let out = Pipe()
        process.executableURL = helperURL
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { preconditionFailure("cannot start OwlbarFan: \(error)") }
        process.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, text)
    }
    let versionCheck = runHelper(["version"])
    precondition(versionCheck.status == 0 && versionCheck.output == owlbarHelperVersion, "helper version: \(versionCheck)")
    precondition(runHelper(["bogus"]).status == 2)
    if geteuid() != 0 {
        let unprivileged = runHelper(["auto"])
        precondition(unprivileged.status == 1 && unprivileged.output.contains("root privileges required"), "auto: \(unprivileged)")
    }

    let smc = SMCClient()
    let fanSnapshot = smc?.fanSnapshot()
    if let fanSnapshot {
        precondition(!fanSnapshot.fans.isEmpty)
        for fan in fanSnapshot.fans {
            precondition(fan.max > 0 && fan.actual >= 0 && fan.actual <= fan.max * 1.5, "bad fan: \(fan)")
        }
    }
    let tempSnapshot = smc?.temperatureSnapshot()
    if let tempSnapshot {
        if let cpu = tempSnapshot.cpu { precondition((10...130).contains(cpu), "bad cpu temp: \(cpu)") }
        if let gpu = tempSnapshot.gpu { precondition((10...130).contains(gpu), "bad gpu temp: \(gpu)") }
    }
    let powerSnapshot = readPowerSnapshot(smc: smc)
    if let powerSnapshot, let pct = powerSnapshot.batteryPercent {
        precondition((0...100).contains(pct), "bad battery: \(powerSnapshot)")
    }
    let storageSnapshot = readStorageSwapSnapshot()
    precondition(storageSnapshot.map { $0.totalBytes > 0 && $0.freeBytes >= 0 } == true, "bad storage: \(String(describing: storageSnapshot))")
    let netSampler = NetworkSampler()
    netSampler.refresh()

    let sampler = Sampler()
    _ = sampler.sample()
    Thread.sleep(forTimeInterval: 1)
    let live = sampler.sample()
    for value in [live.cpu, live.ram, live.disk, live.gpu] {
        precondition(value.map { (0...100).contains($0) } == true, "bad live value: \(live)")
    }
    let fanLog = fanSnapshot.map { $0.fans.map { "F\($0.index)=\(Int($0.actual.rounded()))/\(Int($0.max.rounded()))" }.joined(separator: ",") } ?? "none"
    let tempLog = fanTemperatureLine(tempSnapshot) ?? "none"
    let powerLog = powerMenuTitle(powerSnapshot)
    let storageLog = storageMenuTitle(storageSnapshot)
    let ipLog = netSampler.snapshot.primaryIP ?? "none"
    print("self-test ok: \(live) fans: \(fanLog) temps: \(tempLog) | \(powerLog) | \(storageLog) | ip: \(ipLog) | helper: \(owlbarHelperVersion)")
}

if CommandLine.arguments.contains("--self-test") {
    selfTest()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
