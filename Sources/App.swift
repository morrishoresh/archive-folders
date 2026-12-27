import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
enum Main {
    static func main() {
        setlocale(LC_CTYPE, "UTF-8")   // libarchive converts entry names using the C locale
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--serve" { serve(URL(fileURLWithPath: args[2])) }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    /// Debug mode: serves an archive over WebDAV without mounting it. SIGTERM/SIGINT saves and exits.
    static func serve(_ url: URL) -> Never {
        do {
            let session = try ArchiveSession(url: url)
            let server = try WebDAVServer(session: session)
            print(server.url.absoluteString, session.readOnly ? "(read-only)" : "")
            fflush(stdout)
            var sources: [DispatchSourceSignal] = []
            for sig in [SIGTERM, SIGINT] {
                signal(sig, SIG_IGN)
                let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                src.setEventHandler {
                    do { try session.flush(); exit(0) } catch { print("save failed: \(error.localizedDescription)"); exit(1) }
                }
                src.resume()
                sources.append(src)
            }
            withExtendedLifetime((server, sources)) { dispatchMain() }
        } catch {
            print("error: \(error.localizedDescription)")
            exit(1)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
        model.onAllClosed = { [weak self] in
            // Launched only to open archives: quit once they are all ejected.
            if self?.window?.isVisible != true { NSApp.terminate(nil) }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // False when launched to open files or run the Services item; the window is only for plain launches.
        if notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool ?? true { showWindow() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            // A folder comes from New Zip Archive in Finder's right-click menu (FinderMenu).
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                model.createZip(in: url)
            } else {
                model.open(url)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !model.archives.isEmpty else { return .terminateNow }
        model.closeAll { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// Finder › Services › Open Archive as Folder.
    @objc(openArchiveService:userData:error:)
    func openArchiveService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        urls.forEach(model.open)
    }

    /// Finder › Services › New Zip Archive: next to the selected item. Unlike FinderMenu, it also works in folders synced
    /// by iCloud, where Finder leaves out other apps' extensions.
    @objc(newArchiveService:userData:error:)
    func newArchiveService(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        // A file reference URL has no usable parent, so it is turned into a path first.
        guard let item = urls.first.map({ URL(fileURLWithPath: $0.path) }) else { return }
        model.createZip(in: item.deletingLastPathComponent())
    }

    @objc func showWindow() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.title = "Archive Folders"
            w.contentView = NSHostingView(rootView: ContentView(model: model, openPanel: openDocument, newPanel: newDocument))
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Main")
            if !w.setFrameUsingName("Main") { w.center() }
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openDocument(_ sender: Any? = nil) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "Choose archives to open as folders"
        if panel.runModal() == .OK { panel.urls.forEach(model.open) }
    }

    @objc func newDocument(_ sender: Any? = nil) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "Archive.zip"
        if panel.runModal() == .OK, let url = panel.url { model.createZip(at: url) }
    }

    @objc func ejectAll(_ sender: Any?) {
        model.archives.forEach(model.eject)
    }

    @MainActor @objc private func showShortcuts() {
        ShortcutsWindow.show(AppShortcuts.all)
    }

    private func buildMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Archive Folders", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu()
        NSApp.servicesMenu = services.submenu
        appMenu.addItem(services)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Archive Folders", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Archive Folders", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Zip Archive…", action: #selector(newDocument(_:)), keyEquivalent: "n")
        fileMenu.addItem(withTitle: "Open Archive…", action: #selector(openDocument(_:)), keyEquivalent: "o")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Eject All", action: #selector(ejectAll(_:)), keyEquivalent: "e")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Archive Folders", action: #selector(showWindow), keyEquivalent: "0")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu
        main.addItem(windowItem)

        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Keyboard Shortcuts…", action: #selector(showShortcuts), keyEquivalent: "")
        helpItem.submenu = helpMenu
        NSApp.helpMenu = helpMenu
        main.addItem(helpItem)
        return main
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    let openPanel: (Any?) -> Void
    let newPanel: (Any?) -> Void
    @State private var dropTargeted = false

    var body: some View {
        Group {
            if model.archives.isEmpty && model.opening.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "archivebox").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("Drop an archive here to open it as a folder in Finder.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Open Archive…") { openPanel(nil) }
                        Button("New Zip Archive…") { newPanel(nil) }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    ForEach(model.archives) { ArchiveRow(archive: $0, model: model) }
                    ForEach(Array(model.opening), id: \.self) { url in
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Opening \(url.lastPathComponent)…")
                        }
                    }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 200)
        .background(dropTargeted ? Color.accentColor.opacity(0.1) : Color.clear)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for p in providers {
                _ = p.loadObject(ofClass: URL.self) { url, _ in
                    if let url { DispatchQueue.main.async { model.open(url) } }
                }
            }
            return true
        }
    }
}

struct ArchiveRow: View {
    @ObservedObject var archive: OpenArchive
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: archive.session.archiveURL.path))
                .resizable().frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(archive.session.displayName).font(.headline)
                Text(archive.session.archiveURL.deletingLastPathComponent().path)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text(archive.statusText).font(.caption)
                    .foregroundStyle(isFailure ? Color.red : Color.secondary)
            }
            Spacer()
            Button { NSWorkspace.shared.open(archive.mountURL) } label: { Image(systemName: "folder") }
                .help("Show in Finder")
            Button { model.eject(archive) } label: { Image(systemName: "eject") }
                .help("Eject and save")
                .disabled(archive.closing)
        }
        .padding(.vertical, 4)
    }

    private var isFailure: Bool {
        if case .failed = archive.status { return true }
        return false
    }
}
