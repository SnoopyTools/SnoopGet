import Foundation

/// Talks to Apple's (private) iTunes/App Store "MZFinance" endpoints — the same
/// protocol ipatool / Apple Configurator use. All requests go ONLY to Apple hosts;
/// credentials live in memory for the session and are never logged or persisted.
///
/// NOTE: these endpoints/headers are undocumented and shift over time. If sign-in
/// fails, the thrown error now includes the HTTP status + a short body snippet so
/// the exact failure is visible instead of a generic "unexpected response".
actor StoreClient {

    private let session: URLSession
    private let redirectReplayer = RedirectReplayer()
    private let guid: String

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpAdditionalHeaders = [
            "Accept": "*/*",
            "Accept-Language": "en-us",
        ]
        self.session = URLSession(configuration: config,
                                  delegate: redirectReplayer,
                                  delegateQueue: nil)
        self.guid = StoreClient.stableGUID()
    }

    // MARK: - Public API

    /// Resolve a bundle id (or free-text name) to a numeric adamId via the PUBLIC iTunes API.
    func lookup(query: String, country: String) async throws -> [AppStoreItem] {
        var comps: URLComponents
        let looksLikeBundleId = query.contains(".") && !query.contains(" ")
        if looksLikeBundleId {
            comps = URLComponents(string: "https://itunes.apple.com/lookup")!
            comps.queryItems = [
                .init(name: "bundleId", value: query),
                .init(name: "country", value: country),
            ]
        } else {
            comps = URLComponents(string: "https://itunes.apple.com/search")!
            comps.queryItems = [
                .init(name: "term", value: query),
                .init(name: "country", value: country),
                .init(name: "entity", value: "software"),
                .init(name: "limit", value: "15"),
            ]
        }
        let (data, _) = try await session.data(from: comps.url!)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else {
            throw StoreError.malformedResponse
        }
        let items: [AppStoreItem] = results.compactMap { r in
            guard let trackId = r["trackId"] as? Int,
                  let bundleId = r["bundleId"] as? String,
                  let name = r["trackName"] as? String else { return nil }
            return AppStoreItem(
                id: trackId,
                bundleId: bundleId,
                name: name,
                version: (r["version"] as? String) ?? "",
                artworkURL: (r["artworkUrl100"] as? String).flatMap(URL.init(string:))
            )
        }
        if items.isEmpty { throw StoreError.notFound }
        return items
    }

    /// Authenticate. Pass `mfaCode` on the retry after a `.needsTwoFactor` throw.
    func authenticate(appleId: String, password: String, mfaCode: String?) async throws -> StoreAccount {
        // Apple's trick: the 2FA code is appended to the password, not sent separately.
        let effectivePassword = password + (mfaCode ?? "")

        let body: [String: Any] = [
            "appleId": appleId,
            "password": effectivePassword,
            "guid": guid,
            "attempt": mfaCode == nil ? "4" : "2",
            "createSession": "true",
            "rmp": "0",
            "why": "signIn",
        ]

        // POST straight to the pod host ipatool uses: p25 without a 2FA code, p71 with
        // one. The apex buy.itunes.apple.com 302s with no Location, so don't start there.
        // postPlist still follows any Location-bearing redirect the pod issues.
        let podPrefix = mfaCode == nil ? "p25-buy" : "p71-buy"
        let url = URL(string: "https://\(podPrefix).itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate?guid=\(guid)")!
        let (data, http) = try await postPlist(to: url, body: body)

        guard let plist = parsePlist(data) else {
            // Diagnostic: status + response body so we can see Apple's actual complaint.
            let ctype = http.value(forHTTPHeaderField: "Content-Type") ?? "?"
            let snippet = String(data: data.prefix(300), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "<\(data.count) bytes, non-text>"
            throw StoreError.server("HTTP \(http.statusCode) ct=\(ctype) | Body: \(snippet.isEmpty ? "(empty)" : snippet)")
        }

        let failureType = plist["failureType"] as? String ?? ""
        let customerMessage = plist["customerMessage"] as? String ?? ""

        if mfaCode == nil, needsTwoFactor(failureType: failureType, message: customerMessage) {
            throw StoreError.needsTwoFactor
        }

        guard let dsPersonId = stringValue(plist["dsPersonId"]),
              let passwordToken = plist["passwordToken"] as? String else {
            if !customerMessage.isEmpty { throw StoreError.badCredentials(customerMessage) }
            if !failureType.isEmpty { throw StoreError.server("failureType=\(failureType)") }
            // Parsed a plist but it has none of the expected keys — show its keys.
            let keys = plist.keys.sorted().joined(separator: ", ")
            throw StoreError.server("HTTP \(http.statusCode), plist without login fields. Keys: [\(keys)]")
        }

        let host = http.url?.host ?? "p25-buy.itunes.apple.com"
        return StoreAccount(dsPersonId: dsPersonId, passwordToken: passwordToken, storefrontHost: host)
    }

    /// Request the download for an owned app (salableAdamId == the trackId from lookup).
    func requestDownload(account: StoreAccount, adamId: Int) async throws -> DownloadInfo {
        let url = URL(string: "https://\(account.storefrontHost)/WebObjects/MZFinance.woa/wa/volumeStoreDownloadProduct?guid=\(guid)")!
        let body: [String: Any] = [
            "creditDisplay": "",
            "guid": guid,
            "salableAdamId": String(adamId),
        ]
        let extraHeaders = [
            "X-Dsid": account.dsPersonId,
            "iCloud-DSID": account.dsPersonId,
            "X-Token": account.passwordToken,
        ]

        let (data, http) = try await postPlist(to: url, body: body, extraHeaders: extraHeaders)
        guard let plist = parsePlist(data) else {
            let snippet = String(data: data.prefix(220), encoding: .utf8) ?? "<non-text>"
            throw StoreError.server("HTTP \(http.statusCode) on download, not a plist. Body: \(snippet)")
        }

        if let failureType = plist["failureType"] as? String, !failureType.isEmpty {
            let msg = plist["customerMessage"] as? String ?? failureType
            if msg.lowercased().contains("license") || failureType == "9610" {
                throw StoreError.licenseRequired
            }
            throw StoreError.server(msg)
        }

        guard let songList = plist["songList"] as? [[String: Any]],
              let song = songList.first,
              let urlString = song["URL"] as? String,
              let downloadURL = URL(string: urlString) else {
            throw StoreError.malformedResponse
        }

        var sinfs: [SinfEntry] = []
        if let rawSinfs = song["sinfs"] as? [[String: Any]] {
            for s in rawSinfs {
                if let id = s["id"] as? Int, let sinfData = s["sinf"] as? Data {
                    sinfs.append(SinfEntry(id: id, data: sinfData))
                }
            }
        }
        let metadata = (song["metadata"] as? [String: Any]) ?? [:]
        let shortVersion = metadata["bundleShortVersionString"] as? String

        return DownloadInfo(downloadURL: downloadURL, sinfs: sinfs, metadata: metadata, bundleShortVersion: shortVersion)
    }

    // MARK: - Internals

    private func needsTwoFactor(failureType: String, message: String) -> Bool {
        let m = message.lowercased()
        if m.contains("verification code") || m.contains("two-factor") || m.contains("two factor") { return true }
        // Apple's MFA tell: empty failureType but a non-empty customer message.
        return failureType.isEmpty && !message.isEmpty
    }

    private func parsePlist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    private func stringValue(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let i = any as? Int { return String(i) }
        if let n = any as? NSNumber { return n.stringValue }
        return nil
    }

    private func postPlist(to url: URL,
                           body: [String: Any],
                           extraHeaders: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        let bodyData = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

        // Follow 30x redirects manually so the POST method + body always survive.
        // (URLSession downgrades redirected POSTs to GET and drops the body.)
        var currentURL = url
        var hops = 0
        while true {
            var req = URLRequest(url: currentURL)
            req.httpMethod = "POST"
            req.setValue("Configurator/2.15 (Macintosh; OS X 10.12.6; 16G29) AppleWebKit/2603.3.8",
                         forHTTPHeaderField: "User-Agent")
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.httpBody = bodyData

            let (data, response) = try await session.data(for: req)
            guard let httpResp = response as? HTTPURLResponse else { throw StoreError.malformedResponse }

            let redirectCodes: Set<Int> = [301, 302, 303, 307, 308]
            if redirectCodes.contains(httpResp.statusCode),
               hops < 5,
               let location = httpResp.value(forHTTPHeaderField: "Location"),
               let next = URL(string: location, relativeTo: currentURL)?.absoluteURL {
                currentURL = next
                hops += 1
                continue
            }
            return (data, httpResp)
        }
    }

    /// A stable 16-hex-char GUID (historically a MAC). Apple ties the session to it.
    private static func stableGUID() -> String {
        let key = "SnoopGet.guid"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        var bytes = [UInt8](repeating: 0, count: 6)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let guid = bytes.map { String(format: "%02X", $0) }.joined()
        UserDefaults.standard.set(guid, forKey: key)
        return guid
    }
}

/// For POST requests, cancel URLSession's automatic redirect (return nil) so that
/// `postPlist` can follow the 30x itself and keep the method + body intact. GET
/// requests (the public iTunes lookup) follow redirects normally.
final class RedirectReplayer: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if task.originalRequest?.httpMethod == "POST" {
            completionHandler(nil)   // stop here; postPlist re-issues the POST manually
        } else {
            completionHandler(request)
        }
    }
}
