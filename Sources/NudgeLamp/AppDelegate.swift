import NudgeLampCore
import AppKit
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let notifier = Notifier()
    private let source = SessionSource()
    private let phone = PhoneLink()
    private var tracker = Tracker()
    private var views: [SessionView] = []
    private var timer: Timer?
    private var animationTimer: Timer?
    private var frame = 0
    private var animationTick = 0
    private var ttys: [Int32: String?] = [:]
    private var focusAskedAt = Date.distantPast
    private var focusApp: String?
    private var focusTab: String?
    /// Terminal rules' answers per session process since `focusAskedAt`.
    private var paneFocus: [Int32: Bool] = [:]
    private static let anyInput = CGEventType(rawValue: ~0)!
    private var menuIsOpen = false
    private var openSubmenus = 0
    private var lampState: LampState = .idle
    private var pomodoro = Pomodoro()
    private var animator = CritterAnimator()
    private var lastPose: CritterPose?
    /// The critter lives on its own layer. Swapping layer contents is cheap, while
    /// swapping `button.image` makes AppKit lay out and redraw the whole status item.
    private let critterLayer = CALayer()
    /// Each distinct pose is drawn once per appearance. All loops together use about a hundred small images.
    private var poseImages: [CritterPose: CGImage] = [:]
    private var poseImagesKey = ""
    private var notificationPermission: Permission = .notAsked
    /// Reserves room for the critter so the count still lays out to its right.
    private var critterPlaceholder = NSImage()
    private var critterSize: CritterSize {
        get { CritterSize(rawValue: defaults.string(forKey: "size") ?? "") ?? .medium }
        set { defaults.set(newValue.rawValue, forKey: "size") }
    }

    /// The chosen size, shrunk if needed to fit this menu bar. The status item button is only
    /// 22 pt tall, but its window spans the whole menu bar (38 pt on a notched display),
    /// and the critter may use all of it.
    private var critterLayout: CritterLayout {
        let barHeight = statusItem.button?.window?.frame.height ?? NSStatusBar.system.thickness
        return CritterLayout.fit(critterSize, barHeight: barHeight)
    }

    private let defaults = UserDefaults.standard
    /// Sound names for each event. "None" turns the sound off.
    private static let waitingSoundKey = "sound.waiting"
    private static let finishedSoundKey = "sound.finished"
    private static let pomodoroSoundKey = "sound.pomodoro"
    private static let soundDefaults = [waitingSoundKey: "Funk", finishedSoundKey: "Glass", pomodoroSoundKey: "Hero"]

    private func sound(_ key: String) -> String {
        defaults.string(forKey: key) ?? Self.soundDefaults[key] ?? "None"
    }

    /// Sounds NSSound can play by name: the macOS system sounds plus any the user added.
    private static let availableSounds: [String] = {
        let folders = [
            "/System/Library/Sounds",
            "/Library/Sounds",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Sounds").path,
        ]
        let extensions: Set<String> = ["aiff", "aif", "wav", "mp3", "m4a", "caf"]
        var names = Set<String>()
        for folder in folders {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
                let url = URL(fileURLWithPath: file)
                if extensions.contains(url.pathExtension.lowercased()) {
                    names.insert(url.deletingPathExtension().lastPathComponent)
                }
            }
        }
        return names.sorted()
    }()
    private var bannersOn: Bool {
        get { defaults.object(forKey: "banners") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "banners") }
    }
    private var characterOn: Bool {
        get { defaults.object(forKey: "character") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "character") }
    }
    /// Off by default: a critter walking over someone's menu bar should be their choice.
    private var wanderOn: Bool {
        get { Self.demoWalk || defaults.bool(forKey: "wander") }
        set { defaults.set(newValue, forKey: "wander") }
    }

    // MARK: Walking

    private let walker = Walker()
    private var wanderer = Wanderer(timing: AppDelegate.demoWalk ? .demo : .normal)
    /// When the lamp's state or count last changed, or the user last clicked the critter or opened
    /// the menu. The critter heads out once this is `wanderDelay` old.
    private var quietSince = Date()
    private var lastSummary: (state: LampState, count: Int)?
    /// `--wander` walks after a few seconds of quiet with short rests, for trying it out.
    private static let demoWalk = CommandLine.arguments.contains("--wander")
    private static let wanderDelay: TimeInterval = demoWalk ? 3 : 30

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.wantsLayer = true
        critterLayer.magnificationFilter = .nearest
        statusItem.button?.layer?.addSublayer(critterLayer)

        notifier.onClick = { [weak self] pid in self?.reveal(pid: pid) }
        walker.onClick = { [weak self] in self?.walkerClicked() }
        // Lock and sleep act at once, so the presence file is gone before the Mac sleeps.
        phone.presence.onChange = { [weak self] in
            self?.phone.applyPresence()
            self?.refresh()
        }
        phone.start()
        source.onUpdate = { [weak self] in self?.refresh() }
        notifier.setUp()
        refreshNotificationPermission()

        // install.sh passes this flag so a fresh install starts with the Mac.
        if CommandLine.arguments.contains("--enable-login-item") {
            do {
                try SMAppService.mainApp.register()
            } catch {
                NSLog("Nudge Lamp: could not add login item: \(error.localizedDescription)")
            }
        }

        refresh()
        // Polling a handful of small files once a second costs less than watching them,
        // and it keeps working however Claude Code chooses to rewrite them.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let animationTimer = Timer(timeInterval: 1 / CritterAnimator.fps, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.animate() }
        }
        RunLoop.main.add(animationTimer, forMode: .common)
        self.animationTimer = animationTimer
    }

    func applicationWillTerminate(_ notification: Notification) {
        phone.shutdown()
    }

    /// Advances the critter one frame, in its slot or out on a walk.
    /// Skips the slot redraw when its pose did not change.
    private func animate() {
        guard characterOn, statusItem.button != nil else {
            walker.hide()
            return
        }
        let mood = CritterMood(lampState)
        let walking = walk(mood: mood)
        animationTick += 1
        let pose = walking.away
            ? CritterPose.socket
            : animator.next(mood: mood).plugged(mood: mood, tick: animationTick, homecoming: walking.homecoming)
        guard pose != lastPose else { return }
        lastPose = pose

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        critterLayer.contents = image(for: pose)
        CATransaction.commit()
    }

    /// The cached image of a pose, one image pixel per sprite pixel. The layers scale it up with
    /// nearest-neighbour filtering, which keeps it crisp at every size, so a 23 by 17 pixel image
    /// serves all sizes and screens. Only the appearance and the jump headroom change the pixels.
    private func image(for pose: CritterPose) -> CGImage? {
        guard let button = statusItem.button else { return nil }
        let appearance = button.effectiveAppearance
        let lift = critterLayout.lift
        let key = "\(appearance.name.rawValue)+\(lift)"
        if key != poseImagesKey || poseImages.count >= Self.maxPoseImages {
            poseImages.removeAll()
            poseImagesKey = key
        }
        if let image = poseImages[pose] { return image }
        let image = CritterRenderer.cgImage(pose, pixelScale: 1, lift: lift, appearance: appearance)
        poseImages[pose] = image
        return image
    }

    /// Every pose there is fits well under this; it only bounds memory if that ever changes.
    private static let maxPoseImages = 1024

    /// Moves the walking critter one frame. `away` is true while it is out of its slot,
    /// and `homecoming` for a moment after it plugs back in.
    private func walk(mood: CritterMood) -> (away: Bool, homecoming: Bool) {
        guard let button = statusItem.button, let window = button.window, let screen = window.screen else {
            walker.hide()
            if !wanderer.isHome { wanderer.comeHomeNow() }
            return (false, false)
        }
        // The slot in screen points: where the critter hops out from and back into.
        let slot = window.convertToScreen(button.convert(critterLayer.frame, to: nil))
        let points = critterLayout.points
        let track = WanderTrack(
            screenMinX: screen.frame.minX,
            screenMaxX: screen.frame.maxX,
            notch: Self.notch(of: screen),
            spriteWidth: slot.width
        )
        let frame = wanderer.step(
            mayWander: mayWander(on: screen),
            mood: mood,
            home: slot.minX,
            track: track,
            points: points
        )
        guard frame.away else {
            walker.hide()
            return (false, frame.homecoming)
        }
        // Land on whole device pixels so the pixel art stays crisp.
        let scale = window.backingScaleFactor
        let x = (frame.x * scale).rounded() / scale
        walker.show(
            image(for: frame.pose),
            frame: NSRect(x: x, y: slot.minY, width: slot.width, height: slot.height),
            track: NSRect(x: screen.frame.minX, y: slot.minY, width: screen.frame.width, height: slot.height)
        )
        return (true, false)
    }

    private func mayWander(on screen: NSScreen) -> Bool {
        guard wanderOn, !phone.presence.asleep, !phone.presence.screenLocked, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return false
        }
        // An auto-hiding menu bar is usually out of sight, so there is nothing to walk on.
        guard screen.visibleFrame.maxY < screen.frame.maxY, !menuIsOpen else { return false }
        return Date().timeIntervalSince(quietSince) >= Self.wanderDelay
    }

    /// The camera housing's span on a notched display, in screen points.
    private static func notch(of screen: NSScreen) -> ClosedRange<Double>? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { return nil }
        // The areas may be relative to the screen; shift them onto it if so.
        let offset = left.minX < screen.frame.minX ? screen.frame.minX : 0
        return (left.maxX + offset)...(right.minX + offset)
    }

    /// Clicking the walking critter sends it dashing back to its slot.
    private func walkerClicked() {
        quietSince = Date()
    }

    // MARK: Polling

    private func refresh() {
        // First, so a slow Apple Event below can never hold up removing the presence file.
        phone.applyPresence()
        source.poll()
        let records = source.records
        let before = Set(views.filter(\.state.needsYou).map(\.record.sessionId))

        // Asking iTerm2 for the focused tab is an Apple Event round trip. Only ask when the answer
        // can change something: a session needs you, or a session's status just changed.
        let previous = Dictionary(views.map { ($0.record.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        var matters: Set<String> = [], statusChanged = false
        for record in records {
            guard let old = previous[record.sessionId] else { continue }
            let changed = old.record.status != record.status
            if changed { statusChanged = true }
            if old.state.needsYou || changed { matters.insert(record.sessionId) }
        }
        let focused = matters.isEmpty ? [] : focusedSessionIds(records, matters: matters, urgent: statusChanged)

        let update = tracker.update(records, now: Date(), focused: focused)
        views = update.views
        announce(update.events)
        if let ended = pomodoro.tick(now: Date()) { pomodoroEnded(ended) }

        phone.pushIfDue(views)

        let after = Set(views.filter(\.state.needsYou).map(\.record.sessionId))
        notifier.clear(sessionIds: Array(before.subtracting(after)))

        frame += 1
        updateButton()
        // Rebuilding while a submenu is open would close it.
        if menuIsOpen && openSubmenus == 0 { rebuildMenu() }
    }

    /// Sessions in the tab or pane in front of the user. Scriptable terminals name their front tab
    /// in one call. Terminal rules, such as Rex, are asked pane by pane, so only the sessions in
    /// `matters` are asked, and each answer is kept until the next ask.
    private func focusedSessionIds(_ records: [SessionRecord], matters: Set<String>, urgent: Bool) -> Set<String> {
        let live = Set(records.map(\.pid))
        ttys = ttys.filter { live.contains($0.key) }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let stale = focusIsStale(front: front, urgent: urgent)
        if let scriptable = ScriptableTerminal(bundleID: front) {
            if stale { focusTab = scriptable.focusedTTY() }
            guard let tty = focusTab else { return [] }
            return Set(records.filter { terminal(of: $0.pid) == tty }.map(\.sessionId))
        }
        if stale { paneFocus = [:] }
        guard let front else { return [] }
        paneFocus = paneFocus.filter { live.contains($0.key) }
        let unknown = records.filter { matters.contains($0.sessionId) && paneFocus[$0.pid] == nil }
        guard !unknown.isEmpty else { return Set(records.filter { paneFocus[$0.pid] == true }.map(\.sessionId)) }
        let rules = (try? TerminalRules.load()) ?? TerminalRules.builtIn
        let asks = rules.contains { $0.app == front && $0.focus != nil }
        let started = Date()
        for record in unknown {
            // A hung terminal must not hold the menu bar for long; the rest count as not seen until the next ask.
            paneFocus[record.pid] = asks && Date().timeIntervalSince(started) < 1
                && Terminals.isFocused(pid: record.pid, frontApp: front, rules: rules)
        }
        return Set(records.filter { paneFocus[$0.pid] == true }.map(\.sessionId))
    }

    /// A session's terminal. A process keeps its terminal for life, so it is looked up once.
    private func terminal(of pid: Int32) -> String? {
        if let tty = ttys[pid] { return tty }
        let tty = ProcessLookup.tty(of: pid)
        ttys[pid] = tty
        return tty
    }

    /// Whether to ask the front app again which tab or pane is in front. Asking costs an Apple
    /// Event or a process, so the answer is reused until the keyboard or mouse has been used,
    /// since the tab cannot change without them. Even then it is asked at most every 2 seconds,
    /// unless a status just changed.
    private func focusIsStale(front: String?, urgent: Bool) -> Bool {
        let sinceAsked = Date().timeIntervalSince(focusAskedAt)
        let sinceInput = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: Self.anyInput)
        let touched = sinceInput < sinceAsked
        guard front != focusApp || focusAskedAt == .distantPast || (touched && (urgent || sinceAsked >= 2)) else {
            return false
        }
        focusAskedAt = Date()
        focusApp = front
        return true
    }

    /// Posts a banner per event and plays one sound. A waiting session wins over a finished one,
    /// since a new sound cuts off the one before it.
    private func announce(_ events: [LampEvent]) {
        guard !events.isEmpty else { return }
        if bannersOn { events.forEach(notifier.post) }
        let blocked = events.contains { $0.state == .blocked }
        play(sound(blocked ? Self.waitingSoundKey : Self.finishedSoundKey))
    }

    /// The sound playing now, so a new one can cut it off instead of overlapping it.
    private var playing: NSSound?

    private func play(_ name: String) {
        playing?.stop()
        guard name != "None" else { return }
        playing = NSSound(named: NSSound.Name(name))
        playing?.play()
    }

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let summary = LampSummary(views)
        lampState = summary.state
        // Any change to the state or the count calls the critter home and restarts the quiet clock.
        if lastSummary?.state != summary.state || lastSummary?.count != summary.needsYouCount {
            lastSummary = (summary.state, summary.needsYouCount)
            quietSince = Date()
        }
        let layout = critterLayout
        let critterWidth = CGFloat(CritterRenderer.columns) * layout.points
        let critterHeight = CGFloat(layout.height)
        if characterOn {
            // The placeholder only reserves width. Keeping it no taller than the button stops
            // the cell from scaling it, which would also shrink the reserved width.
            let size = NSSize(width: critterWidth, height: min(critterHeight, button.bounds.height))
            if critterPlaceholder.size != size { critterPlaceholder = NSImage(size: size) }
            if button.image !== critterPlaceholder { button.image = critterPlaceholder }
        } else {
            button.image = StatusIcon.image(for: summary.state, frame: frame)
        }
        var title = summary.needsYouCount > 0 ? " \(summary.needsYouCount)" : ""
        if let remaining = pomodoro.remaining(now: Date()) {
            title += (title.isEmpty ? " " : " · ") + Pomodoro.shortLabel(remaining)
        }
        if button.title != title { button.title = title }
        // Only on change: setting a tooltip, even to the same text, makes AppKit re-register it.
        let tip = summary.needsYouCount > 0
            ? "\(summary.needsYouCount) Claude Code session(s) need you"
            : "Nudge Lamp: \(StatusIcon.label(for: summary.state))"
        if button.toolTip != tip { button.toolTip = tip }

        critterLayer.isHidden = !characterOn
        if characterOn, let cell = button.cell as? NSButtonCell {
            // Center the critter on the button; it may extend above and below it into the bar.
            let slot = cell.imageRect(forBounds: button.bounds)
            let frame = NSRect(
                x: slot.minX,
                y: ((button.bounds.height - critterHeight) / 2).rounded(),
                width: critterWidth,
                height: critterHeight
            )
            if critterLayer.frame != frame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                critterLayer.frame = frame
                CATransaction.commit()
            }
        }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === self.menu { rebuildMenu() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else {
            openSubmenus += 1
            return
        }
        menuIsOpen = true
        quietSince = Date()
        refreshNotificationPermission()
        phone.reload()
    }

    private func refreshNotificationPermission() {
        Task {
            let permission = await Doctor.notifications()
            if permission != notificationPermission {
                notificationPermission = permission
                if menuIsOpen { rebuildMenu() }
            }
        }
    }

    /// Menu items that fix missing permissions. Empty once everything is allowed.
    private func setupItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        switch notificationPermission {
        case .allowed: break
        case .notAsked: items.append(actionItem("Allow Notifications…", #selector(askNotifications)))
        case .denied, .unavailable: items.append(actionItem("Turn On Notifications in Settings…", #selector(openNotificationSettings)))
        }
        // Only running terminals report a permission state; the rest show nothing.
        for terminal in ScriptableTerminal.allCases {
            switch Doctor.control(of: terminal) {
            case .notAsked:
                let item = actionItem("Allow \(terminal.name) Tab Switching…", #selector(askTerminalControl(_:)))
                item.representedObject = terminal.bundleID
                items.append(item)
            case .denied:
                items.append(actionItem("Allow \(terminal.name) Tab Switching in Settings…", #selector(openAutomationSettings)))
            default:
                break
            }
        }
        return items
    }
    /// Hovering a sound in a picker plays it, so you can compare sounds without choosing one.
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        guard let item, item.action == #selector(chooseSound(_:)),
              let pair = item.representedObject as? [String], pair.count == 2 else { return }
        play(pair[1])
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu === self.menu {
            menuIsOpen = false
            quietSince = Date()
            openSubmenus = 0
        } else {
            openSubmenus = max(0, openSubmenus - 1)
        }
    }

    /// A submenu listing every available sound, with the current choice checked.
    private func soundMenu(_ title: String, key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let current = sound(key)
        item.subtitle = current
        let submenu = NSMenu()
        submenu.delegate = self
        submenu.autoenablesItems = false
        for name in ["None"] + Self.availableSounds {
            let choice = NSMenuItem(title: name, action: #selector(chooseSound(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = [key, name]
            choice.state = name == current ? .on : .off
            submenu.addItem(choice)
        }
        item.submenu = submenu
        return item
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let now = Date()

        if let problem = source.problem {
            let item = NSMenuItem(title: problem, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else if views.isEmpty {
            let empty = NSMenuItem(title: "No Claude Code sessions running", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for view in views {
            let record = view.record
            let item = NSMenuItem(title: record.displayName, action: #selector(rowClicked(_:)), keyEquivalent: "")
            item.target = self
            item.image = StatusIcon.image(for: view.state, frame: frame, pointSize: 13)
            item.subtitle = "\(describe(view)), \(Self.duration(since: record.statusChangedAt, now: now))  ·  \(Self.shortPath(record.cwd))"
            item.representedObject = record.pid
            item.toolTip = "Click to open this session in its terminal"
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let setup = setupItems()
        if !setup.isEmpty {
            let header = NSMenuItem(title: "Setup", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            setup.forEach(menu.addItem)
            menu.addItem(.separator())
        }
        menu.addItem(pomodoroMenu(now: now))
        if views.contains(where: { $0.state == .finished }) {
            menu.addItem(actionItem("Mark All as Seen", #selector(markAllSeen)))
        }
        menu.addItem(settingsMenu())
        menu.addItem(.separator())
        menu.addItem(actionItem("Quit Nudge Lamp", #selector(quit), key: "q"))
    }

    /// Every setting in one submenu, so the top level stays short.
    private func settingsMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.delegate = self
        submenu.autoenablesItems = false
        submenu.addItem(soundMenu("Sound When Waiting", key: Self.waitingSoundKey))
        submenu.addItem(soundMenu("Sound When Finished", key: Self.finishedSoundKey))
        let test = actionItem("Send Test Nudge", #selector(sendTestNudge))
        test.toolTip = "Plays the waiting sound and shows a sample banner"
        submenu.addItem(test)
        submenu.addItem(toggleItem("Show Banners", on: bannersOn, #selector(toggleBanners)))
        submenu.addItem(.separator())
        submenu.addItem(phone.menuItem(delegate: self))
        submenu.addItem(.separator())
        submenu.addItem(toggleItem("Animated Critter", on: characterOn, #selector(toggleCharacter)))
        submenu.addItem(sizeMenu())
        let wander = toggleItem("Walk When Idle", on: wanderOn, #selector(toggleWander))
        wander.isEnabled = characterOn
        wander.toolTip = "When nothing needs you, the critter hops out and walks along the menu bar"
        submenu.addItem(wander)
        submenu.addItem(.separator())
        submenu.addItem(toggleItem("Open at Login", on: SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        item.submenu = submenu
        return item
    }

    private func describe(_ view: SessionView) -> String {
        switch view.state {
        case .blocked:
            view.record.waitingFor.map { "Waiting for you: \($0)" } ?? "Waiting for you"
        case .finished:
            "Finished, your turn"
        case .working:
            view.record.status == "shell" ? "Running a shell command" : "Working"
        case .idle:
            "Idle"
        }
    }

    private func actionItem(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func toggleItem(_ title: String, on: Bool, _ action: Selector) -> NSMenuItem {
        let item = actionItem(title, action)
        item.state = on ? .on : .off
        return item
    }

    // MARK: Actions

    @objc private func rowClicked(_ sender: NSMenuItem) {
        guard let pid = sender.representedObject as? Int32 else { return }
        reveal(pid: pid)
    }

    private func reveal(pid: Int32) {
        if let record = views.first(where: { $0.record.pid == pid })?.record {
            tracker.acknowledge(sessionId: record.sessionId)
        }
        Terminals.reveal(pid: pid)
        refresh()
    }

    @objc private func markAllSeen() {
        tracker.acknowledgeAll()
        refresh()
    }

    @objc private func askNotifications() {
        notifier.setUp()
        refreshNotificationPermission()
    }

    @objc private func openNotificationSettings() {
        NSWorkspace.shared.open(Doctor.notificationSettingsURL)
    }

    @objc private func askTerminalControl(_ sender: NSMenuItem) {
        guard let terminal = ScriptableTerminal(bundleID: sender.representedObject as? String) else { return }
        // The consent prompt blocks the calling thread until answered, so keep it off the main thread.
        Task.detached { _ = Doctor.control(of: terminal, askIfNeeded: true) }
    }

    @objc private func openAutomationSettings() {
        NSWorkspace.shared.open(Doctor.automationSettingsURL)
    }

    /// Saves the picked sound and plays it once as a preview.
    @objc private func chooseSound(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        defaults.set(pair[1], forKey: pair[0])
        play(pair[1])
    }

    /// Plays the waiting sound and posts a sample banner, the way a real waiting session would.
    @objc private func sendTestNudge() {
        let name = sound(Self.waitingSoundKey)
        play(name)
        if bannersOn { notifier.postTest(sound: name) }
    }

    @objc private func toggleBanners() { bannersOn.toggle() }

    // MARK: Pomodoro

    /// Start, stop and sound for the pomodoro timer. While it runs, the time left shows next to
    /// the bulb in whole minutes and here to the second.
    private func pomodoroMenu(now: Date) -> NSMenuItem {
        let item = NSMenuItem(title: "Pomodoro", action: nil, keyEquivalent: "")
        if let phase = pomodoro.phase, let remaining = pomodoro.remaining(now: now) {
            item.subtitle = "\(phase.title), \(Pomodoro.clockLabel(remaining)) left"
        }
        let submenu = NSMenu()
        submenu.delegate = self
        submenu.autoenablesItems = false
        for phase in Pomodoro.Phase.allCases {
            let minutes = Int(phase.length / 60)
            let verb = pomodoro.phase == nil ? "Start" : "Restart as"
            let start = actionItem("\(verb) \(phase.title) (\(minutes) min)", #selector(startPomodoro(_:)))
            start.representedObject = phase.rawValue
            submenu.addItem(start)
        }
        if pomodoro.isRunning {
            submenu.addItem(actionItem("Stop Timer", #selector(stopPomodoro)))
        }
        submenu.addItem(.separator())
        submenu.addItem(soundMenu("Sound When Done", key: Self.pomodoroSoundKey))
        item.submenu = submenu
        return item
    }

    @objc private func startPomodoro(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let phase = Pomodoro.Phase(rawValue: raw) else { return }
        pomodoro.start(phase, now: Date())
        updateButton()
    }

    @objc private func stopPomodoro() {
        pomodoro.stop()
        updateButton()
    }

    private func pomodoroEnded(_ phase: Pomodoro.Phase) {
        let name = sound(Self.pomodoroSoundKey)
        play(name)
        if bannersOn { notifier.postPomodoro(ended: phase) }
    }

    private func sizeMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
        item.subtitle = critterSize.title
        let submenu = NSMenu()
        submenu.delegate = self
        submenu.autoenablesItems = false
        for size in CritterSize.allCases {
            let choice = NSMenuItem(title: size.title, action: #selector(chooseSize(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = size.rawValue
            choice.state = size == critterSize ? .on : .off
            submenu.addItem(choice)
        }
        item.submenu = submenu
        return item
    }

    @objc private func chooseSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let size = CritterSize(rawValue: raw) else { return }
        critterSize = size
        lastPose = nil
        updateButton()
    }

    @objc private func toggleWander() {
        wanderOn.toggle()
        if !wanderOn {
            wanderer.comeHomeNow()
            walker.hide()
            lastPose = nil
        }
    }

    @objc private func toggleCharacter() {
        characterOn.toggle()
        lastPose = nil
        updateButton()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("Nudge Lamp: login item change failed: \(error.localizedDescription)")
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Formatting

    static func duration(since date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86_400)d"
        }
    }

    static func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
