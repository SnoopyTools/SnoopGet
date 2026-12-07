import Foundation

/// Talks to Apple's (private) iTunes/App Store "MZFinance" endpoints — the same
/// protocol ipatool / Apple Configurator use. All requests go ONLY to Apple hosts;
/// credentials live in memory for the session and are never logged or persisted.
///
/// NOTE: these endpoints, headers and the exact field names are undocumented and
/// shift over time. The wire format below matches the widely-replicated ipatool
/// behaviour, but expect to tweak header strings / failureType matching against
/// live responses. Everything here is plain HTTPS + plists — no private entitlements.
actor StoreClient {

    // A single session so Set-Cookie from auth carries into the download request.
    private let session: URLSession
    private let guid: String

    init() {
        let config = URLSessionConfiguration.default
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        self.session = URLSession(configuration: config)
        self.guid = StoreClient.stableGUID()
    }

    // MARK: - Public API

    /// Resolve a bundle id (or free-text name) to a numeric adamId via the PUBLIC iTunes API.
    func lookup(query: String, country: String) async throws -> [AppStoreItem] {
        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        // If it looks like a reverse-DNS bundle id, use /lookup; else /search.
        let looksLikeBundleId = query.contains(".") && !query.contains(" ")
        if looksLikeBundleId {
            comps = URLComponents(string: "https://itunes.apple.com/lookup")!
            comps.queryItems = [
                .init(name: "bundleId", value: query),
                .init(name: "country", value: country),
            ]
        } else {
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

        // Start at the generic buy host; Apple 302s us to a regional p##-buy host.
        let startURL = URL(string: "https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate?guid=\(guid)")!
        let (data, response) = try await postPlist(to: startURL, body: body)

        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw StoreError.malformedResponse
        }

        let failureType = plist["failureType"] as? String ?? ""
        let customerMessage = plist["customerMessage"] as? String ?? ""

        // 2FA detection: Apple returns an empty/failure body whose message asks for the code.
        if mfaCode == nil, needsTwoFactor(failureType: failureType, message: customerMessage) {
            throw StoreError.needsTwoFactor
        }

        guard let dsPersonId = (plist["dsPersonId"] as? String) ?? (plist["dsPersonId"] as? Int).map(String.init),
              let passwordToken = plist["passwordToken"] as? String else {
            if !customerMessage.isEmpty { throw StoreError.badCredentials(customerMessage) }
            if !failureType.isEmpty { throw StoreError.server(failureType) }
            throw StoreError.malformedResponse
        }

        let host = response.url?.host ?? "buy.itunes.apple.com"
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
        var extraHeaders = [
            "X-Dsid": account.dsPersonId,
            "iCloud-DSID": account.dsPersonId,
            "X-Apple-Store-Front": "", // left blank; Apple infers from the session cookies
        ]
        extraHeaders["X-Token"] = account.passwordToken

        let (data, _) = try await postPlist(to: url, body: body, extraHeaders: extraHeaders)
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw StoreError.malformedResponse
        }

        if let failureType = plist["failureType"] as? String, !failureType.isEmpty {
            let msg = plist["customerMessage"] as? String ?? failureType
            // 9610 / "license" -> you don't own it yet.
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
        return m.contains("verification code")
            || m.contains("two-factor")
            || m.contains("code")
            || failureType == "" && !message.isEmpty // empty failureType + a message is the usual MFA tell
    }

    private func postPlist(to url: URL,
                           body: [String: Any],
                           extraHeaders: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Configurator/2.17 (Macintosh; OperatingSystem X 11.0; 20A2411) AppleWebKit/0611.1.21",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-apple-plist", forHTTPHeaderField: "Content-Type")
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw StoreError.malformedResponse }
        return (data, http)
    }

    /// A stable 16-hex-char GUID (historically a MAC address). Apple ties the session
    /// to it, so we generate once and reuse. Kept in UserDefaults, not sensitive.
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
