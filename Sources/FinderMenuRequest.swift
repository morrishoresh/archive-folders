import AppKit

/// How FinderMenu asks the app for a new archive. The extension is sandboxed and has no access to folders such as the
/// desktop, so it cannot open the folder with the app. It leaves the path on a private pasteboard and opens `url`.
/// The path is not in the URL, so a link on a web page cannot create files.
enum FinderMenuRequest {
    static let url = URL(string: "archive-folders:new-zip")!
    private static let pasteboard = NSPasteboard.Name("local.morris.archive-folders.new-zip")

    static func send(folder: URL) {
        let pasteboard = NSPasteboard(name: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(folder.path, forType: .string)
    }

    /// The folder asked for, once.
    static func receive() -> URL? {
        let pasteboard = NSPasteboard(name: pasteboard)
        defer { pasteboard.clearContents() }
        return pasteboard.string(forType: .string).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
