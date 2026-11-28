import Foundation
import NetFS

enum Mounter {
    /// Mounts a WebDAV URL under /Volumes and returns the mount point.
    static func mount(_ url: URL, readOnly: Bool) throws -> URL {
        let openOptions = NSMutableDictionary(dictionary: ["UIOption": "NoUI", "Guest": true])
        let mountOptions = NSMutableDictionary(dictionary: ["SoftMount": true])
        if readOnly { mountOptions["MountFlags"] = MNT_RDONLY }
        var mountpoints: Unmanaged<CFArray>?
        let rc = NetFSMountURLSync(url as CFURL, nil, nil, nil, openOptions, mountOptions, &mountpoints)
        guard rc == 0, let paths = mountpoints?.takeRetainedValue() as? [String], let path = paths.first else {
            throw ArchiveError.io("Mounting failed (error \(rc)).")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func unmount(_ mountURL: URL, force: Bool = false) -> Bool {
        Darwin.unmount(mountURL.path, force ? MNT_FORCE : 0) == 0
    }

    /// WebDAV mounts left behind by an earlier run that did not exit cleanly (their server is gone).
    static func staleMounts() -> [URL] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let mounts = buf else { return [] }
        var result: [URL] = []
        let pattern = try! NSRegularExpression(pattern: "^http://127\\.0\\.0\\.1:\\d+/[0-9a-f]{32}/")
        for i in 0..<Int(n) {
            var m = mounts[i]
            let type = withUnsafeBytes(of: &m.f_fstypename) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let from = withUnsafeBytes(of: &m.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            let on = withUnsafeBytes(of: &m.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            if type == "webdav", pattern.firstMatch(in: from, range: NSRange(from.startIndex..., in: from)) != nil {
                result.append(URL(fileURLWithPath: on, isDirectory: true))
            }
        }
        return result
    }
}
