import AppKit
import ServiceManagement
import Sparkle
import UniformTypeIdentifiers

/// Inquiline itself: an icon in the menu bar that runs Android for the apps in
/// the Applications folder, and adds APKs and Google Play. Android starts when an
/// app opens and stops a while after the last one quits, so it holds no memory unused.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, SPUStandardUserDriverDelegate {
    private static let appPrefix = "io.github.inquiline-app.app."

    private var statusItem: NSStatusItem!
    /// Sparkle: checks GitHub for a new version once a day, and on "Check for Updates…".
    /// Installing one quits Inquiline, which stops its apps and Android first.
    private var updater: SPUStandardUpdaterController?
    private var library: Library!
    private let launchQueue = DispatchQueue(label: "inquiline.launch", autoreleaseFrequency: .workItem)
    private let terminationSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    private var busy = 0
    private var status: String? {
        didSet {
            updateStatusIcon()
            if let status { progress?.show(status) }
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Two copies would fight over one Android: a second one, such as another download
        // of Inquiline, passes what it was asked to open on to the first and leaves
        // without touching Android.
        running = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .first { $0 != .current }
        if running != nil { return }
        // APKs opened from Finder can arrive before didFinishLaunching.
        library = Library(home: AndroidRuntime.shared.home)
        AndroidRuntime.shared.onPackagesChanged = { [weak self] in
            DispatchQueue.main.async { self?.packagesChanged() }
        }
        AppShortcuts.onRemoved = { [weak self] package in
            DispatchQueue.main.async {
                self?.removedFromApplications(package)
                DesktopWidgets.shared.remove(package: package)
            }
        }
        library.onChange = { [weak self] in
            self?.updateShortcuts()
            self?.shareAppsWithPhones()
        }
        shareAppsWithPhones()
        // The phone remote's app list opens an app as the Dock does: its Mac app, in front.
        PhoneRemoteDoor.shared.onLaunch = { package in
            guard let app = AppShortcuts.bundle(of: package) else { return }
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func shareAppsWithPhones() {
        PhoneRemoteDoor.shared.setApps(library.apps.map { ($0.package, $0.label) })
    }

    private var running: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let running {
            running.activate()
            exit(0)
        }
        if offerToMoveToApplications() { return }
        watchForRemoval()
        AppLog.write("Started \(ProblemReport.version) on \(ProblemReport.mac), \(ProblemReport.macOS)")
        watchForCrashes()
        // The game controllers, read here alone for every app's window.
        SDLGamepads.shared.startHub()
        // A test copy (INQUILINE_HOME) never replaces itself.
        if AndroidRuntime.testHome == nil {
            updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: self)
        }
        // Android's connections can drop at any time, which must not end the app.
        signal(SIGPIPE, SIG_IGN)
        // Without this, being killed would leave the VM running with no app to stop it.
        signal(SIGTERM, SIG_IGN)
        terminationSource.setEventHandler { NSApp.terminate(nil) }
        terminationSource.resume()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self
        updateStatusIcon()
        updateShortcuts()

        NotificationBridge.shared.appInfo = { [weak self] package in
            guard let self, let app = library.app(package: package) else { return nil }
            return (app.label, library.icon(package: package))
        }
        NotificationBridge.shared.openApp = { [weak self] package, fromNotification in
            self?.updateShortcuts { locations in
                guard let app = locations[package] else {
                    AppLog.write("\(package) has no app on the Mac to open")
                    return
                }
                let configuration = NSWorkspace.OpenConfiguration()
                if fromNotification { configuration.arguments = [NotificationBridge.fromNotification] }
                NSWorkspace.shared.openApplication(at: app, configuration: configuration)
            }
        }

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        // Android follows the Mac's languages, appearance, time zone and clock as they change.
        let macSettings: [(NotificationCenter, Notification.Name)] = [
            (DistributedNotificationCenter.default(), Notification.Name("AppleInterfaceThemeChangedNotification")),
            (DistributedNotificationCenter.default(), Notification.Name("AppleLanguagePreferencesChangedNotification")),
            (DistributedNotificationCenter.default(), Notification.Name("AppleTimePreferencesChangedNotification")),
            (NotificationCenter.default, NSLocale.currentLocaleDidChangeNotification),
            (NotificationCenter.default, .NSSystemTimeZoneDidChange),
        ]
        for (notifications, name) in macSettings {
            notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.launchQueue.async { AndroidRuntime.shared.followMac() }
            }
        }
        AndroidRuntime.shared.onSleep = { [weak self] in DispatchQueue.main.async { self?.androidWantsToSleep() } }
        EngineControl.onResume = { [weak self] in DispatchQueue.main.async { self?.lastResume = Date() } }
        memoryPressure.resume()
        // A game loading for the first time reads gigabytes within a minute, so the cache is
        // looked at often; it costs a few milliseconds when there's nothing to drop.
        Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            guard AndroidRuntime.shared.isRunning else { return }
            DispatchQueue.global(qos: .utility).async { AndroidRuntime.shared.trimFileCache() }
        }

        CommandLine.arguments.dropFirst().filter { $0.lowercased().hasSuffix(".apk") }
            .forEach { install(apk: URL(fileURLWithPath: $0)) }

        // The first time, show where Inquiline is, as it has no window.
        // A run loop timer, not the main queue: the open menu would hold the queue up.
        if library.apps.isEmpty {
            statusItem.button?.perform(#selector(NSButton.performClick(_:)), with: nil, afterDelay: 0.5)
        }
        // Android's widgets on the desktop, as they were (DesktopWidgets).
        DesktopWidgets.shared.start()
        PhoneRemoteDoor.shared.start()
        if #available(macOS 14.2, *) { EngineAudio.shared.start() }
        startAndroidInBackground()
    }

    /// With Open at Login on, Inquiline starts Android in the background, which then rests: as
    /// a phone's, its notifications come as soon as the Mac is on, without opening an app.
    private func startAndroidInBackground() {
        guard SMAppService.mainApp.status == .enabled, !library.apps.isEmpty,
              !AndroidRuntime.shared.isRunning else { return }
        run("Starting Android…") { try self.prepareAndroid() }
    }

    /// A downloaded Mac app belongs in the Applications folder; one opened from elsewhere, as
    /// Downloads or its disk image, offers to move itself there once, as many Mac apps do.
    /// Returns whether it's moving, and so about to start again from there.
    private func offerToMoveToApplications() -> Bool {
        let here = Bundle.main.bundleURL
        let key = "DontMoveToApplications"
        guard AndroidRuntime.testHome == nil, !here.path.hasPrefix("/Applications/"),
              !UserDefaults.standard.bool(forKey: key),
              FileManager.default.isWritableFile(atPath: "/Applications")
        else { return false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Move Inquiline to the Applications folder?"
        alert.informativeText = "Inquiline belongs there, next to the apps it adds."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Don't Move")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't ask again"
        let response = alert.runModal()
        if alert.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: key) }
        guard response == .alertFirstButtonReturn else { return false }

        let files = FileManager.default
        let destination = URL(fileURLWithPath: "/Applications/Inquiline.app")
        do {
            if files.fileExists(atPath: destination.path) { try files.trashItem(at: destination, resultingItemURL: nil) }
            try files.copyItem(at: here, to: destination)
        } catch {
            showError("Couldn't move Inquiline", error)
            return false
        }
        // The copy it started from goes to the Trash, unless macOS ran it from a hidden,
        // read-only place (App Translocation, or the disk image), where it stays.
        if files.isDeletableFile(atPath: here.path) { try? files.trashItem(at: here, resultingItemURL: nil) }
        // Started again only once this one has quit: two at once would close the new one.
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", destination.path]
        try? relaunch.run()
        exit(0)
    }

    /// APK files, and inquiline://start from an app that needs Android.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let running, let app = running.bundleURL {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: configuration)
            return
        }
        for url in urls {
            if url.scheme == "inquiline", url.host == "open",
               let package = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "package" })?.value {
                reopenUpdated(package: package)
            } else if url.scheme == "inquiline", url.host == "files" {
                // An app's own files, asked for from its window.
                let package = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "package" })?.value
                AndroidFiles.show(package: package)
            } else if url.scheme == "inquiline", url.host == "widget" {
                // An app's settings add or remove one of its widgets on the desktop.
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
                if let key = item("remove") {
                    DesktopWidgets.shared.remove(key: key)
                } else if let provider = item("add"), let package = item("package") {
                    run("Starting Android…") { try self.prepareAndroid() }
                    DesktopWidgets.shared.add(package: package, provider: provider)
                }
            } else if url.scheme == "inquiline" {
                run("Starting Android…") { try self.prepareAndroid() }
            } else {
                install(apk: url)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard running == nil else { return }
        AppLog.write("Quitting")
        runningApps.forEach { $0.terminate() }
        AndroidRuntime.shared.shutdown()
    }

    // MARK: - Menu bar

    private var pulse: Timer?

    /// Inquiline's icon; while it's at work its dot breathes, as Time Machine's icon turns
    /// while it backs up. With Reduce Motion on, the dot stays half lit instead.
    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        button.toolTip = status ?? "Inquiline"
        pulse?.invalidate()
        pulse = nil
        guard status != nil else {
            button.image = Self.menuBarIcon(dot: 1)
            return
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            button.image = Self.menuBarIcon(dot: 0.5)
            return
        }
        let start = Date()
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak button] _ in
            let phase = Date().timeIntervalSince(start) * 2 * .pi / 1.6
            button?.image = Self.menuBarIcon(dot: 0.6 + 0.4 * cos(phase))
        }
        // Common modes: it keeps breathing while the menu is open.
        RunLoop.main.add(timer, forMode: .common)
        pulse = timer
    }

    /// Resources/Logo/MenuBarIcon.svg, drawn at the screen's scale: on a 1 pt unit, the dot
    /// and bars 2 units wide and 1 apart, the bars 12 and 8 long. A template image, so only
    /// its alpha counts and it takes the menu bar's color.
    private static func menuBarIcon(dot: CGFloat) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            for (from, to) in [(NSPoint(x: 5, y: 6), NSPoint(x: 5, y: 16)), (NSPoint(x: 8, y: 3), NSPoint(x: 14, y: 3))] {
                let bar = NSBezierPath()
                bar.move(to: from)
                bar.line(to: to)
                bar.lineWidth = 2
                bar.lineCapStyle = .round
                bar.stroke()
            }
            NSColor.black.withAlphaComponent(dot).set()
            NSBezierPath(ovalIn: NSRect(x: 4, y: 2, width: 2, height: 2)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Inquiline"
        return image
    }

    /// "Version 0.1.11", and for a build that isn't a release, which branch it came from.
    private static let versionLine: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = "Version " + (info["CFBundleShortVersionString"] as? String ?? "?")
        guard let branch = info["InquilineTestBuild"] as? String else { return version }
        return version + " · test (\(branch))"
    }()

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = status ?? (!AndroidRuntime.shared.isRunning ? "Android is stopped"
            : AndroidRuntime.isFrozen() ? "Android is resting" : "Android is running")
        menu.addItem(withTitle: state, action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: "Add APK…", action: #selector(addAPK(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: hasGooglePlay ? "Remove Google Play…" : "Install Google Play…",
                     action: #selector(changeGooglePlay(_:)), keyEquivalent: "").target = self
        if hasGooglePlay {
            menu.addItem(withTitle: "Register with Google…", action: #selector(registerWithGoogle(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Show Files in Finder", action: #selector(showFiles(_:)), keyEquivalent: "").target = self
        let dock = menu.addItem(withTitle: "Show Android Apps in Dock", action: #selector(toggleAndroidDock(_:)), keyEquivalent: "")
        dock.target = self
        dock.state = AndroidDock.isShown ? .on : .off
        // For those who know to look, as the Mac's own menus keep their extra items: shown when
        // Option is held as the menu opens. What most people would change there follows the Mac.
        if NSEvent.modifierFlags.contains(.option) {
            menu.addItem(withTitle: "Android Settings", action: #selector(openAndroidSettings(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleOpenAtLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(withTitle: "Report a Problem…", action: #selector(reportProblem(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Uninstall Inquiline…", action: #selector(confirmUninstall(_:)), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: Self.versionLine, action: nil, keyEquivalent: "").isEnabled = false
        if updater != nil {
            menu.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates(_:)), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "Sponsor Inquiline…", action: #selector(sponsor(_:)), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Quit Inquiline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
    }

    /// The author's GitHub Sponsors page, in the browser.
    @objc private func sponsor(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/sponsors/mehmedian")!)
    }

    @objc private func reportProblem(_ sender: Any?) {
        guard let note = askToSend(title: "Report a Problem",
                                   text: "Say what happened, then Send. " + Self.whatIsSent) else { return }
        sendReport(note: note, kind: "report")
    }

    private static let whatIsSent = "Inquiline sends its and Android's logs, crash reports and your Mac's model to Inquiline's "
        + "developer. Your name, e-mail addresses, web addresses and numbers that could identify you are left out first. "
        + "Reports are deleted after 30 days."

    /// Asks with a box for what happened; nil if the user doesn't send.
    private func askToSend(title: String, text: String, cancel: String = "Cancel") -> String? {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 90)
        scroll.borderType = .bezelBorder
        let box = scroll.documentView as! NSTextView
        box.font = .systemFont(ofSize: NSFont.systemFontSize)
        box.isRichText = false
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: cancel)
        alert.window.initialFirstResponder = box
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return box.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sendReport(note: String, kind: String) {
        var zip: URL?
        var code: String?
        run("Sending a report…", { [note] in
            zip = try ProblemReport.make(note: note)
            do {
                code = try ProblemReport.send(zip!, note: note, kind: kind)
                try? FileManager.default.removeItem(at: zip!)
            } catch {
                AppLog.write("The report couldn't be sent: \(error.localizedDescription)")
            }
        }, failure: "Couldn't make the report",
            progress: "Inquiline's and Android's logs go into one file, with your name and other personal details taken out, and are sent. This takes about half a minute.") { [self] in
            if let code { reportSent(code) } else if let zip { reportReady(zip) }
        }
    }

    private func reportSent(_ code: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Thank you, your report is sent"
        alert.informativeText = "Its code is \(code). If you write about the problem on GitHub or Reddit, add the code, so it can be found."
        alert.runModal()
    }

    /// When sending fails: the zip in Finder and the GitHub form to drag it into.
    private func reportReady(_ zip: URL) {
        NSApp.activate(ignoringOtherApps: true)
        NSWorkspace.shared.activateFileViewerSelecting([zip])
        let alert = NSAlert()
        alert.messageText = "The report couldn't be sent"
        alert.informativeText = "Finder shows it: a zip with the logs of Inquiline and Android, crash reports and your Mac's model. "
            + "Your name, e-mail addresses, web addresses and numbers that could identify you are left out. "
            + "In the form that opens, say what happened, then drag the zip into it.\n\n"
            + "The form is on GitHub, so it needs a GitHub account."
        alert.addButton(withTitle: "Open Form")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(ProblemReport.formURL()) }
    }

    // MARK: - Crashes

    private static let crashesAskedKey = "CrashesAskedUntil"
    private var crashWatch: DispatchSourceFileSystemObject?
    private var askingAboutCrash = false

    /// As a Mac asks to send a crash report to Apple: when Inquiline, its engine or one of its
    /// apps crashed (macOS wrote a crash report for it), Inquiline asks once whether to send a
    /// report. macOS's crash reports folder is watched while Inquiline runs; a crash of
    /// Inquiline itself is found when it starts again.
    private func watchForCrashes() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.crashesAskedKey) == nil { defaults.set(Date(), forKey: Self.crashesAskedKey) }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let fd = open(folder.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
            source.setEventHandler { [weak self] in self?.askAboutCrashes() }
            source.setCancelHandler { close(fd) }
            source.resume()
            crashWatch = source
        }
        askAboutCrashes()
    }

    private func askAboutCrashes() {
        guard !askingAboutCrash, let since = UserDefaults.standard.object(forKey: Self.crashesAskedKey) as? Date else { return }
        let crashes = ProblemReport.crashReports(since: since)
        guard !crashes.isEmpty else { return }
        UserDefaults.standard.set(Date(), forKey: Self.crashesAskedKey)
        askingAboutCrash = true
        defer { askingAboutCrash = false }
        guard let note = askToSend(title: "Inquiline or one of its apps closed unexpectedly",
                                   text: "Send a report, so it can be fixed? You can say what you were doing. " + Self.whatIsSent,
                                   cancel: "Don't Send") else { return }
        sendReport(note: note, kind: "crash")
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        updater?.checkForUpdates(sender)
    }

    /// A menu bar app has no Dock icon to badge, so Sparkle shows a found update's window
    /// in front instead of a reminder.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if handleShowingUpdate { NSApp.activate(ignoringOtherApps: true) }
    }

    @objc private func addAPK(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ApkBundle.contentTypes
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        if panel.runModal() == .OK {
            panel.urls.forEach { install(apk: $0) }
        }
    }

    /// All the Android apps as one stack in the Dock, or not.
    @objc private func toggleAndroidDock(_ sender: Any?) {
        AndroidDock.show(!AndroidDock.isShown)
    }

    @objc private func showFiles(_ sender: Any?) {
        AndroidFiles.show()
    }

    /// Android's Settings in a window of its own, with Android's icon once Android can give it.
    /// Google lists a device it hasn't certified once its owner enters the device's Google
    /// Services Framework ID on Google's page. Inquiline reads the ID for them, so no Terminal.
    @objc private func registerWithGoogle(_ sender: Any?) {
        var id: String?
        run("Reading this device's ID for Google…", {
            try self.prepareAndroid()
            id = AndroidRuntime.shared.googleServicesID()
        }, failure: "Could Not Read the Device ID") {
            let alert = NSAlert()
            let page = URL(string: "https://www.google.com/android/uncertified")!
            guard let id else {
                alert.messageText = "Sign In to Play Store First"
                alert.informativeText = "Android gets its ID for Google when you first sign in to Play Store. Open Play Store, sign in, then choose Register with Google… again."
                alert.runModal()
                return
            }
            alert.messageText = "Register This Device with Google"
            alert.informativeText = "If Play Store says this device isn't Play Protect certified, enter this number on Google's registration page, signed in with the same Google account:\n\n\(id)\n\nGoogle can take from a few minutes to a few hours. Then quit and reopen Play Store."
            alert.addButton(withTitle: "Copy Number and Open Page")
            alert.addButton(withTitle: "Close")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(id, forType: .string)
            NSWorkspace.shared.open(page)
        }
    }

    @objc private func openAndroidSettings(_ sender: Any?) {
        launchQueue.async {
            let icon = AndroidRuntime.shared.isRunning
                ? AndroidRuntime.shared.iconPNG(package: AppShortcuts.settingsPackage).flatMap(NSImage.init(data:)) : nil
            AppShortcuts.settingsApp(icon: icon) { bundle in
                guard let bundle else { return }
                NSWorkspace.shared.openApplication(at: bundle, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    @objc private func toggleOpenAtLogin(_ sender: Any?) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            showError("Couldn't change Open at Login", error)
        }
    }

    // MARK: - Work

    /// Runs Android work in order, showing `message` in the menu bar meanwhile.
    private var progress: ProgressWindow?

    /// Runs Android work in order, showing `message` in the menu bar meanwhile, and for work
    /// that takes minutes, in a progress window with `detail`. `done` follows success.
    /// The log leaves out `hiding`, such as the name of the user's file.
    private func run(_ message: String, hiding: [String] = [], _ work: @escaping () throws -> Void, failure title: String? = nil,
                     progress detail: String? = nil, done: (() -> Void)? = nil) {
        func logged(_ text: String) -> String { hiding.reduce(text) { $0.replacingOccurrences(of: $1, with: "<file>") } }
        AppLog.write(logged(message))
        let start = Date()
        busy += 1
        if let detail {
            progress?.close()
            progress = ProgressWindow(detail: detail)
        }
        status = message
        launchQueue.async { [self] in
            // Like someone using the phone: its screen is on while Inquiline works in it.
            AndroidRuntime.wake()
            AndroidRuntime.shared.holdScreen("work", true)
            var failed: Error?
            do { try work() } catch { failed = error }
            let seconds = Int(Date().timeIntervalSince(start))
            if let failed {
                AppLog.write(logged("Failed after \(seconds) s: \(message) \(failed.localizedDescription)"))
            } else {
                AppLog.write(logged("Done in \(seconds) s: \(message)"))
            }
            DispatchQueue.main.async { [self] in
                busy -= 1
                if busy == 0 {
                    status = nil
                    // Its screen goes off, and Android sleeps when nothing holds it awake.
                    launchQueue.async { AndroidRuntime.shared.holdScreen("work", false) }
                }
                if detail != nil {
                    progress?.close()
                    progress = nil
                }
                if let failed {
                    showError(title ?? "Couldn't start Android", failed)
                } else {
                    done?()
                }
            }
        }
    }

    private func setStatus(_ message: String) {
        DispatchQueue.main.async { self.status = message }
    }

    /// Boots Android, then brings the library in line with what it has installed.
    private func prepareAndroid() throws {
        try AndroidRuntime.shared.ensureReady { self.setStatus($0) }
        try syncLibrary()
    }

    private func install(apk: URL) {
        let name = apk.lastPathComponent
        run("Installing \(name)…", hiding: [name], { [self] in
            let runtime = AndroidRuntime.shared
            try prepareAndroid()
            setStatus("Opening \(name)…")
            let bundle = try ApkBundle(file: apk)
            defer { bundle.remove() }
            for app in bundle.apps {
                setStatus("Installing \(name)…")
                try runtime.install(app)
                let manifest = app.manifest
                let package = manifest.package
                AppLog.write("Installed \(package)\(app.apks.count > 1 ? " from \(app.apks.count) parts" : "")\(app.obbs.isEmpty ? "" : " with its game data")")
                // The launcher caches a new app's icon and name shortly after installation.
                var icon = runtime.iconPNG(package: package)
                var label = runtime.label(package: package)
                for _ in 0..<10 where icon == nil || label == nil {
                    Thread.sleep(forTimeInterval: 0.5)
                    icon = runtime.iconPNG(package: package)
                    label = runtime.label(package: package)
                }
                let info = ApkInfo(package: package, label: label ?? package, orientation: manifest.orientation,
                                   isGame: runtime.isGame(package: package, manifest: manifest))
                DispatchQueue.main.sync {
                    library.add(info)
                    if let icon { library.setIcon(icon, package: package) }
                    // As after any install, the new app is shown where it now is.
                    updateShortcuts { locations in
                        if let app = locations[package] { NSWorkspace.shared.activateFileViewerSelecting([app]) }
                    }
                }
            }
        }, failure: "Couldn't add \(name)",
           progress: "Android installs the app. A big game takes a minute or more; it then appears in Inquiline Apps.")
    }

    private func syncLibrary() throws {
        let runtime = AndroidRuntime.shared
        let installed = try runtime.installedPackages()
        let known = DispatchQueue.main.sync { library.apps }
        let missingIcons = DispatchQueue.main.sync { installed.filter { !library.hasIcon(package: $0) } }

        // Apps installed inside Android, from the Play Store for instance, start the way
        // their manifest says, as on a phone.
        // A name still missing means the launcher hadn't read the app yet when it was last looked at.
        let added = installed.filter { package in
            !known.contains { $0.package == package && $0.orientation != nil && $0.label != package && $0.isGame != nil }
        }.map { package in
            let manifest = runtime.manifest(package: package)
            return ApkInfo(package: package, label: runtime.label(package: package) ?? package, orientation: manifest?.orientation,
                           isGame: runtime.isGame(package: package, manifest: manifest))
        }
        let icons = missingIcons.compactMap { package in runtime.iconPNG(package: package).map { (package, $0) } }
        let versions = runtime.versions()

        DispatchQueue.main.sync {
            known.filter { !installed.contains($0.package) }.forEach { library.remove(package: $0.package) }
            added.forEach { library.add($0) }
            icons.forEach { library.setIcon($0.1, package: $0.0) }
            library.setVersions(versions)
        }
        compactAfterBoot()
    }

    private var settledBoot = 0

    /// What starting Android leaves behind: gathered once each time it starts, before a game
    /// starts loading on top of it, and again once Android has settled. Runs on launchQueue.
    private func compactAfterBoot() {
        let boot = AndroidRuntime.shared.bootCount
        guard boot != settledBoot else { return }
        settledBoot = boot
        for delay in [0.0, 20.0] {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { AndroidRuntime.shared.compactMemory() }
        }
    }

    private var librarySync: DispatchWorkItem?

    /// An install sends several changes in a row, and the launcher reads the new app's name
    /// and icon shortly after, so the library is brought up to date once things have settled.
    private func packagesChanged() {
        librarySync?.cancel()
        let sync = DispatchWorkItem { [weak self] in
            self?.launchQueue.async { self?.syncUntilNamed(tries: 6) }
        }
        librarySync = sync
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: sync)
    }

    /// A busy launcher can take a while to read a new app, so this looks again until it has.
    private func syncUntilNamed(tries: Int) {
        try? syncLibrary()
        let unnamed = DispatchQueue.main.sync { library.apps.contains { $0.label == $0.package } }
        guard unnamed, tries > 1 else { return }
        launchQueue.asyncAfter(deadline: .now() + 5) { self.syncUntilNamed(tries: tries - 1) }
    }

    private func updateShortcuts(done: (([String: URL]) -> Void)? = nil) {
        // An app is only given a shortcut once its name is known.
        let apps = library.apps.filter { $0.label != $0.package }.map {
            AppShortcuts.App(package: $0.package, label: $0.label, orientation: $0.orientation ?? .both,
                             isGame: $0.isGame ?? false, icon: library.icon(package: $0.package), version: $0.version,
                             iconStamp: library.iconStamp(package: $0.package))
        }
        AppShortcuts.sync(apps, done: done)
    }

    private var reopened: [String: Date] = [:]

    /// An app that was still on an older program has quit so it can be updated: once it's
    /// gone, it's brought up to date and opened again.
    private func reopenUpdated(package: String, tries: Int = 50) {
        // An update that failed would otherwise go round in a loop.
        if tries == 50 {
            guard Date().timeIntervalSince(reopened[package] ?? .distantPast) > 30 else { return }
            reopened[package] = Date()
        }
        let identifier = Self.appPrefix + package.replacingOccurrences(of: "_", with: "-")
        guard NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty || tries == 0 else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.reopenUpdated(package: package, tries: tries - 1) }
            return
        }
        updateShortcuts { locations in
            guard let app = locations[package] else { return }
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func showError(_ title: String, _ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.runModal()
    }

    // MARK: - Android's lifetime

    /// A test copy's own only: the user's real apps run under the same identifiers.
    private var runningApps: [NSRunningApplication] {
        func real(_ path: String) -> String {
            realpath(path, nil).map { resolved in defer { free(resolved) }; return String(cString: resolved) } ?? path
        }
        let test = AndroidRuntime.testHome.map { real($0.path) + "/" }
        return NSWorkspace.shared.runningApplications.filter { app in
            guard app.bundleIdentifier?.hasPrefix(Self.appPrefix) == true else { return false }
            guard let test else { return true }
            return app.bundleURL.map { real($0.path).hasPrefix(test) } ?? false
        }
    }

    /// Waits for the closed app to end, as it still holds its memory until then.
    @objc private func appTerminated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleIdentifier?.hasPrefix(Self.appPrefix) == true else { return }
        // It may have stayed on an older program, being open when Inquiline was updated.
        updateShortcuts()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            guard runningApps.isEmpty, busy == 0, AndroidRuntime.shared.isRunning else { return }
            launchQueue.async {
                AndroidRuntime.shared.endListeningAssistant()
                AndroidRuntime.shared.releaseMemory()
                AndroidRuntime.shared.pressPowerButton()
            }
        }
    }

    /// As a phone sleeps: when no window shows Android and nothing holds it awake, Android's
    /// own sleep service decides to sleep (AndroidRuntime.onSleep), and its processors stop.
    /// Its network and its alarms wake it, as a phone's modem and alarm clock chip do.
    private func androidWantsToSleep() {
        let runtime = AndroidRuntime.shared
        // Inquiline itself at work in Android, as installing, is someone using the phone. Android's
        // disk in Finder isn't: it's there from Android's start, and Finder reaching it wakes
        // Android as any network packet does (EngineControl).
        guard busy == 0, runtime.isRunning, !AndroidRuntime.isFrozen() else { return }
        // A phone's network driver keeps it awake a moment after a packet, so the app the
        // packet is for can take it; Android here has no such driver.
        guard Date().timeIntervalSince(lastResume) > 1 else { return }
        launchQueue.async {
            guard let wakeup = runtime.freeze() else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + max(wakeup, 1)) {
                AndroidRuntime.wake()
            }
        }
    }

    private var lastResume = Date.distantPast

    /// The Mac is short of memory: as a phone's low-memory killer does, Android closes the
    /// apps no window shows and drops its caches, which go back to the Mac. It isn't shut
    /// down, which would stop its notifications.
    private lazy var memoryPressure: DispatchSourceMemoryPressure = {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, AndroidRuntime.shared.isRunning else { return }
            AppLog.write("The Mac is short of memory: Android closes its background apps")
            launchQueue.async {
                AndroidRuntime.wake()
                AndroidRuntime.shared.releaseMemory()
            }
        }
        return source
    }()

    // MARK: - Removing apps

    /// Moving an app to the Trash removes it as on a Mac. Its data stays inside Android,
    /// so adding it again brings back its saves.
    /// Moving an app to the Trash removes it with everything it kept, inside Android and on the
    /// Mac, as deleting an app on a phone does.
    private func removedFromApplications(_ package: String) {
        guard let app = library.app(package: package) else { return }
        AppShortcuts.forget(package: package)
        guard package != AndroidRuntime.playStorePackage else {
            changeGooglePlay(message: "Removing Google Play…",
                             detail: "Android starts again without Google's apps. This takes a minute or two.") { status in
                try AndroidRuntime.shared.removeGooglePlay(status: status)
            }
            return
        }
        run("Removing \(app.label)…", { [self] in
            try AndroidRuntime.shared.ensureReady { self.setStatus($0) }
            try AndroidRuntime.shared.uninstall(package: package)
            DispatchQueue.main.sync { library.remove(package: package) }
        }, failure: "Couldn't remove \(app.label)")
    }

    // MARK: - Removing Inquiline

    private var selfWatch: DispatchSourceFileSystemObject?
    private var selfBookmark: Data?

    /// Moving Inquiline to the Trash removes all it made, as uninstalling does on a phone: the
    /// apps added with it and their shortcuts, Android and everything in it, its settings,
    /// caches and logs. Inquiline sees it while it runs, which it does in the menu bar.
    private func watchForRemoval() {
        selfBookmark = try? Bundle.main.bundleURL.bookmarkData()
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.checkRemoved() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        selfWatch = source
    }

    private func checkRemoved() {
        guard let selfBookmark else { return }
        var stale = false
        let now = try? URL(resolvingBookmarkData: selfBookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        guard now == nil || now!.path.contains("/.Trash/") else { return }
        // Another copy of Inquiline, as when a downloaded one was moved to Applications, keeps
        // everything.
        let others = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { !$0.path.contains("/.Trash/") && $0.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL }
        // A test copy only removes its own folder, so other copies don't matter to it.
        guard others.isEmpty || AndroidRuntime.testHome != nil else { return }
        removeEverything()
    }

    /// The same as moving Inquiline to the Trash while it runs, for those who'd look in its menu.
    @objc private func confirmUninstall(_ sender: Any?) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Uninstall Inquiline?"
        alert.informativeText = "Inquiline goes to the Trash, and every Android app you added goes with it, along with "
            + "their data, Android itself, and Inquiline's settings, caches and logs. This can't be undone. "
            + "Your files in the \(AndroidFiles.folder.lastPathComponent) folder stay."
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        selfWatch?.cancel()
        // A test copy keeps its app, as it only removes its own folder.
        if AndroidRuntime.testHome == nil {
            try? FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
        }
        removeEverything()
    }

    private func removeEverything() {
        selfWatch?.cancel()
        AppLog.write("Inquiline was moved to the Trash: removing everything it made")
        runningApps.forEach { $0.forceTerminate() }
        AndroidRuntime.shared.shutdown()
        AppShortcuts.removeAll()
        let files = FileManager.default
        if let test = AndroidRuntime.testHome {
            // A test copy only ever touches its own folder.
            try? files.removeItem(at: test)
        } else {
            try? SMAppService.mainApp.unregister()
            let home = files.homeDirectoryForCurrentUser
            let library = home.appendingPathComponent("Library")
            // Android's shared storage stays: what's in it is the user's, as a phone's photos
            // outlive its apps (AndroidFiles).
            var gone = [AndroidRuntime.shared.home, library.appendingPathComponent("Logs/Inquiline")]
            let prefix = "io.github.inquiline-app."
            let cache = URL(fileURLWithPath: NSTemporaryDirectory()).deletingLastPathComponent().appendingPathComponent("C")
            for folder in ["Caches", "HTTPStorages", "Saved Application State", "Preferences", "WebKit"].map({ library.appendingPathComponent($0) }) + [cache] {
                for name in (try? files.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(prefix) {
                    gone.append(folder.appendingPathComponent(name))
                }
            }
            gone.forEach { try? files.removeItem(at: $0) }
            // macOS keeps preferences in memory too.
            for name in (try? files.contentsOfDirectory(atPath: library.appendingPathComponent("Preferences").path)) ?? [] where name.hasPrefix(prefix) {
                CFPreferencesSynchronize(name.replacingOccurrences(of: ".plist", with: "") as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "")
        }
        exit(0)
    }

    // MARK: - Google Play

    private var hasGooglePlay: Bool {
        library.apps.contains { $0.package == AndroidRuntime.playStorePackage }
    }

    @objc private func changeGooglePlay(_ sender: Any?) {
        if hasGooglePlay {
            confirmRemoveGooglePlay()
        } else {
            promptInstallGooglePlay()
        }
    }

    private func promptInstallGooglePlay() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Install Google Play"
        alert.informativeText = """
        Download MindTheGapps for Android 15 arm64, then choose its zip.

        If Safari opened the zip for you, the zip is in the Trash: Control-click it there and choose Put Back.
        """
        alert.addButton(withTitle: "Choose Zip…")
        alert.addButton(withTitle: "Open Download Page")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.zip]
            panel.prompt = "Install"
            panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            guard panel.runModal() == .OK, let zip = panel.url else { return }
            changeGooglePlay(message: "Installing Google Play…",
                             detail: "Google's apps are added to Android, which then starts again. This takes a few minutes.",
                             done: { [self] in googlePlayReady() }) { status in
                try AndroidRuntime.shared.installGooglePlay(zip: zip, status: status)
            }
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(URL(string: "https://github.com/MindTheGapps/15.0.0-arm64/releases/latest")!)
        default:
            break
        }
    }

    private func confirmRemoveGooglePlay() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove Google Play?"
        alert.informativeText = "Android will restart. Apps installed from Google Play stay, but those that need Google may stop working."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        changeGooglePlay(message: "Removing Google Play…",
                         detail: "Android starts again without Google's apps. This takes a minute or two.") { status in
            try AndroidRuntime.shared.removeGooglePlay(status: status)
        }
    }

    /// Android restarts for this, so the apps that are open close first.
    private func changeGooglePlay(message: String, detail: String, done: (() -> Void)? = nil,
                                  _ work: @escaping (@escaping (String) -> Void) throws -> Void) {
        runningApps.forEach { $0.terminate() }
        run(message, { [self] in
            try prepareAndroid()
            setStatus(message)
            try work { self.setStatus($0) }
            try prepareAndroid()
        }, failure: "Couldn't change Google Play", progress: detail, done: done)
    }

    private func googlePlayReady() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Google Play is ready"
        alert.informativeText = "Open the Play Store and sign in with your Google account. Apps you get there appear in Inquiline Apps."
        alert.addButton(withTitle: "Open Play Store")
        alert.addButton(withTitle: "OK")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        updateShortcuts { locations in
            guard let store = locations[AndroidRuntime.playStorePackage] else { return }
            NSWorkspace.shared.openApplication(at: store, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}
