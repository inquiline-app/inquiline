import AppKit

/// Which ways up an app can run, as its manifest declares.
enum AppOrientation: String, Codable {
    case portrait, landscape, both

    /// `screenOrientation` values from Android's ActivityInfo.
    init(screenOrientation: Int?) {
        switch screenOrientation {
        case 0, 6, 8, 11: self = .landscape
        case 1, 7, 9, 12: self = .portrait
        default: self = .both
        }
    }
}

struct LibraryApp: Codable {
    let package: String
    var label: String
    var orientation: AppOrientation?
    var isGame: Bool?
    /// The app's own version, as Android's Settings shows it.
    var version: String?
}

/// The apps installed in the VM, kept on the Mac so the list and its icons are
/// available without booting Android. Use from the main thread.
final class Library {
    private(set) var apps: [LibraryApp] = []
    var onChange: (() -> Void)?

    private let fileURL: URL
    private let iconsURL: URL
    private var icons: [String: NSImage] = [:]

    init(home: URL) {
        fileURL = home.appendingPathComponent("library.json")
        iconsURL = home.appendingPathComponent("icons")
        if let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([LibraryApp].self, from: data) {
            apps = saved
        }
    }

    /// Each app's version as Android has it now; an update from Google Play changes it.
    func setVersions(_ versions: [String: String]) {
        var updated = false
        for index in apps.indices {
            if let version = versions[apps[index].package], apps[index].version != version {
                apps[index].version = version
                updated = true
            }
        }
        if updated { changed() }
    }

    func add(_ info: ApkInfo) {
        if let index = apps.firstIndex(where: { $0.package == info.package }) {
            apps[index].label = info.label
            apps[index].orientation = info.orientation ?? apps[index].orientation
            apps[index].isGame = info.isGame ?? apps[index].isGame
        } else {
            apps.append(LibraryApp(package: info.package, label: info.label, orientation: info.orientation, isGame: info.isGame))
            apps.sort { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
        }
        changed()
    }

    func app(package: String) -> LibraryApp? {
        apps.first { $0.package == package }
    }

    func remove(package: String) {
        apps.removeAll { $0.package == package }
        icons[package] = nil
        try? FileManager.default.removeItem(at: iconURL(package))
        changed()
    }

    /// Whether the app has its full icon, 1024 pixels: icons taken from Android's launcher
    /// before were a tenth of that, and are taken again.
    func hasIcon(package: String) -> Bool {
        guard let rep = NSImageRep(contentsOf: iconURL(package)) else { return false }
        return rep.pixelsWide >= 1024
    }

    func setIcon(_ png: Data, package: String) {
        guard let image = NSImage(data: png) else { return }
        try? FileManager.default.createDirectory(at: iconsURL, withIntermediateDirectories: true)
        try? png.write(to: iconURL(package), options: .atomic)
        icons[package] = image
        changed()
    }

    /// Which icon the app has: its file's size and time, which a new icon changes. Nil without one.
    func iconStamp(package: String) -> String? {
        guard let values = try? iconURL(package).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let date = values.contentModificationDate else { return nil }
        return "\(size)-\(Int(date.timeIntervalSince1970 * 1000))"
    }

    func icon(package: String) -> NSImage {
        if let cached = icons[package] { return cached }
        if let image = NSImage(contentsOf: iconURL(package)) {
            icons[package] = image
            return image
        }
        return NSApp.applicationIconImage
    }

    private func iconURL(_ package: String) -> URL {
        iconsURL.appendingPathComponent("\(package).png")
    }

    private func changed() {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(apps) {
            try? data.write(to: fileURL, options: .atomic)
        }
        onChange?()
    }
}
