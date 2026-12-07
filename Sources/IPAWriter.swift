import Foundation
import ZIPFoundation

/// Downloads the encrypted IPA and (optionally) splices in the FairPlay sinf +
/// iTunesMetadata.plist so the result is a valid *purchased* IPA. The binary stays
/// FairPlay-encrypted either way — this does not decrypt anything.
enum IPAWriter {

    /// Returns the URL of the finished .ipa in the app's Documents directory.
    static func download(_ info: DownloadInfo,
                         appName: String,
                         splicePurchaseInfo: Bool,
                         progress: @escaping (Double) -> Void) async throws -> URL {

        // 1. Download to a temp file.
        let (tempURL, response) = try await URLSession.shared.download(from: info.downloadURL) { progress($0) }
        _ = response

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let safeName = appName.replacingOccurrences(of: "/", with: "_")
        let versionTag = info.bundleShortVersion.map { "_\($0)" } ?? ""
        let destURL = docs.appendingPathComponent("\(safeName)\(versionTag).ipa")
        try? FileManager.default.removeItem(at: destURL)
        try FileManager.default.moveItem(at: tempURL, to: destURL)

        guard splicePurchaseInfo else { return destURL }

        // 2. Open the IPA and find the Payload/<X>.app folder name.
        let archive = try Archive(url: destURL, accessMode: .update)
        guard let payloadEntry = archive.first(where: { $0.path.hasPrefix("Payload/") && $0.path.contains(".app/") }) else {
            throw StoreError.malformedResponse
        }
        // "Payload/Foo.app/..." -> "Foo"
        let parts = payloadEntry.path.split(separator: "/")
        guard parts.count >= 2 else { throw StoreError.malformedResponse }
        let appFolder = String(parts[1])                       // "Foo.app"
        let appBase = appFolder.replacingOccurrences(of: ".app", with: "")

        // 3. Add each sinf at Payload/<X>.app/SC_Info/<X>.sinf
        for sinf in info.sinfs {
            let sinfPath = "Payload/\(appFolder)/SC_Info/\(appBase).sinf"
            try? archive.remove(archive[sinfPath] ?? dummyEntry())  // ignore if absent
            try archive.addEntry(with: sinfPath,
                                 type: .file,
                                 uncompressedSize: Int64(sinf.data.count),
                                 provider: { position, size in
                let start = Int(position)
                let end = min(start + size, sinf.data.count)
                return sinf.data.subdata(in: start..<end)
            })
        }

        // 4. Add iTunesMetadata.plist at the archive root.
        if !info.metadata.isEmpty {
            let metaData = try PropertyListSerialization.data(fromPropertyList: info.metadata, format: .xml, options: 0)
            try? archive.remove(archive["iTunesMetadata.plist"] ?? dummyEntry())
            try archive.addEntry(with: "iTunesMetadata.plist",
                                 type: .file,
                                 uncompressedSize: Int64(metaData.count),
                                 provider: { position, size in
                let start = Int(position)
                let end = min(start + size, metaData.count)
                return metaData.subdata(in: start..<end)
            })
        }

        return destURL
    }

    // ZIPFoundation's subscript returns nil for a missing path; this never actually
    // gets used (the `??` short-circuits on a real entry). Kept to satisfy the type.
    private static func dummyEntry() -> Entry { fatalError("unreachable") }
}

// Small async wrapper around URLSession.download with progress.
private extension URLSession {
    func download(from url: URL, progress: @escaping (Double) -> Void) async throws -> (URL, URLResponse) {
        let (bytes, response) = try await self.bytes(from: url)
        let total = response.expectedContentLength
        var received: Int64 = 0
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ipa")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmp)
        defer { try? handle.close() }

        var buffer = Data(capacity: 1 << 16)
        for try await byte in bytes {
            buffer.append(byte)
            received += 1
            if buffer.count >= (1 << 16) {
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
                if total > 0 { progress(Double(received) / Double(total)) }
            }
        }
        if !buffer.isEmpty { try handle.write(contentsOf: buffer) }
        progress(1.0)
        return (tmp, response)
    }
}
