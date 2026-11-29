import NudgeLampCore
import AppKit

/// The Phone menu and its settings. The logic lives in `PhoneEngine` (tested in NudgeLampCore):
/// - the presence file, which stops the Claude app's own Remote Control pushes while you are at the Mac,
/// - optional ntfy pushes for sessions that wait while you are away.
@MainActor
final class PhoneLink: NSObject {
    let presence = PresenceMonitor()
    private let presenceGuard = PresenceGuard(url: PresenceMarker.defaultURL)
    private var watchdog: DispatchSourceTimer?
    private var guardProcess: Process?
    private var guardStartedAt = Date.distantPast
    private var stopping = false
    private let client: NtfyClient
    private var configProblem: String?
    private var claudeSetup: ClaudeSettings.PresenceSetup = .missing
    private weak var submenuDelegate: NSMenuDelegate?
    private let defaults = UserDefaults.standard
    private let sleepGuard = SleepGuard()
    private var wakePolicy = WakePolicy()

    /// On by default: without it the Mac can idle-sleep before a push goes out.
    private var keepAwake: Bool {
        get { defaults.object(forKey: "phone.keepAwake") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "phone.keepAwake") }
    }

    private let engine: PhoneEngine

    override init() {
        let client = NtfyClient()
        self.client = client
        engine = PhoneEngine(
            markerURL: PresenceMarker.defaultURL,
            options: Self.storedOptions,
            sender: { request, done in
                // The completion runs back on the main actor, where the engine lives.
                Task { @MainActor in done(await client.send(request)) }
            },
            clock: { Date() }
        )
        super.init()
    }

    var present: Bool { engine.present }
    private var config: ValidNtfyConfig? { engine.config }

    // MARK: Settings

    private static var storedOptions: PhoneEngine.Options {
        let defaults = UserDefaults.standard
        return PhoneEngine.Options(
            // On by default. The file is harmless until Claude Code is told to look at it.
            presenceOn: defaults.object(forKey: "phone.presence") as? Bool ?? true,
            pushOn: defaults.bool(forKey: "phone.ntfy"),
            awayAfter: Self.clamp(defaults.double(forKey: "phone.awayAfter"), Self.awayChoices, fallback: 120),
            grace: Self.clamp(defaults.double(forKey: "phone.grace"), Self.graceChoices, fallback: 30),
            includeNames: defaults.bool(forKey: "phone.names"),
            includeFinished: defaults.bool(forKey: "phone.finished"),
            scope: PushScope(rawValue: defaults.string(forKey: "phone.scope") ?? "") ?? .everyWait
        )
    }

    /// Saves one change and hands the new options to the engine.
    private func update(_ change: (inout PhoneEngine.Options) -> Void) {
        var options = engine.options
        change(&options)
        defaults.set(options.presenceOn, forKey: "phone.presence")
        defaults.set(options.pushOn, forKey: "phone.ntfy")
        defaults.set(options.awayAfter, forKey: "phone.awayAfter")
        defaults.set(options.grace, forKey: "phone.grace")
        defaults.set(options.includeNames, forKey: "phone.names")
        defaults.set(options.includeFinished, forKey: "phone.finished")
        defaults.set(options.scope.rawValue, forKey: "phone.scope")
        engine.options = options
    }

    /// Shorter means fewer prompts fall in the gap after you leave, at the cost of the Claude
    /// app pushing while you sit and read without touching anything.
    private static let awayChoices: [TimeInterval] = [15, 30, 60, 120, 300, 600]
    private static let graceChoices: [TimeInterval] = [15, 30, 60, 120, 300]

    /// A value typed into `defaults write` that is not on the menu falls back to the default.
    private static func clamp(_ value: Double, _ choices: [Double], fallback: Double) -> Double {
        choices.contains(value) ? value : fallback
    }

    // MARK: Lifecycle

    func start() {
        // A file left by an earlier run would mute the phone, so clear it before anything else.
        engine.start()
        // pkill, logout and crashes skip applicationWillTerminate. These handlers remove the
        // file anyway, even with the main thread stuck.
        presenceGuard.installSignalHandlers()
        startWatchdog()
        startGuardProcess()
        Task.detached(priority: .utility) {
            if let problem = SweeperAgent.install() {
                NSLog("Nudge Lamp: presence sweeper not installed: \(problem)")
            }
        }
        reload()
        offerClaudeSetupOnce()
    }

    /// Removes the presence file. Runs on quit.
    func shutdown() {
        stopping = true
        engine.shutdown()
        sleepGuard.set(false)
    }

    /// If the main thread stops ticking (a hung Apple Event, a deadlock), nobody would update
    /// the file, so a background timer removes it. The next normal tick puts it back.
    private func startWatchdog() {
        watchdog = Self.makeWatchdog(presenceGuard)
    }

    /// Nonisolated on purpose. A closure written inside this main-actor class would be main-actor
    /// isolated, and Swift traps when the timer runs it on a background queue.
    nonisolated private static func makeWatchdog(_ presenceGuard: PresenceGuard) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { presenceGuard.check() }
        timer.resume()
        return timer
    }

    /// A force quit sends SIGKILL, which no handler in this process can catch. A second copy
    /// of Nudge Lamp waits for this one to exit, however it exits, and removes the file.
    /// It sleeps in kqueue, so it uses no CPU. If it is killed, it is started again.
    private func startGuardProcess() {
        guard !stopping, let executable = Bundle.main.executableURL else { return }
        // Restart at most every 10 s, so a guard that keeps dying cannot spin.
        guard Date().timeIntervalSince(guardStartedAt) > 10 else { return }
        guardStartedAt = Date()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--presence-guard", String(getpid())]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Foundation calls this on a background thread. It must be @Sendable: a closure written
        // in this main-actor class would otherwise be main-actor isolated, and Swift traps when
        // such a closure runs off the main thread.
        process.terminationHandler = { @Sendable [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 11) {
                MainActor.assumeIsolated { self?.startGuardProcess() }
            }
        }
        do {
            try process.run()
            guardProcess = process
        } catch {
            NSLog("Nudge Lamp: could not start the presence guard: \(error.localizedDescription)")
        }
    }

    private var reloadGeneration = 0

    /// Rereads the ntfy settings and Claude Code's settings; done when the menu opens.
    /// The keychain read runs off the main thread: after an update macOS may ask whether the
    /// new copy may read the topic, and that question must not freeze the menu bar.
    func reload() {
        claudeSetup = ClaudeSettings.presenceSetup(marker: engine.markerURL)
        reloadGeneration += 1
        let generation = reloadGeneration
        Task.detached(priority: .userInitiated) {
            let result = Result { () throws(NtfyConfig.LoadError) -> NtfyConfig in try NtfyConfig.load() }
            await MainActor.run {
                guard generation == self.reloadGeneration else { return }
                self.apply(result)
            }
        }
    }

    private func apply(_ result: Result<NtfyConfig, NtfyConfig.LoadError>) {
        switch result {
        case .success(let stored):
            // load() has already validated the values, so this cannot fail here.
            engine.setConfig(try? stored.validated())
            configProblem = nil
        case .failure(let error):
            engine.setConfig(nil)
            configProblem = error == .missing ? nil : error.description
        }
    }

    /// The same as reload, but waits. Only for actions the user just chose, where a keychain
    /// question is expected.
    private func reloadNow() {
        reloadGeneration += 1
        apply(Result { () throws(NtfyConfig.LoadError) -> NtfyConfig in try NtfyConfig.load() })
    }

    // MARK: Tick

    /// Updates the presence file. Runs first on every tick, before anything that can block,
    /// and right away on lock or sleep.
    func applyPresence(now: Date = Date()) {
        presenceGuard.beat(now: now)
        engine.applyPresence(presence.input(now: now), now: now)
    }

    /// Sends a push if one is due. Runs once a tick, after the session views update.
    func pushIfDue(_ views: [SessionView], now: Date = Date()) {
        engine.pushIfDue(views, now: now)
        let awake = wakePolicy.shouldStayAwake(views, now: now)
        sleepGuard.set(keepAwake && awake)
    }

    // MARK: Menu

    /// - Parameter delegate: set on every submenu, so the app knows not to rebuild the menu under it.
    func menuItem(delegate: NSMenuDelegate) -> NSMenuItem {
        submenuDelegate = delegate
        let options = engine.options
        let item = NSMenuItem(title: "Phone", action: nil, keyEquivalent: "")
        item.subtitle = present ? "You're at the Mac" : "You're away"
        let menu = NSMenu()
        menu.delegate = delegate
        menu.autoenablesItems = false

        menu.addItem(header("Claude App Pushes"))
        let skip = toggle("Mute While I'm at the Mac", options.presenceOn, #selector(togglePresence))
        skip.toolTip = "Keeps a file that tells Claude Code not to push to your phone while you are here"
        skip.subtitle = presenceSubtitle
        menu.addItem(skip)
        if claudeSetup == .ready {
            menu.addItem(action("Remove Claude Code Settings…", #selector(removeClaudeSettings)))
        } else {
            menu.addItem(action("Set Up Claude Code…", #selector(setUpClaude)))
        }

        menu.addItem(.separator())
        menu.addItem(header("ntfy Pushes"))
        let push = toggle("Push When I'm Away", options.pushOn && config != nil, #selector(togglePush))
        push.toolTip = "Sends a push through ntfy when a session waits and you are away from the Mac"
        menu.addItem(push)
        menu.addItem(scopeMenu(current: options.scope))
        menu.addItem(action(config == nil ? "Set Up ntfy…" : "Show ntfy Setup…", #selector(setUpNtfy)))
        let test = action("Send Test Push", #selector(sendTestPush))
        test.isEnabled = config != nil
        menu.addItem(test)
        menu.addItem(choiceMenu("Push After", Self.graceChoices, current: options.grace, #selector(chooseGrace(_:))))
        menu.addItem(toggle("Include Session Names", options.includeNames, #selector(toggleNames)))
        menu.addItem(toggle("Also When a Session Finishes", options.includeFinished, #selector(toggleFinished)))
        if let note = configProblem ?? engine.status {
            let line = NSMenuItem(title: note, action: nil, keyEquivalent: "")
            line.isEnabled = false
            menu.addItem(line)
        }

        if claudeSetup == .ready && config == nil {
            let hint = NSMenuItem(title: "Prompts in the first minutes after you leave reach the phone only through ntfy", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(.separator())
        let awake = toggle("Keep Mac Awake While Claude Works or Waits", keepAwake, #selector(toggleKeepAwake))
        awake.toolTip = "A sleeping Mac cannot push. Holds off idle sleep while a session works, and up to 30 minutes while one waits. The display can still sleep; closing the lid still sleeps the Mac."
        awake.subtitle = sleepGuard.holding ? "Holding the Mac awake now" : nil
        menu.addItem(awake)
        menu.addItem(choiceMenu("Away After No Input For", Self.awayChoices, current: options.awayAfter, #selector(chooseAway(_:))))

        item.submenu = menu
        return item
    }

    private var presenceSubtitle: String {
        if let error = engine.markerError { return "Error: \(error.description)" }
        switch claudeSetup {
        case .ready: return engine.options.presenceOn ? "On" : "Off"
        case .missing: return "Not in ~/.claude/settings.json yet"
        case .otherFile: return "~/.claude/settings.json names a different file"
        case .unreadable: return "Can't read ~/.claude/settings.json"
        }
    }

    private func scopeMenu(current: PushScope) -> NSMenuItem {
        let item = NSMenuItem(title: "Push For", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.delegate = submenuDelegate
        menu.autoenablesItems = false
        let choices: [(PushScope, String, String)] = [
            (.everyWait, "Every Wait", "Pushes every session that waits while you are away"),
            (.onlyMuted, "Only Waits the Claude App Skipped",
             "Pushes only waits that began while you were at the Mac, which Claude Code did not push because of the presence file. Use it when every session runs with Remote Control."),
        ]
        for (scope, title, tip) in choices {
            let option = action(title, #selector(chooseScope(_:)))
            option.representedObject = scope.rawValue
            option.state = scope == current ? .on : .off
            option.toolTip = tip
            menu.addItem(option)
            if scope == current { item.subtitle = title }
        }
        item.submenu = menu
        return item
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    private func toggle(_ title: String, _ on: Bool, _ selector: Selector) -> NSMenuItem {
        let item = action(title, selector)
        item.state = on ? .on : .off
        return item
    }

    private func choiceMenu(_ title: String, _ choices: [TimeInterval], current: TimeInterval, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.subtitle = Self.label(current)
        let menu = NSMenu()
        menu.delegate = submenuDelegate
        menu.autoenablesItems = false
        for choice in choices {
            let option = action(Self.label(choice), selector)
            option.representedObject = choice
            option.state = choice == current ? .on : .off
            menu.addItem(option)
        }
        item.submenu = menu
        return item
    }

    private static func label(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) seconds" : seconds == 60 ? "1 minute" : "\(Int(seconds / 60)) minutes"
    }

    // MARK: Actions

    @objc private func togglePresence() {
        update { $0.presenceOn.toggle() }
        applyPresence()
    }

    @objc private func togglePush() {
        if config == nil {
            setUpNtfy()
            guard config != nil else { return }
            update { $0.pushOn = true }
        } else {
            update { $0.pushOn.toggle() }
        }
    }

    @objc private func toggleNames() { update { $0.includeNames.toggle() } }

    @objc private func toggleKeepAwake() {
        keepAwake.toggle()
        if !keepAwake { sleepGuard.set(false) }
    }

    @objc private func toggleFinished() { update { $0.includeFinished.toggle() } }

    @objc private func chooseScope(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let scope = PushScope(rawValue: raw) else { return }
        update { $0.scope = scope }
    }

    @objc private func chooseGrace(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? TimeInterval else { return }
        update { $0.grace = value }
    }

    @objc private func chooseAway(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? TimeInterval else { return }
        update { $0.awayAfter = value }
    }

    @objc private func sendTestPush() { engine.sendTest() }

    /// Offers to add the presence setting (and the push switch) to ~/.claude/settings.json.
    /// Nothing is written unless the user clicks Add.
    @objc private func setUpClaude() {
        defaults.set(true, forKey: Self.claudeSetupAskedKey)
        let url = ClaudeSettings.userSettingsURL
        let alert = NSAlert()
        alert.messageText = "Send Claude Code pushes to your phone only when you're away?"
        var replacing = ""
        if case .otherFile(let path) = claudeSetup {
            replacing = "\n\nIt currently names another file (\(path)); that value will be replaced."
        }
        alert.informativeText = """
        Nudge Lamp will add one line under "env" in ~/.claude/settings.json:

        \(ClaudeSettings.snippet(marker: engine.markerURL))

        so Claude Code skips its Remote Control pushes while you are at the Mac.\(replacing)

        The rest of the file is left exactly as it is, and the original is kept next to it as \
        settings.json.nudgelamp-backup. You can undo it from the Phone menu.

        Start new Claude Code sessions afterwards; running ones keep their old settings. To get \
        pushes, start sessions with Remote Control, for example with: alias cc='claude --remote-control'
        """
        let checkbox = NSButton(checkboxWithTitle: "Also turn on \"Push when actions required\"", target: nil, action: nil)
        checkbox.state = .on
        alert.accessoryView = checkbox
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Not Now")
        alert.addButton(withTitle: "Don't Ask Again")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let change = SettingsEditor.Change(
            env: [ClaudeSettings.presenceKey: engine.markerURL.path],
            flags: checkbox.state == .on ? [SettingsEditor.pushWhenActionsRequired: true] : [:]
        )
        do {
            let backup = try SettingsEditor.edit(url) { text throws(SettingsEditor.Failure) in
                try SettingsEditor.applying(change, to: text)
            }
            reload()
            inform(
                "Claude Code is set up",
                "Start a new session with claude --remote-control and your phone gets pushes only while you are away."
                    + (backup.map { "\n\nBackup: \($0.path)" } ?? "")
            )
        } catch {
            inform("Claude Code settings were not changed", error.description + "\n\n" + url.path)
        }
    }

    /// Takes out exactly what Set Up Claude Code added.
    @objc private func removeClaudeSettings() {
        let alert = NSAlert()
        alert.messageText = "Remove Nudge Lamp's lines from Claude Code's settings?"
        alert.informativeText = """
        Removes the \(ClaudeSettings.presenceKey) line from "env" and the "Push when actions required" \
        switch from ~/.claude/settings.json. Everything else stays. New sessions will push to your \
        phone even while you are at the Mac.
        """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try SettingsEditor.edit(ClaudeSettings.userSettingsURL) { text throws(SettingsEditor.Failure) in
                try SettingsEditor.removing(
                    envKeys: [ClaudeSettings.presenceKey],
                    flags: [SettingsEditor.pushWhenActionsRequired],
                    from: text
                )
            }
            reload()
        } catch {
            inform("Claude Code settings were not changed", error.description)
        }
    }

    private func inform(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate()
        alert.runModal()
    }

    private static let claudeSetupAskedKey = "phone.claudeSetupAsked"

    /// Asks once, a few seconds after launch, if Claude Code is not set up yet.
    private func offerClaudeSetupOnce() {
        guard !defaults.bool(forKey: Self.claudeSetupAskedKey), Bundle.main.bundleIdentifier != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.claudeSetup != .ready, !self.defaults.bool(forKey: Self.claudeSetupAskedKey) else { return }
                self.setUpClaude()
            }
        }
    }

    /// Creates the ntfy settings file with a new random topic if there is none, then shows
    /// how to subscribe on the phone.
    @objc func setUpNtfy() {
        let url = NtfyConfig.defaultURL
        var stored: NtfyConfig
        do {
            stored = try NtfyConfig.load(from: url)
        } catch .missing {
            stored = NtfyConfig(topic: NtfyConfig.randomTopic())
            guard save(stored, to: url) else { return }
        } catch {
            let alert = NSAlert()
            alert.messageText = "The ntfy settings have a problem"
            alert.informativeText = "\(error.description)\n\n\(url.path)"
            alert.addButton(withTitle: "Replace With a New Topic")
            alert.addButton(withTitle: "Show File")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate()
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                stored = NtfyConfig(topic: NtfyConfig.randomTopic())
                guard save(stored, to: url) else { return }
            case .alertSecondButtonReturn:
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            default:
                return
            }
        }
        reloadNow()
        guard config != nil else { return }

        let alert = NSAlert()
        alert.messageText = "Subscribe on your iPhone"
        alert.informativeText = """
        1. Install the free ntfy app from the App Store.
        2. Tap +, paste the topic below and keep the server as \(stored.server).
        3. Allow notifications when asked.

        Topic: \(stored.topic)

        Copy Topic puts it on the clipboard, which reaches your iPhone through Universal Clipboard. \
        Anyone who knows this topic can read your pushes, so keep it private. Pushes say only how \
        many sessions need you unless you turn on Include Session Names.

        The topic and any access token are kept in your login keychain. The settings file holds \
        only the server address. To use a token, add "token": "tk_..." to the file; Nudge Lamp \
        moves it into the keychain and removes it from the file.

        Settings file: \(url.path)
        """
        alert.addButton(withTitle: "Copy Topic")
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Show File")
        NSApp.activate()
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            copySecret(stored.topic)
        case .alertThirdButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        default:
            break
        }
    }

    private func save(_ stored: NtfyConfig, to url: URL) -> Bool {
        do {
            try stored.save(to: url)
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not save the ntfy settings"
            alert.informativeText = String(describing: error)
            NSApp.activate()
            alert.runModal()
            return false
        }
    }

    /// How long a copied secret stays on the clipboard. Long enough to paste it on the iPhone.
    static let secretClipboardLifetime: TimeInterval = 120

    /// Marks the clipboard entry as concealed, which clipboard managers that follow the
    /// nspasteboard.org convention take as "do not keep in history". The clipboard is readable
    /// by every app, so the secret is wiped after `secretClipboardLifetime`, unless something
    /// else was copied meanwhile.
    private func copySecret(_ value: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(value, forType: .string)
        board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let copied = board.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.secretClipboardLifetime) {
            let board = NSPasteboard.general
            if board.changeCount == copied { board.clearContents() }
        }
    }

    // MARK: Doctor

    nonisolated static func doctorRows() -> [(String, String)] {
        let markerURL = PresenceMarker.defaultURL
        let claude: String = switch ClaudeSettings.presenceSetup(marker: markerURL) {
        case .ready: "set in ~/.claude/settings.json"
        case .missing: "not set. Use Phone > Set Up Claude Code in the menu"
        case .otherFile(let path): "points at another file: \(path)"
        case .unreadable: "~/.claude/settings.json could not be read"
        }
        let ntfy: String
        do {
            let stored = try NtfyConfig.load()
            let valid = try stored.validated()
            ntfy = "ready, topic \(stored.maskedTopic) on \(valid.publishURL.host ?? "?")\(stored.token == nil ? "" : " with token")"
        } catch let error as NtfyConfig.LoadError {
            ntfy = error.description
        } catch {
            ntfy = "\(error)"
        }
        return [
            ("Presence file", markerURL.path),
            ("Claude presence", claude),
            ("Presence sweeper", SweeperAgent.isLoaded() ? "loaded in launchd" : "not loaded"),
            ("ntfy pushes", ntfy),
        ]
    }
}

/// Installs the launchd job that runs `NudgeLamp --presence-sweep` while the presence file exists.
/// See `PresenceSweep`. Written to ~/Library/LaunchAgents with absolute paths, because launchd
/// does not expand `~`. macOS may show a "Background Items Added" notice the first time.
enum SweeperAgent {
    /// - Returns: a problem description, or nil when the job is installed and loaded.
    static func install() -> String? {
        // `swift run` has no bundle; only the real app installs the job.
        guard Bundle.main.bundleIdentifier != nil, let executable = Bundle.main.executableURL else {
            return "not running as an app"
        }
        let url = PresenceSweep.plistURL
        do {
            let wanted = try PresenceSweep.plist(executable: executable, marker: PresenceMarker.defaultURL)
            let current = try? Data(contentsOf: url)
            if current != wanted {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try SecureFile.writeAtomically(wanted, to: url)
                // The job may be loaded with an older path, for example after the app moved.
                _ = launchctl(["bootout", "gui/\(getuid())/\(PresenceSweep.label)"])
            } else if isLoaded() {
                return nil
            }
            let status = launchctl(["bootstrap", "gui/\(getuid())", url.path])
            return status == 0 || isLoaded() ? nil : "launchctl bootstrap exited with \(status)"
        } catch {
            return "\(error)"
        }
    }

    /// Unloads and deletes the job. For uninstalling.
    static func remove() {
        _ = launchctl(["bootout", "gui/\(getuid())/\(PresenceSweep.label)"])
        try? SecureFile.remove(PresenceSweep.plistURL)
    }

    static func isLoaded() -> Bool {
        launchctl(["print", "gui/\(getuid())/\(PresenceSweep.label)"]) == 0
    }

    private static func launchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
