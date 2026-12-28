import AppKit
import IOKit.pwr_mgt
import ServiceManagement

func columns(_ stats: Stats) -> [(name: String, value: String, load: Int?)] {
    [("CPU", stats.cpu), ("RAM", stats.ram), ("DISK", stats.disk), ("GPU", stats.gpu)]
        .map { name, load in (name, load.map { "\($0)%" } ?? "--%", load) }
}

/// The colour of a high value; nil keeps the menu bar's own colour.
func warningColor(for load: Int?) -> NSColor? {
    guard let load, load >= 70 else { return nil }
    return load >= 90 ? .systemRed : .systemOrange
}

/// Four two-line columns, after an owl while the Mac is kept awake.
/// A template image follows the menu bar's light or dark colour but drops all colours,
/// so the image is a template only while there is no owl and no high value.
func image(for stats: Stats, awake: Bool) -> NSImage {
    let fields = columns(stats)
    let width: CGFloat = 30
    let colored = awake || fields.contains { warningColor(for: $0.load) != nil }
    let ink = colored ? NSColor.labelColor : NSColor.black
    let start: CGFloat = awake ? 26 : 0
    let size = NSSize(width: start + width * CGFloat(fields.count), height: 22)
    let image = NSImage(size: size, flipped: false) { _ in
        if awake {
            let owl = "🦉"
            let font: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 19)]
            let owlSize = owl.size(withAttributes: font)
            owl.draw(at: NSPoint(x: 0, y: (22 - owlSize.height) / 2), withAttributes: font)
        }
        let label: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .medium),
            .foregroundColor: ink.withAlphaComponent(0.65),
        ]
        for (index, field) in fields.enumerated() {
            let value: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: warningColor(for: field.load) ?? ink,
            ]
            for (text, attributes, baseline) in [(field.name, label, 12.0), (field.value, value, 0.0)] {
                let inset = (width - text.size(withAttributes: attributes).width) / 2
                let origin = NSPoint(x: start + CGFloat(index) * width + inset, y: baseline)
                text.draw(at: origin, withAttributes: attributes)
            }
        }
        return true
    }
    image.isTemplate = !colored
    return image
}

/// Stops idle sleep of the display and the Mac while on. macOS releases it when the app quits.
struct KeepAwake {
    private var activity: NSObjectProtocol?
    var isOn: Bool { activity != nil }

    mutating func toggle() {
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        } else {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleDisplaySleepDisabled, .idleSystemSleepDisabled], reason: "Keep Mac Awake is on")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var keepAwake = KeepAwake()
    private let awakeItem = NSMenuItem(title: "Keep Mac Awake", action: #selector(toggleAwake), keyEquivalent: "")
    private let sampler = Sampler()
    private var item: NSStatusItem!
    private var shown: Stats?
    private let loginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.delegate = self
        awakeItem.target = self
        menu.addItem(awakeItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Stats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        update()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(update), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        // Common modes keep the values moving while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func update() {
        let stats = sampler.sample()
        if stats != shown { show(stats) }
    }

    private func show(_ stats: Stats) {
        guard let button = item.button else { return }
        shown = stats
        button.image = image(for: stats, awake: keepAwake.isOn)
        var summary = columns(stats).map { "\($0.name) \($0.value)" }.joined(separator: "  ")
        if keepAwake.isOn { summary = "Keep Mac Awake on  " + summary }
        button.toolTip = summary
        button.setAccessibilityLabel(summary)
    }

    func menuWillOpen(_ menu: NSMenu) {
        switch SMAppService.mainApp.status {
        case .enabled: loginItem.state = .on
        case .requiresApproval: loginItem.state = .mixed
        default: loginItem.state = .off
        }
    }

    @objc private func toggleAwake() {
        keepAwake.toggle()
        awakeItem.state = keepAwake.isOn ? .on : .off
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
    awake.toggle()
    Thread.sleep(forTimeInterval: 1)
    let held = sleepAssertions()
    precondition(held.isSuperset(of: ["PreventUserIdleDisplaySleep", "PreventUserIdleSystemSleep"]), "held: \(held)")
    awake.toggle()
    Thread.sleep(forTimeInterval: 1)
    precondition(sleepAssertions().isEmpty, "still held: \(sleepAssertions())")

    precondition(percent(1, of: 3) == 33 && percent(2, of: 3) == 67)
    precondition(percent(0, of: 0) == nil && percent(2, of: 1) == nil)
    precondition(columns(Stats(cpu: 5, gpu: 100)).map(\.value) == ["5%", "--%", "--%", "100%"])

    precondition(image(for: Stats(), awake: true).size.width == image(for: Stats(), awake: false).size.width + 26)

    precondition(warningColor(for: nil) == nil && warningColor(for: 69) == nil)
    precondition(warningColor(for: 70) == .systemOrange && warningColor(for: 90) == .systemRed)
    precondition(image(for: Stats(cpu: 69), awake: false).isTemplate)
    precondition(!image(for: Stats(cpu: 70), awake: false).isTemplate)
    precondition(!image(for: Stats(cpu: 5), awake: true).isTemplate)

    let sampler = Sampler()
    _ = sampler.sample()
    Thread.sleep(forTimeInterval: 1)
    let live = sampler.sample()
    for value in [live.cpu, live.ram, live.disk, live.gpu] {
        precondition(value.map { (0...100).contains($0) } == true, "bad live value: \(live)")
    }
    print("self-test ok: \(live)")
}

if CommandLine.arguments.contains("--self-test") {
    selfTest()
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
