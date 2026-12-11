import AppKit
import CryptoKit

/// Each Android app is a Mac app in the Applications folder, found in Finder, Spotlight and
/// Launchpad. It runs a copy of this program, which opens that one Android app in its own
/// window (see AppProcess), and moving it to the Trash removes the app.
enum AppShortcuts {
    struct App {
        let package: String
        let label: String
        let orientation: AppOrientation
        let isGame: Bool
        let icon: NSImage
        /// The app's own version, shown in Finder's Get Info as a Mac app's is.
        var version: String?
        /// Says which icon `icon` is, as Launcher3's icon cache keeps a version with each icon:
        /// while it's the one the app already has, its icon isn't drawn again. Nil draws it.
        var iconStamp: String? = nil
    }

    static let packageKey = "InquilinePackage"
    private static let iconStampKey = "InquilineIconStamp"
    static let mainIdentifier = "io.github.inquiline-app.Inquiline"

    /// Which program an app was made from. Its copy can't be compared byte for byte, as each
    /// app is signed on its own.
    private static let programKey = "InquilineProgram"

    /// A fingerprint of Inquiline's program and the server files apps take from it.
    static func programFingerprint(of bundle: Bundle) -> String? {
        guard let program = bundle.executableURL,
              let server = bundle.url(forResource: "scrcpy-server", withExtension: nil),
              let frames = bundle.url(forResource: "libinquiline-frames", withExtension: "so")
        else { return nil }
        var hash = SHA256()
        for file in [program, server, frames] {
            guard let data = try? Data(contentsOf: file) else { return nil }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Inquiline was updated while this app wasn't open, so it still has the old program.
    /// It's brought up to date on its next launch, as Inquiline does once it quits.
    static func isOutdated() -> Bool {
        guard let mainURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: mainIdentifier),
              let main = Bundle(url: mainURL),
              let current = programFingerprint(of: main)
        else { return false }
        return Bundle.main.infoDictionary?[programKey] as? String != current
    }
    static let orientationKey = "InquilineOrientation"
    static let homeKey = "InquilineHome"
    /// Where apps go: a folder named Inquiline Apps in the Applications folder, as the Mac keeps its
    /// Utilities, so Spotlight and Launchpad list them with the rest and the Dock can show them
    /// as one stack (AndroidDock). An account that can't write there gets a folder in its own
    /// Applications folder.
    static let folder: URL = AndroidRuntime.testHome?.appendingPathComponent("Apps")
        ?? (FileManager.default.isWritableFile(atPath: "/Applications") ? URL(fileURLWithPath: "/Applications/Inquiline Apps") : ownFolder)
    /// Where apps were before they had a folder of their own.
    private static let oldFolder = URL(fileURLWithPath: "/Applications")
    private static let ownFolder = AndroidRuntime.testHome?.appendingPathComponent("Apps")
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Inquiline Apps")
    /// Called on a background queue with the package of an app the user moved to the Trash.
    static var onRemoved: ((String) -> Void)?

    /// Each sync draws every app's icon anew: what a block makes is let go when the block ends, as
    /// a GCD queue otherwise keeps it until its thread retires, and the icons of many syncs in a
    /// row, as when Google Play updates apps, held gigabytes.
    private static let queue = DispatchQueue(label: "inquiline.shortcuts", autoreleaseFrequency: .workItem)
    /// Where each app is, by package, as bookmarks: like Finder's aliases they follow an app the
    /// user moves, so it can live in any folder they like.
    /// A test copy (INQUILINE_HOME) keeps its own, as it shares Inquiline's settings.
    private static let placesKey = "AppPlaces" + (AndroidRuntime.testHome.map { " " + $0.path } ?? "")
    private static var places: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: placesKey) as? [String: Data] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: placesKey) }
    }
    private static var watches: [DispatchSourceFileSystemObject] = []

    /// Brings the apps in line with the library: one app per Android app, with its name and
    /// icon, where it is or else in `folder`. Only Inquiline's own apps are ever touched.
    /// `done` is called on the main thread with where each one is.
    static func sync(_ apps: [App], done: (([String: URL]) -> Void)? = nil) {
        guard let fingerprint = programFingerprint(of: Bundle.main),
              let program = Bundle.main.executableURL,
              let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil),
              let frames = Bundle.main.url(forResource: "libinquiline-frames", withExtension: "so")
        else { return }
        queue.async {
            let files = FileManager.default
            try? files.createDirectory(at: folder, withIntermediateDirectories: true)
            var found = locate()
            var wanted = Dictionary(apps.map { ($0.package, $0) }, uniquingKeysWith: { first, _ in first })
            // One moved to the Trash, or deleted, while Inquiline wasn't running is removed, not
            // made again: Inquiline only watches while it runs.
            let trashed = places.keys.filter { wanted[$0] != nil && found[$0] == nil && isGone($0) }
            trashed.forEach { wanted[$0] = nil }
            // An app Android no longer has goes, wherever it is.
            for (package, bundle) in found where wanted[package] == nil {
                try? files.removeItem(at: bundle)
                found[package] = nil
            }
            var locations: [String: URL] = [:]
            var kept: [String: Data] = [:]
            var moves: [URL: URL] = [:]
            for (package, app) in wanted { autoreleasepool {
                var bundle = found[package] ?? place(for: app, in: folder)
                // One left in Inquiline's own folder, or where apps were before, moves to theirs
                // once it can; one the user put elsewhere stays.
                let parent = bundle.deletingLastPathComponent().standardizedFileURL.path
                if found[package] != nil, folder != ownFolder,
                   parent == ownFolder.standardizedFileURL.path || parent == oldFolder.path {
                    let moved = place(for: app, in: folder)
                    if (try? files.moveItem(at: bundle, to: moved)) != nil {
                        moves[bundle] = moved
                        bundle = moved
                    }
                }
                // A renamed app takes its new name where it is.
                let named = place(for: app, in: bundle.deletingLastPathComponent())
                if named != bundle, files.fileExists(atPath: bundle.path), (try? files.moveItem(at: bundle, to: named)) != nil {
                    bundle = named
                }
                if write(app, to: bundle, program: program, server: server, frames: frames, fingerprint: fingerprint) {
                    // Its name without ".app", as Finder and the Dock show an installed app's.
                    var values = URLResourceValues()
                    values.hasHiddenExtension = true
                    var shown = bundle
                    try? shown.setResourceValues(values)
                    locations[package] = bundle
                    kept[package] = try? bundle.bookmarkData()
                }
            } }
            places = kept
            trashed.forEach { onRemoved?($0) }
            // Inquiline's own folder goes once it has no apps left; Finder's files in it don't count.
            if folder != ownFolder,
               let left = try? files.contentsOfDirectory(atPath: ownFolder.path),
               left.allSatisfy({ $0.hasPrefix(".") || $0 == "Icon\r" }) {
                try? files.removeItem(at: ownFolder)
            }
            watchPlaces(locations.values)
            // The Dock knows its apps by where they are: those kept there go on with them.
            if !moves.isEmpty { AndroidDock.follow(moves) }
            if let done { DispatchQueue.main.async { done(locations) } }
        }
    }

    /// Android's own Settings, which Inquiline's menu opens in a window of its own, as any app's.
    /// It isn't an app the user added, so it's kept in Inquiline's folder, not the Applications
    /// folder: Launchpad doesn't list it, and the Dock shows it only while it's open, as System
    /// Settings.
    static let settingsPackage = "com.android.settings"

    /// Makes or brings up to date Android Settings' app; `done` gets where it is, on the main thread.
    /// Without an icon the one it has stays.
    static func settingsApp(icon: NSImage?, done: @escaping (URL?) -> Void) {
        guard let fingerprint = programFingerprint(of: Bundle.main),
              let program = Bundle.main.executableURL,
              let server = Bundle.main.url(forResource: "scrcpy-server", withExtension: nil),
              let frames = Bundle.main.url(forResource: "libinquiline-frames", withExtension: "so")
        else { return done(nil) }
        queue.async {
            let bundle = AndroidRuntime.shared.home.appendingPathComponent("Android Settings.app")
            let existing = FileManager.default.fileExists(atPath: bundle.path)
            guard let icon = icon ?? (existing ? nil : NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: nil))
            else { return DispatchQueue.main.async { done(bundle) } }
            let app = App(package: settingsPackage, label: "Android Settings", orientation: .both, isGame: false, icon: icon)
            let written = write(app, to: bundle, program: program, server: server, frames: frames, fingerprint: fingerprint)
            DispatchQueue.main.async { done(written ? bundle : nil) }
        }
    }

    /// Its settings on the Mac, kept by the app's own copy of the program: window, sound,
    /// resolution. Gone with the app.
    static func forget(package: String) {
        // A test copy's apps share these names with the real ones.
        guard AndroidRuntime.testHome == nil else { return }
        let domain = "io.github.inquiline-app.app.\(package)"
        UserDefaults.standard.removePersistentDomain(forName: domain)
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        for path in ["Preferences/\(domain).plist", "Saved Application State/\(domain).savedState", "Caches/\(domain)"] {
            try? FileManager.default.removeItem(at: library.appendingPathComponent(path))
        }
    }

    /// Every app Inquiline made, wherever the user put it, and its own folder: as Inquiline goes.
    static func removeAll() {
        queue.sync {
            watches.forEach { $0.cancel() }
            watches = []
            let files = FileManager.default
            // Those it knows, and any it made whose bookmark was lost, as after a reset, in an
            // Applications folder wherever the user put them: Spotlight knows them by identifier.
            // A test copy (INQUILINE_HOME) only ever removes its own: Spotlight would find the
            // user's real apps too.
            let bundles = AndroidRuntime.testHome == nil
                ? Array(Set(locate().values.map(\.standardizedFileURL) + spotlightApps()))
                : ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []).filter { package(of: $0) != nil }
            for bundle in bundles { try? files.removeItem(at: bundle) }
            // A folder of the user's that only held them goes with them.
            let roots = Set(["/Applications", files.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path])
            for parent in Set(bundles.map { $0.deletingLastPathComponent() }) where !roots.contains(parent.path) {
                let left = (try? files.contentsOfDirectory(atPath: parent.path)) ?? []
                if left.allSatisfy({ $0.hasPrefix(".") || $0 == "Icon\r" }) { try? files.removeItem(at: parent) }
            }
            // The apps' folders go once only Finder's own files are left: anything the user put
            // there stays, with its folder.
            let folders = Array(Set([folder, ownFolder]))
            for directory in folders {
                let left = (try? files.contentsOfDirectory(atPath: directory.path)) ?? []
                if left.allSatisfy({ $0.hasPrefix(".") || $0 == "Icon\r" }) { try? files.removeItem(at: directory) }
            }
            // Nor do they stay in the Dock, as question marks.
            // Inquiline's own icon too, kept there by the user.
            AndroidDock.forget(bundles + folders + (AndroidRuntime.testHome == nil ? [Bundle.main.bundleURL] : []))
            places = [:]
        }
    }

    /// The apps Inquiline made, by their identifier, in the Applications folders.
    private static func spotlightApps() -> [URL] {
        let find = Process()
        find.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        find.arguments = ["kMDItemCFBundleIdentifier == \"io.github.inquiline-app.app.*\""]
        let output = Pipe()
        find.standardOutput = output
        find.standardError = FileHandle.nullDevice
        guard (try? find.run()) != nil else { return [] }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        find.waitUntilExit()
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/"
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
            .filter { ($0.path.hasPrefix("/Applications/") || $0.path.hasPrefix(home)) && package(of: $0) != nil }
            .map(\.standardizedFileURL)
    }

    /// The package of an app Inquiline made, or nil for any other.
    private static func package(of bundle: URL) -> String? {
        NSDictionary(contentsOf: bundle.appendingPathComponent("Contents/Info.plist"))?[packageKey] as? String
    }

    /// Where Inquiline's apps are now: where their bookmarks lead, and any in the folders they
    /// go in, as apps from before the bookmarks were kept.
    /// The Mac app of an Android app, wherever the user keeps it.
    static func bundle(of package: String) -> URL? {
        queue.sync { locate()[package] }
    }

    private static func locate() -> [String: URL] {
        var found: [String: URL] = [:]
        for (package, data) in places {
            var stale = false
            if let bundle = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale),
               !bundle.path.contains("/.Trash/"), self.package(of: bundle) == package {
                found[package] = bundle
            }
        }
        // Where apps were before too, so one whose bookmark is lost moves rather than being made twice.
        // A test copy's are only in its own folder.
        for directory in AndroidRuntime.testHome == nil ? Set([folder, ownFolder, oldFolder]) : [folder] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(".app") {
                let bundle = directory.appendingPathComponent(name)
                if let package = package(of: bundle), found[package] == nil { found[package] = bundle }
            }
        }
        return found
    }

    /// The app's name in `directory`, never another app's: one of the same name that isn't
    /// Inquiline's, such as a Mac version of the game, keeps its place.
    private static func place(for app: App, in directory: URL) -> URL {
        let name = app.label.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        for candidate in [name, "\(name) (Android)"] {
            let bundle = directory.appendingPathComponent(candidate + ".app")
            let owner = package(of: bundle)
            if !FileManager.default.fileExists(atPath: bundle.path) || owner == app.package { return bundle }
        }
        return directory.appendingPathComponent("\(name) (\(app.package)).app")
    }

    /// As on a Mac, an app the user moves to the Trash is one they want gone; moving it
    /// anywhere else isn't. The folders the apps are in are watched for that.
    private static func watchPlaces(_ bundles: Dictionary<String, URL>.Values) {
        watches.forEach { $0.cancel() }
        watches = []
        for directory in Set(bundles.map { $0.deletingLastPathComponent() } + [folder]) {
            let descriptor = open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write], queue: queue)
            // Replacing an app, as an update does, takes it away for an instant, so this looks later.
            source.setEventHandler { queue.asyncAfter(deadline: .now() + 2) { checkRemoved() } }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            watches.append(source)
        }
    }

    /// Whether the app a bookmark leads to is in the Trash or no longer exists.
    private static func isGone(_ package: String) -> Bool {
        guard let data = places[package] else { return false }
        var stale = false
        guard let bundle = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
        else { return true }
        return bundle.path.contains("/.Trash/") || !FileManager.default.fileExists(atPath: bundle.path)
    }

    private static func checkRemoved() {
        var kept = places
        var moved = false
        for (package, data) in places {
            var stale = false
            let bundle = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
            guard let bundle, !bundle.path.contains("/.Trash/"), FileManager.default.fileExists(atPath: bundle.path) else {
                kept[package] = nil
                onRemoved?(package)
                continue
            }
            if stale, let fresh = try? bundle.bookmarkData() {
                kept[package] = fresh
                moved = true
            }
        }
        places = kept
        // A moved app is watched where it went.
        if moved { watchPlaces(locate().values) }
    }

    /// Returns whether the app is in place.
    private static func write(_ app: App, to bundle: URL, program: URL, server: URL, frames: URL, fingerprint: String) -> Bool {
        let files = FileManager.default
        let contents = bundle.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("MacOS/app")
        let iconFile = contents.appendingPathComponent("Resources/AppIcon.icns")
        let serverFile = contents.appendingPathComponent("Resources/scrcpy-server")
        let framesFile = contents.appendingPathComponent("Resources/libinquiline-frames.so")
        let infoFile = contents.appendingPathComponent("Info.plist")
        let info: NSMutableDictionary = [
            "CFBundleExecutable": "app",
            // Bundle identifiers can't hold underscores.
            "CFBundleIdentifier": "io.github.inquiline-app.app." + app.package.replacingOccurrences(of: "_", with: "-"),
            "CFBundleName": app.label,
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": app.version ?? "1.0",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": true,
            packageKey: app.package,
            orientationKey: app.orientation.rawValue,
            programKey: fingerprint,
        ]
        if let stamp = app.iconStamp { info.setValue(stamp, forKey: iconStampKey) }
        if let home = AndroidRuntime.testHome { info.setValue(home.path, forKey: homeKey) }
        // A game is one to macOS too: in full screen it gets Game Mode, as Mac games do.
        if app.isGame {
            info.setValue("public.app-category.games", forKey: "LSApplicationCategoryType")
            info.setValue(true, forKey: "LSSupportsGameMode")
        }
        // An update of Inquiline brings a new program, which its apps take on too, but not
        // while one is open: replacing its bundle would end it. It's updated once it quits.
        let identifier = info["CFBundleIdentifier"] as? String ?? ""
        if files.fileExists(atPath: bundle.path),
           !NSRunningApplication.runningApplications(withBundleIdentifier: identifier).isEmpty {
            return true
        }
        // The fingerprint in its Info.plist says whether it has the current program, and the
        // icon's stamp whether it has the current icon: an app that has both is left as it is,
        // its icon not drawn again, as a phone's launcher redraws only an app that changed.
        let current = NSDictionary(contentsOf: infoFile) == info
        if current, app.iconStamp != nil, files.fileExists(atPath: iconFile.path) {
            return true
        }
        let icon = icns(app.icon)
        if current, (try? Data(contentsOf: iconFile)) == icon {
            return true
        }

        let existed = files.fileExists(atPath: bundle.path)
        try? files.removeItem(at: bundle)
        do {
            try files.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.createDirectory(at: iconFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.copyItem(at: program, to: executable)
            try files.copyItem(at: server, to: serverFile)
            try files.copyItem(at: frames, to: framesFile)
            try icon.write(to: iconFile)
            try info.write(to: infoFile)
        } catch {
            try? files.removeItem(at: bundle)
            return false
        }
        // Apple silicon only runs signed code; an ad hoc signature is enough for a local app.
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--force", "--sign", "-", bundle.path]
        codesign.standardError = FileHandle.nullDevice
        try? codesign.run()
        codesign.waitUntilExit()
        LSRegisterURL(bundle as CFURL, existed)
        return true
    }

    /// Android icons are drawn on macOS's icon grid: a rounded square of 824 in 1024.
    private static func icns(_ image: NSImage) -> Data {
        var entries = Data()
        for (type, size) in [("ic09", 512), ("ic10", 1024)] {
            let png = render(image, size: size)
            entries.append(Data(type.utf8))
            entries.appendBigEndian(UInt32(png.count + 8))
            entries.append(png)
        }
        var data = Data("icns".utf8)
        data.appendBigEndian(UInt32(entries.count + 8))
        data.append(entries)
        return data
    }

    private static func render(_ image: NSImage, size: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let scale = CGFloat(size) / 1024
        let body = NSRect(x: 100 * scale, y: 100 * scale, width: 824 * scale, height: 824 * scale)
        NSBezierPath(roundedRect: body, xRadius: 185 * scale, yRadius: 185 * scale).addClip()
        image.draw(in: body)
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
