import AppKit
import Combine

final class OpenArchive: ObservableObject, Identifiable {
    let id = UUID()
    let session: ArchiveSession
    let server: WebDAVServer
    let mountURL: URL
    @Published var status: ArchiveSession.Status = .clean
    @Published var closing = false
    var finishing = false

    init(session: ArchiveSession, server: WebDAVServer, mountURL: URL) {
        self.session = session
        self.server = server
        self.mountURL = mountURL
        session.onStatusChange = { [weak self] in self?.status = $0 }
        session.tracker.onMove = { [weak self] in self?.objectWillChange.send() }
    }

    var statusText: String {
        if closing { return "Ejecting…" }
        if session.readOnly { return "Read-only \(session.formatName)" }
        switch status {
        case .clean: return "Saved"
        case .dirty: return "Unsaved changes"
        case .saving: return "Saving…"
        case .failed(let msg): return "Save failed: \(msg)"
        }
    }
}

final class AppModel: ObservableObject {
    @Published private(set) var archives: [OpenArchive] = []
    @Published private(set) var opening: Set<URL> = []
    /// Called after the last open archive was ejected.
    var onAllClosed: (() -> Void)?
    private var observers: [NSObjectProtocol] = []

    init() {
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            self?.volumeUnmounted(url)
        })
        for stale in Mounter.staleMounts() { _ = Mounter.unmount(stale, force: true) }
    }

    // MARK: Opening

    func open(_ url: URL) {
        let url = url.resolvingSymlinksInPath()
        if let existing = archives.first(where: { $0.session.tracker.isSameFile(as: url) }) {
            NSWorkspace.shared.open(existing.mountURL)
            return
        }
        guard !opening.contains(url) else { return }
        opening.insert(url)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () throws -> OpenArchive in
                let session = try ArchiveSession(url: url)
                let server = try WebDAVServer(session: session)
                do {
                    let mount = try Mounter.mount(server.url, readOnly: session.readOnly)
                    return OpenArchive(session: session, server: server, mountURL: mount)
                } catch {
                    server.stop()
                    throw error
                }
            }
            DispatchQueue.main.async {
                self.opening.remove(url)
                switch result {
                case .success(let archive):
                    archive.session.tracker.onDelete = { [weak archive] in
                        if let archive { self.archiveDeleted(archive) }
                    }
                    self.archives.append(archive)
                    NSWorkspace.shared.open(archive.mountURL)
                case .failure(let error):
                    let alert = NSAlert()
                    alert.messageText = "“\(url.lastPathComponent)” could not be opened."
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }

    func createZip(at url: URL) {
        do {
            try Data().write(to: url)
            open(url)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    /// Creates an empty zip named like Finder's new items: Archive.zip, Archive 2.zip, ...
    func createZip(in folder: URL) {
        var number = 1
        while true {
            let url = folder.appendingPathComponent(number == 1 ? "Archive.zip" : "Archive \(number).zip")
            do {
                try Data().write(to: url, options: .withoutOverwriting)
                open(url)
                return
            } catch CocoaError.fileWriteFileExists {
                number += 1
            } catch {
                NSAlert(error: error).runModal()
                return
            }
        }
    }

    // MARK: Closing

    func eject(_ archive: OpenArchive) {
        archive.closing = true
        FileManager.default.unmountVolume(at: archive.mountURL, options: []) { error in
            DispatchQueue.main.async {
                guard let error else { return }   // didUnmountNotification finishes the job
                archive.closing = false
                let alert = NSAlert()
                alert.messageText = "“\(archive.session.displayName)” could not be ejected."
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                alert.addButton(withTitle: "Force Eject")
                if alert.runModal() == .alertSecondButtonReturn {
                    if Mounter.unmount(archive.mountURL, force: true) { self.volumeUnmounted(archive.mountURL) }
                }
            }
        }
    }

    /// The archive file was deleted permanently: eject its volume, like Finder closes a window whose folder is deleted.
    private func archiveDeleted(_ archive: OpenArchive) {
        guard !archive.finishing else { return }
        archive.closing = true
        let mount = archive.mountURL
        DispatchQueue.global(qos: .userInitiated).async {
            let unmounted = Mounter.unmount(mount, force: true)
            DispatchQueue.main.async {
                if unmounted { self.volumeUnmounted(mount) } else { archive.closing = false }
            }
        }
    }

    private func volumeUnmounted(_ url: URL) {
        let path = url.standardizedFileURL.path
        guard let archive = archives.first(where: { $0.mountURL.standardizedFileURL.path == path }),
              !archive.finishing else { return }
        archive.finishing = true
        archive.closing = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try archive.session.flush() }
            DispatchQueue.main.async {
                if case .failure(let error) = result { self.rescue(archive, error) }
                archive.server.stop()
                self.archives.removeAll { $0 === archive }
                if self.archives.isEmpty && self.opening.isEmpty { self.onAllClosed?() }
            }
        }
    }

    /// Offers to save elsewhere after the archive could not be updated in place.
    private func rescue(_ archive: OpenArchive, _ error: Error) {
        while true {
            let alert = NSAlert()
            alert.messageText = "Changes to “\(archive.session.displayName)” could not be saved."
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "Save a Copy…")
            alert.addButton(withTitle: "Discard Changes")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = archive.session.displayName
            guard panel.runModal() == .OK, let url = panel.url else { continue }
            do { try archive.session.saveCopy(to: url); return } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    /// Ejects everything and saves; calls `done` on the main thread when finished.
    func closeAll(done: @escaping () -> Void) {
        let all = archives
        guard !all.isEmpty else { done(); return }
        for a in all { a.closing = true; a.finishing = true }
        DispatchQueue.global(qos: .userInitiated).async {
            var failures: [(OpenArchive, Error)] = []
            for a in all {
                if !Mounter.unmount(a.mountURL) { _ = Mounter.unmount(a.mountURL, force: true) }
                do { try a.session.flush() } catch { failures.append((a, error)) }
                a.server.stop()
            }
            DispatchQueue.main.async {
                for (a, e) in failures { self.rescue(a, e) }
                self.archives.removeAll()
                done()
            }
        }
    }
}
