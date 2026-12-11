import Foundation

/// Installs encrypted App Store IPAs on this iPhone through iOS's own installer
/// (installation_proxy), the same way iMazing does from a PC. Talks to the
/// device over the loopback VPN (LocalDevVPN / StikDebug) using a pairing file.
enum Installer {
    static var pairingURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pairing.plist")
    }

    static var hasPairingFile: Bool { FileManager.default.fileExists(atPath: pairingURL.path) }

    static let defaultIPs = ["10.7.0.1", "10.7.0.2"]

    /// Copies a user-picked pairing file into the app.
    static func importPairing(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard (try? PropertyListSerialization.propertyList(from: data, format: nil)) is [String: Any] else {
            throw NSError(domain: "SnoopGet", code: 1, userInfo: [NSLocalizedDescriptionKey: "That doesn't look like a pairing file (.plist / .mobiledevicepairing)."])
        }
        try data.write(to: pairingURL, options: .atomic)
    }

    static func removePairing() { try? FileManager.default.removeItem(at: pairingURL) }

    private static func take(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { sg_free(p) }
        return String(cString: p)
    }

    /// Returns the IP that worked, or throws the last error.
    static func check(ip preferred: String) throws -> String {
        var lastError = "No device address to try"
        for ip in ([preferred] + defaultIPs).filter({ !$0.isEmpty }).uniqued() {
            if let err = take(sg_check_connection(pairingURL.path, ip)) {
                lastError = err
            } else {
                return ip
            }
        }
        throw NSError(domain: "SnoopGet", code: 2, userInfo: [NSLocalizedDescriptionKey: lastError])
    }

    final class ProgressBox {
        let handler: (Double, String) -> Void
        init(_ h: @escaping (Double, String) -> Void) { handler = h }
    }

    /// Blocking: run off the main thread.
    static func install(ipa: URL, ip: String, bundleID: String, progress: @escaping (Double, String) -> Void) throws {
        let box = Unmanaged.passRetained(ProgressBox(progress))
        defer { box.release() }
        let staging = "snoopget-\(UUID().uuidString.prefix(8)).ipa"
        let cb: sg_progress_fn = { fraction, stage, ctx in
            guard let ctx else { return }
            let b = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
            b.handler(fraction, stage.map { String(cString: $0) } ?? "")
        }
        if let err = take(sg_install_ipa(ipa.path, pairingURL.path, ip, staging, bundleID, cb, box.toOpaque())) {
            throw NSError(domain: "SnoopGet", code: 3, userInfo: [NSLocalizedDescriptionKey: err])
        }
    }
}

extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
