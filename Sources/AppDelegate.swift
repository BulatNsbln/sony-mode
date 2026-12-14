// Menu bar UI: an icon (with the battery level) in the menu bar; its menu has
// the listening modes, noise control and the ambient sound level.
//
// While the control channel is open, the phone's Sony app loses its
// connection. So the app holds the channel only while its menu is open: it
// reads everything when the menu opens, shows changes made on the headphones
// or the phone as they happen, and lets go of the channel when the menu
// closes. Picking an item opens the channel for that change only.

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
    /// True while the menu is open and the channel is held.
    private var menuOpen = false
    /// A pending re-read after the headphones reported a change.
    private var liveRefresh: Task<Void, Never>?
    /// The menu opened while a change was still running: start watching after it.
    private var watchPending = false
    /// A choice made while another exchange was running: done right after it.
    private var pendingAction: (() async throws -> HeadphoneStatus)?
    /// The menu closed: let go of the channel a little later, so a choice
    /// made in the menu reuses the open channel instead of reopening it.
    private var releasePending = false
    private var releaseTask: Task<Void, Never>?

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
        headphones.onChange = { [weak self] in self?.scheduleLiveRefresh() }
        updateUI()
        // No reads on launch: the first read happens when the menu opens.
    }

    func applicationWillTerminate(_ notification: Notification) {
        headphones.disconnect()
    }

    // MARK: Menu

    /// Noise control items, top to bottom (shortcuts ⌘4, ⌘5, ⌘6).
    private static let noiseOrder: [NoiseMode] = [.noiseCancelling, .off, .ambient]

    private static func noiseSymbol(_ mode: NoiseMode) -> String {
        switch mode {
        case .noiseCancelling: return "person.wave.2"
        case .off: return "speaker.wave.2"
        case .ambient: return "ear"
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        infoLine.isEnabled = false
        timeLine.isEnabled = false
        menu.addItem(infoLine)
        menu.addItem(timeLine)

        menu.addItem(.separator())
        menu.addItem(header(tr("Listening Mode", "Режим прослушивания")))
        let modes: [(ListeningMode, String)] = [(.standard, "1"), (.cinema, "2"), (.backgroundMusic, "3")]
        for (mode, key) in modes {
            let item = NSMenuItem(title: mode.title, action: #selector(modeChosen(_:)), keyEquivalent: key)
            item.target = self
            item.representedObject = mode.rawValue
            item.image = symbolImage(Self.symbol(for: mode), mode.title)
            MenuRowView.attach(to: item, reserveImage: true)
            modeItems[mode] = item
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(header(tr("Noise Control", "Шумоподавление")))
        for (index, mode) in Self.noiseOrder.enumerated() {
            let entry = (mode, "\(index + 4)", Self.noiseSymbol(mode))
            let item = NSMenuItem(title: entry.0.title, action: #selector(noiseChosen(_:)), keyEquivalent: entry.1)
            item.target = self
            item.tag = index
            item.image = symbolImage(entry.2, entry.0.title)
            MenuRowView.attach(to: item, reserveImage: true)
            noiseItems[entry.0] = item
            menu.addItem(item)
        }

        let levelMenu = NSMenu()
        levelMenu.autoenablesItems = false
        for level in 1...20 {
            let item = NSMenuItem(title: "\(level)", action: #selector(levelChosen(_:)), keyEquivalent: "")
            item.target = self
            item.tag = level
            MenuRowView.attach(to: item, reserveImage: false)
            levelItems[level] = item
            levelMenu.addItem(item)
        }
        levelItem.submenu = levelMenu
        levelItem.image = symbolImage("slider.horizontal.3", levelItem.title)
        // Drawn as a row too, so its title lines up with the rows above.
        MenuRowView.attach(to: levelItem, reserveImage: true)

        voiceItem.image = symbolImage("waveform.and.person.filled", voiceItem.title)
            ?? symbolImage("person.bubble", voiceItem.title)
        voiceItem.action = #selector(voiceChosen)
        voiceItem.target = self
        MenuRowView.attach(to: voiceItem, reserveImage: true)
        // Settings of Ambient Sound get their own group under a header, so they
        // don't read as more noise control modes. Indenting them instead goes
        // against Apple's menu guidelines.
        menu.addItem(.separator())
        menu.addItem(header(tr("Ambient Sound Settings", "Настройки окружающего звука")))
        menu.addItem(voiceItem)
        menu.addItem(levelItem)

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
        } else if menuOpen, status != nil, lastError == nil {
            timeLine.title = tr("Connected: changes show up live", "На связи: изменения видны сразу")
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
        // Focus on Voice and the level are settings of Ambient Sound:
        // greyed out in the other modes, as in Sony's app.
        let ambientOn = noise?.mode == .ambient
        levelItem.isEnabled = !working && ambientOn
        for (level, item) in levelItems {
            item.state = (level == currentLevel) ? .on : .off
            item.isEnabled = !working
        }
        voiceItem.state = (noise?.mode == .ambient && noise?.focusOnVoice == true) ? .on : .off
        voiceItem.isEnabled = !working && ambientOn

        // Rows that keep the menu open draw from their items: redraw them.
        let rows = Array(modeItems.values) + Array(noiseItems.values) + Array(levelItems.values) + [voiceItem, levelItem]
        for item in rows { (item.view as? MenuRowView)?.refresh() }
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
        guard Self.noiseOrder.indices.contains(sender.tag) else { return }
        let mode = Self.noiseOrder[sender.tag]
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

    /// Opens the channel and reads everything when the menu opens. The channel
    /// stays open, and the items update live, until the menu closes.
    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menuOpen = true
        releaseTask?.cancel()
        releaseTask = nil
        releasePending = false
        guard !working else { watchPending = true; return }
        run { try await self.headphones.startWatching() }
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === statusItem.menu else { return }
        menuOpen = false
        watchPending = false
        liveRefresh?.cancel()
        liveRefresh = nil
        releasePending = true
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.releaseTask = nil
            self.releaseIfIdle()
        }
    }

    private func releaseIfIdle() {
        guard releasePending, !menuOpen, !working, pendingAction == nil, releaseTask == nil else { return }
        releasePending = false
        headphones.stopWatching()
    }

    /// The headphones send several notices for one change, so wait a moment
    /// and read everything once.
    private func scheduleLiveRefresh() {
        guard menuOpen, liveRefresh == nil else { return }
        liveRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard let self, !Task.isCancelled else { return }
            self.liveRefresh = nil
            guard self.menuOpen, !self.working else { return }
            do {
                self.status = try await self.headphones.readStatus()
                self.lastError = nil
            } catch {
                self.lastError = error.localizedDescription
            }
            self.updateUI()
        }
    }

    @objc private func quitChosen() {
        NSApp.terminate(nil)
    }

    /// Runs one exchange with the headphones and shows the result.
    private func run(_ action: @escaping () async throws -> HeadphoneStatus) {
        guard !working else {
            // Keep the latest choice and do it once the current exchange ends.
            pendingAction = action
            return
        }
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
            if let next = pendingAction {
                pendingAction = nil
                run(next)
                return
            }
            updateUI()
            if watchPending {
                watchPending = false
                if menuOpen { run { try await self.headphones.startWatching() } }
            }
            releaseIfIdle()
        }
    }
}
