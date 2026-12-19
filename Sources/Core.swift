import Foundation
import Darwin

/// Thin Swift wrapper over the Go core (ipatool). All calls block, so call them
/// off the main thread. Every reply is a JSON object with an "ok" field.
enum Core {
    struct Reply {
        let json: [String: Any]
        var ok: Bool { json["ok"] as? Bool ?? false }
        var error: String? { json["error"] as? String }
        subscript(key: String) -> Any? { json[key] }
    }

    private static func take(_ p: UnsafeMutablePointer<CChar>?) -> Reply {
        guard let p else { return Reply(json: ["ok": false, "error": "no reply from core"]) }
        defer { SnoopFree(p) }
        let data = Data(String(cString: p).utf8)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return Reply(json: obj ?? ["ok": false, "error": "bad reply from core"])
    }

    /// Go exports take `char *`, so hand it a mutable copy.
    private static func c<T>(_ s: String, _ body: (UnsafeMutablePointer<CChar>) -> T) -> T {
        let p = strdup(s)!
        defer { free(p) }
        return body(p)
    }

    static func initialise() -> Reply {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ipatool", isDirectory: true)
        let home = NSHomeDirectory()
        let tmp = NSTemporaryDirectory()
        setenv("HOME", home, 1)
        setenv("TMPDIR", tmp, 1)
        return c(dir.path) { d in c(home) { h in c(tmp) { t in take(SnoopInit(d, h, t)) } } }
    }

    static func account() -> Reply { take(SnoopAccount()) }

    static func login(email: String, password: String, code: String) -> Reply {
        c(email) { e in c(password) { p in c(code) { k in take(SnoopLogin(e, p, k)) } } }
    }

    static func logout() -> Reply { take(SnoopLogout()) }

    static func search(_ term: String, limit: Int = 25) -> Reply {
        c(term) { take(SnoopSearch($0, Int32(limit))) }
    }

    static func versions(bundleID: String) -> Reply {
        c(bundleID) { take(SnoopVersions($0)) }
    }

    static func versionInfo(bundleID: String, versionID: String) -> Reply {
        c(bundleID) { b in c(versionID) { v in take(SnoopVersionInfo(b, v)) } }
    }

    static func download(bundleID: String, versionID: String, to dir: URL) -> Reply {
        c(bundleID) { b in c(versionID) { v in c(dir.path) { d in take(SnoopDownload(b, v, d)) } } }
    }

    static func status() -> Reply { take(SnoopStatus()) }
    static func cancel() { _ = take(SnoopCancel()) }
    static func resetStatus() { _ = take(SnoopResetStatus()) }

    /// Where finished IPAs go: Documents/IPAs (visible in the Files app).
    static var ipaFolder: URL {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("IPAs", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// ipatool signs Apple's requests by emulating Apple's own code with Unicorn,
/// which needs JIT. A sideloaded app only gets JIT while a debugger is attached
/// (StikJIT, SideStore "Enable JIT", LiveContainer "Launch with JIT").
enum JIT {
    private typealias Csops = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    private static let CS_DEBUGGED: UInt32 = 0x1000_0000

    static var isEnabled: Bool {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops") else { return false }
        let csops = unsafeBitCast(sym, to: Csops.self)
        var flags: UInt32 = 0
        guard csops(getpid(), 0, &flags, MemoryLayout<UInt32>.size) == 0 else { return false }
        return flags & CS_DEBUGGED != 0
    }
}
