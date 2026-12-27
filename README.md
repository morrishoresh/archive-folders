# Archive Folders

Opens archives as folders in Finder. Browse, open, edit, add, rename and delete files inside a zip (or tar, 7z, ...) as if it were a regular folder; every change is written back to the archive.

## Usage

Open an archive any of these ways:

- Double-click it, after making Archive Folders the default app for that type (Finder > Get Info > Open with > Archive Folders > Change All...). Archive Folders registers as an alternate handler only, so Archive Utility stays the default until you change it.
- Right-click > Open With > Archive Folders.
- Right-click > Services (or Quick Actions) > **Open Archive as Folder** (available after `./build.sh install`).
- Drop it on the Archive Folders window or Dock icon, or File > Open Archive... (⌘O).
- Right-click in a Finder window > **New Zip Archive** creates an empty zip in that folder and opens it (available after `./build.sh install`; turned on or off in System Settings > General > Login Items & Extensions). Finder leaves this item out of folders synced by iCloud, including the desktop with Desktop & Documents Folders on.
- Right-click a file or folder > Services > **New Zip Archive** does the same next to that item, and also works in folders synced by iCloud.
- File > New Zip Archive... (⌘N) creates an empty zip and opens it.
- Help > Keyboard Shortcuts... lists all shortcuts.

The archive mounts as a volume named after the file (e.g. `/Volumes/Photos.zip`) and a Finder window opens on it. In Finder:

| Action | Result |
|---|---|
| Navigate, Quick Look, open files | Read from the archive (each file is decompressed on first access) |
| Drag files or folders in | Copied into the archive; originals untouched |
| Drag files or folders out | Extracted to the destination; archive untouched |
| Rename, move within the volume | Renamed in the archive |
| Delete | Removed from the archive (immediately; network volumes have no Trash) |
| Edit a file and save | Archive updated |

Eject the volume (Finder, or the eject button in the app window) to close the archive. Quitting the app ejects and saves everything. When launched only to open archives, the app quits after the last one is ejected.

## Saving

- Changes are saved 1.5 s after the last change, and again on eject/quit.
- A save writes a new archive next to the original and renames it into place, so the file is never left half-written.
- Zip: unchanged entries are copied without recompressing, so saves are fast even for large archives. New or changed files are deflated, except already-compressed types (jpg, png, mp4, zip, ...) and files that don't shrink, which are stored.
- Other formats are rewritten in their original format and compression (e.g. `.tar.gz` stays tar + gzip). On first access the whole archive is extracted to a temporary folder, since these formats have no random access.
- macOS bookkeeping files (`.DS_Store`, `._*` AppleDouble files, `.TemporaryItems`, ...) live in memory only and are never written to the archive.
- If saving fails on eject, you are offered **Save a Copy...** to write the archive elsewhere.
- The app follows the archive file the way Finder follows an open folder: if it is renamed or moved while open (including to the Trash), the volume keeps working and changes are saved to its new location. If it is deleted permanently, the volume is ejected and unsaved changes are discarded.

## Formats

| Format | Access |
|---|---|
| zip (also jar, epub, apk, ipa, cbz) | read/write, own implementation, zip64 |
| tar, tar.gz/tgz, tar.bz2, tar.xz | read/write via libarchive |
| 7z, cpio, xar | read/write via libarchive |
| other compressions (zst, lz4, ...) | read/write if the system libarchive can write them, otherwise read-only |
| rar, iso, cab, lha, ar, ... | read-only via libarchive (mounted read-only) |

Zip details:

- Entry names are read as UTF-8 when flagged or valid, otherwise as CP437; always written as UTF-8.
- Unix permissions, timestamps and extra fields of existing entries are kept.
- `__MACOSX` (Archive Utility's resource-fork folder) is hidden; its `._name` entries follow their file on rename and delete.
- Symlinks and encrypted entries are hidden or unreadable respectively, but kept unchanged on save. tar symlinks, hard links and device entries are likewise hidden and kept.

## How it works

Each open archive gets a WebDAV server on `127.0.0.1` (random port, random 128-bit path token), which is mounted with macOS's built-in WebDAV client through NetFS. The archive's directory tree is held in memory; file content comes from the archive or from temporary files under `$TMPDIR/ArchiveFolders-*`, which are deleted on close.

This approach needs no system extension, kernel extension or developer-signed entitlements, so the app works ad-hoc signed. (FSKit modules require a restricted entitlement; File Provider extensions need a developer team for app groups.)

## Build

```sh
./build.sh            # builds "build/Archive Folders.app"
./build.sh install    # also copies it to /Applications and registers the Services menu items and the Finder extension
```

Requires Xcode (SwiftUI macros are not in the Command Line Tools). macOS 14+.

Debugging: `"Archive Folders.app/Contents/MacOS/ArchiveFolders" --serve file.zip` serves an archive without mounting it and prints the URL; Ctrl-C saves and exits. Set `ARCHIVE_FOLDERS_LOG=1` to log each WebDAV request to stderr.

## Limits

- Every save rewrites the whole archive. For a multi-GB tar.gz that takes a while; for zip only the new or changed data is compressed.
- Finder shows the volume as having 0 bytes free. macOS's WebDAV client hangs while mounting a browsable volume whose server reports quota, so none is reported. Copying in works regardless.
- Files appear with permissions `rwx------` (the WebDAV client's fixed mode), and files dragged out get that mode.
- Finder tags, extended attributes and resource forks of files dragged in are not stored in the archive.
- Changes made to the archive file by other apps while it is open are not detected and are overwritten on the next save. An app that saves by replacing the file counts as a permanent delete, so the volume is ejected.
- Encrypted zip entries can't be opened.
- If the app is killed while an archive is open, the volume stays mounted but unusable until the next launch, which unmounts it.
