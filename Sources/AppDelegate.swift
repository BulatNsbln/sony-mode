// Menu bar UI: an icon (with the battery level) in the menu bar; its menu has
// the listening modes, noise control and the ambient sound level.
//
// Every read or change opens the control channel for a moment, and while it
// is open the phone's Sony app loses its connection. So the app talks to the
// headphones only when you open its menu (one read, then the channel closes
// at once) or pick something in it. Opening the menu again within 10 seconds
// of the last exchange doesn't read again.

import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let headphones = Headphones()
    private var statusItem: NSStatusItem!

    private let infoLine = NSMenuItem(title: "WH-1000XM6", action: nil, keyEquivalent: "")
    private let timeLine = NSMenuItem(title: tr("Not read yet", "Ещё не прочитано"), action: nil, keyEquivalent: "")
    private var modeItems: [ListeningMode: NSMenuItem] = [:]
    private var noiseItems: [NoiseMode: NSMenuItem] = [:]
    private let levelItem = NSMenuItem(title: tr("Ambient Sound Level", "Уровень окружающего звука"), action: nil, keyEquivalent: "")
    private var levelItems: [Int: NSMenuItem] = [:]
    private let voiceItem = NSMenuItem(title: tr("Focus on Voice", "Акцент на голосе"), action: nil, keyEquivalent: "")

    private var status: HeadphoneStatus?
    private var lastError: String?
    private var working = false
    /// When the last exchange with the headphones ended (for the 10 s pause).
    private var lastExchange: Date?
    private let rereadPause: TimeInterval = 10

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: L10n.isRussian ? "ru_RU" : "en_US")
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        let menu = buildMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateUI()
        // No reads on launch: the first read happens when the menu opens.
    }

    func applicationWillTerminate(_ notification: Notification) {
        headphones.disconnect()
    }

    // MARK: Menu

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        infoLine.isEnabled = false
        timeLine.isEnabled = false
        menu.addItem(infoLine)
        menu.addItem(timeLine)

        menu.addItem(.separator())
        menu.addItem(header(tr("Listening Mode", "Режим прослушивания")))
        let modes: [(ListeningMode, String)] = [(.standard, "1"), (.backgroundMusic, "2"), (.cinema, "3")]
        for (mode, key) in modes {
            let item = NSMenuItem(title: mode.title, action: #selector(modeChosen(_:)), keyEquivalent: key)
            item.target = self
            item.representedObject = mode.rawValue
            item.image = symbolImage(Self.symbol(for: mode), mode.title)
            modeItems[mode] = item
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(header(tr("Noise Control", "Шумоподавление")))
        let noises: [(NoiseMode, String, String)] = [
            (.noiseCancelling, "4", "person.wave.2"),
            (.ambient, "5", "ear"),
            (.off, "6", "speaker.wave.2"),
        ]
        for (index, entry) in noises.enumerated() {
            let item = NSMenuItem(title: entry.0.title, action: #selector(noiseChosen(_:)), keyEquivalent: entry.1)
            item.target = self
            item.tag = index
            item.image = symbolImage(entry.2, entry.0.title)
            noiseItems[entry.0] = item
            menu.addItem(item)
        }

        let levelMenu = NSMenu()
        levelMenu.autoenablesItems = false
        for level in 1...20 {
            let item = NSMenuItem(title: "\(level)", action: #selector(levelChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = level
            levelItems[level] = item
            levelMenu.addItem(item)
        }
        levelItem.submenu = levelMenu
        menu.addItem(levelItem)

        voiceItem.action = #selector(voiceChosen)
        voiceItem.target = self
        menu.addItem(voiceItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: tr("Quit", "Выход"), action: #selector(quitChosen), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        return menu
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                         .foregroundColor: NSColor.secondaryLabelColor])
        return item
    }

    private func symbolImage(_ name: String, _ description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = true
        return image
    }

    private static func symbol(for mode: ListeningMode?) -> String {
        switch mode {
        case .standard: return "music.note"
        case .backgroundMusic: return "cup.and.saucer"
        case .cinema: return "film"
        case nil: return "headphones"
        }
    }

    private func updateUI() {
        let mode = status?.listening
        statusItem.button?.image = working
            ? symbolImage("ellipsis", tr("Please wait", "Подождите"))
            : symbolImage(Self.symbol(for: mode), mode?.title ?? tr("Headphones", "Наушники"))
        statusItem.button?.title = status?.battery.map { " \($0)%" } ?? ""

        var tip = ["WH-1000XM6"]
        if let mode { tip.append(tr("Mode: \(mode.title)", "Режим: \(mode.title)")) }
        if let noise = status?.noise { tip.append(noiseText(noise)) }
        statusItem.button?.toolTip = tip.joined(separator: "\n")

        // Info and time lines.
        if let lastError {
            infoLine.title = lastError
        } else if let status {
            var parts = [headphones.deviceName ?? "WH-1000XM6"]
            if let battery = status.battery {
                parts.append(tr("battery \(battery)%", "заряд \(battery)%") + (status.charging ? tr(", charging", ", заряжается") : ""))
            }
            infoLine.title = parts.joined(separator: " · ")
        } else {
            infoLine.title = headphones.deviceName ?? "WH-1000XM6"
        }
        if working {
            timeLine.title = tr("Updating…", "Обновляю…")
        } else if let status {
            timeLine.title = tr("Read at \(timeFormatter.string(from: status.readAt))", "Прочитано в \(timeFormatter.string(from: status.readAt))")
        } else {
            timeLine.title = tr("Not read yet", "Ещё не прочитано")
        }

        // Listening mode.
        for (m, item) in modeItems {
            item.state = (m == mode) ? .on : .off
            item.isEnabled = !working
        }

        // Noise control.
        let noise = status?.noise
        let ncSupported = status?.noiseCancellingSupported ?? true
        for (m, item) in noiseItems {
            item.state = (noise?.mode == m) ? .on : .off
            item.isEnabled = !working && (m != .noiseCancelling || ncSupported)
        }
        let currentLevel = noise.map { Int($0.level) }
        levelItem.title = currentLevel.map { tr("Ambient Sound Level: \($0)", "Уровень окружающего звука: \($0)") } ?? tr("Ambient Sound Level", "Уровень окружающего звука")
        levelItem.isEnabled = !working
        for (level, item) in levelItems {
            item.state = (level == currentLevel) ? .on : .off
            item.isEnabled = !working
        }
        voiceItem.state = (noise?.focusOnVoice == true) ? .on : .off
        voiceItem.isEnabled = !working
    }

    private func noiseText(_ n: NoiseState) -> String {
        switch n.mode {
        case .ambient: return tr("Ambient Sound, level \(n.level)", "Окружающий звук, уровень \(n.level)") + (n.focusOnVoice ? tr(", focus on voice", ", акцент на голосе") : "")
        case .noiseCancelling, .off: return n.mode.title
        }
    }

    // MARK: Actions

    @objc private func modeChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ListeningMode(rawValue: raw) else { return }
        run { try await self.headphones.setMode(mode) }
    }

    @objc private func noiseChosen(_ sender: NSMenuItem) {
        let mode: NoiseMode = [NoiseMode.noiseCancelling, .ambient, .off][sender.tag]
        run {
            try await self.headphones.setNoise { n in
                switch mode {
                case .noiseCancelling: n.enabled = true; n.ambient = false
                case .ambient: n.enabled = true; n.ambient = true
                case .off: n.enabled = false
                }
            }
        }
    }

    @objc private func levelChosen(_ sender: NSMenuItem) {
        let level = UInt8(sender.tag)
        run {
            try await self.headphones.setNoise { n in
                n.enabled = true
                n.ambient = true
                n.level = level
            }
        }
    }

    @objc private func voiceChosen() {
        run {
            try await self.headphones.setNoise { n in
                n.focusOnVoice.toggle()
            }
        }
    }

    // MARK: NSMenuDelegate

    /// Reads everything once when the menu opens. The items update while the
    /// menu stays open, and the channel closes as soon as the read is done.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu, !working else { return }
        if let lastExchange, Date().timeIntervalSince(lastExchange) < rereadPause { return }
        run { try await self.headphones.readStatus() }
    }

    @objc private func quitChosen() {
        NSApp.terminate(nil)
    }

    /// Runs one exchange with the headphones and shows the result.
    private func run(_ action: @escaping () async throws -> HeadphoneStatus) {
        guard !working else { return }
        working = true
        lastError = nil
        updateUI()
        Task {
            do {
                status = try await action()
            } catch {
                lastError = error.localizedDescription
            }
            working = false
            lastExchange = Date()
            updateUI()
        }
    }
}
