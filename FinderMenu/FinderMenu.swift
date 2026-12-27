import AppKit
import FinderSync
import os

/// `log stream --predicate 'subsystem == "local.morris.archive-folders"'` shows what Finder asks the extension.
private let log = Logger(subsystem: "local.morris.archive-folders", category: "finder-menu")

/// Finder Sync extension: adds New Zip Archive to Finder's right-click menu, both on the background of a folder and on
/// items in it. The extension is sandboxed, so it only hands the folder to Archive Folders, which creates the archive.
@objc(FinderMenu)
final class FinderMenu: FIFinderSync {
    override init() {
        super.init()
        watchAllVolumes()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(self, selector: #selector(watchAllVolumes), name: name, object: nil)
        }
    }

    /// With iCloud's Desktop & Documents on, Finder did not report these folders until they were watched by name. The
    /// desktop itself still gets no menu item then; the New Zip Archive service covers it. The sandbox's home directory
    /// is the extension's container, so the real one is read from the user database.
    private static let iCloudFolders: [URL] = {
        guard let home = getpwuid(getuid())?.pointee.pw_dir else { return [] }
        let url = URL(fileURLWithPath: String(cString: home), isDirectory: true)
        return ["Desktop", "Documents"].map(url.appendingPathComponent)
    }()

    /// The menu appears only in the watched folders and everything below them.
    @objc private func watchAllVolumes() {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: .skipHiddenVolumes) ?? []
        FIFinderSyncController.default().directoryURLs = Set(volumes + [URL(fileURLWithPath: "/")] + Self.iCloudFolders)
    }

    override func beginObservingDirectory(at url: URL) {
        log.notice("Finder shows \(url.path, privacy: .public)")
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        let folder = FIFinderSyncController.default().targetedURL()?.path ?? "none"
        log.notice("Menu kind \(menuKind.rawValue), folder \(folder, privacy: .public)")
        guard menuKind == .contextualMenuForContainer || menuKind == .contextualMenuForItems else { return nil }
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "New Zip Archive", action: #selector(newArchive(_:)), keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "archivebox", accessibilityDescription: nil)
        return menu
    }

    @objc func newArchive(_ sender: Any?) {
        // The folder shown in the window, also when an item in it was clicked.
        guard let folder = FIFinderSyncController.default().targetedURL() else { return }
        // <app>/Contents/PlugIns/FinderMenu.appex
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSWorkspace.shared.open([folder], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { NSLog("Could not hand the folder to Archive Folders: \(error)") }
        }
    }
}
