/// What the Keyboard Shortcuts window lists.
enum AppShortcuts {
    static let all: [ShortcutSection] = [
        ShortcutSection("Archives", [
            .init("⌘N", action: "Create an empty zip archive and open it"),
            .init("⌘O", action: "Open an archive as a folder"),
            .init("⌘E", action: "Save and eject all open archives"),
        ]),
        ShortcutSection("Window and app", [
            .init("⌘0", action: "Show the Archive Folders window"),
            .init("⌘W", action: "Close the window"),
            .init("⌘M", action: "Minimize the window"),
            .init("⌘H", action: "Hide Archive Folders"),
            .init("⌘Q", action: "Save and eject all archives, then quit"),
        ]),
    ]
}
