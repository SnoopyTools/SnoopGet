import Foundation
import SwiftUI

struct StoreApp: Identifiable, Hashable {
    let id: Int64
    let bundleID: String
    var name: String
    let version: String
    let price: Double

    init?(_ d: [String: Any]) {
        guard let bundle = d["bundleId"] as? String, !bundle.isEmpty else { return nil }
        id = (d["id"] as? NSNumber)?.int64Value ?? 0
        bundleID = bundle
        name = d["name"] as? String ?? bundle
        version = d["version"] as? String ?? ""
        price = (d["price"] as? NSNumber)?.doubleValue ?? 0
    }

    init(bundleID: String) {
        id = 0; self.bundleID = bundleID; name = bundleID; version = ""; price = 0
    }
}

struct DownloadStatus {
    var state = "idle"
    var name = ""
    var bundleID = ""
    var bytes: Int64 = 0
    var total: Int64 = 0
    var fraction = 0.0
    var path = ""
    var error = ""

    var isActive: Bool { ["preparing", "downloading", "finishing"].contains(state) }

    init() {}
    init(_ r: Core.Reply) {
        state = r["state"] as? String ?? "idle"
        name = r["name"] as? String ?? ""
        bundleID = r["bundleId"] as? String ?? ""
        bytes = (r["bytes"] as? NSNumber)?.int64Value ?? 0
        total = (r["total"] as? NSNumber)?.int64Value ?? 0
        fraction = (r["fraction"] as? NSNumber)?.doubleValue ?? 0
        path = r["path"] as? String ?? ""
        error = r["error"] as? String ?? ""
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var ready = false
    @Published var signedIn = false
    @Published var accountName = ""
    @Published var accountEmail = ""
    @Published var busy = false
    @Published var message: String?

    // login
    @Published var email = ""
    @Published var password = ""
    @Published var code = ""
    @Published var needsCode = false
    @Published var rememberMe = true
    @Published var hasSavedLogin = CredentialStore.load() != nil
    @Published var autoSigningIn = false

    // App Store metadata for icons etc, keyed by bundle ID
    @Published var meta: [String: AppMeta] = [:]
    @Published var accountStoreFront = ""

    // search
    @Published var query = ""
    @Published var results: [StoreApp] = []

    // download
    @Published var download = DownloadStatus()
    @Published var files: [URL] = []

    @Published var jitEnabled = JIT.isEnabled
    @Published var ignoreJIT = UserDefaults.standard.bool(forKey: "ignoreJIT") {
        didSet { UserDefaults.standard.set(ignoreJIT, forKey: "ignoreJIT") }
    }

    // on-device installer
    @Published var hasPairing = Installer.hasPairingFile
    @Published var deviceIP = UserDefaults.standard.string(forKey: "deviceIP") ?? "10.7.0.1" {
        didSet { UserDefaults.standard.set(deviceIP, forKey: "deviceIP") }
    }
    @Published var installing: URL?
    @Published var installProgress = 0.0
    @Published var installStage = ""
    @Published var installResult: String?
    @Published var connectionStatus: String?

    private var poller: Timer?

    var canUseStore: Bool { jitEnabled || ignoreJIT }

    private func run<T>(_ work: @escaping () -> T) async -> T {
        await Task.detached(priority: .userInitiated) { work() }.value
    }

    func start() async {
        jitEnabled = JIT.isEnabled
        let r = await run { Core.initialise() }
        guard r.ok else { message = r.error; return }
        ready = true
        await refreshAccount()
        refreshFiles()
        if let saved = CredentialStore.load(), email.isEmpty { email = saved.email }
        await autoSignIn()
    }

    /// Signs back in with the saved Apple ID when ipatool's session is gone.
    func autoSignIn() async {
        guard !signedIn, canUseStore, let saved = CredentialStore.load() else { return }
        autoSigningIn = true
        email = saved.email
        password = saved.password
        await login()
        autoSigningIn = false
    }

    func refreshAccount() async {
        let r = await run { Core.account() }
        signedIn = (r["signedIn"] as? Bool) ?? false
        let acc = r["account"] as? [String: Any]
        accountName = acc?["name"] as? String ?? ""
        accountEmail = acc?["email"] as? String ?? ""
        accountStoreFront = acc?["storeFront"] as? String ?? ""
    }

    func login() async {
        guard canUseStore else { message = "Enable JIT first (see the banner)."; return }
        busy = true; message = nil
        let (e, p, c) = (email, password, needsCode ? code : "")
        let r = await run { Core.login(email: e, password: p, code: c) }
        busy = false
        if r.ok {
            if rememberMe {
                CredentialStore.save(.init(email: e, password: p))
                hasSavedLogin = true
            }
            password = ""; code = ""; needsCode = false
            await refreshAccount()
        } else if (r["needsCode"] as? Bool) == true {
            needsCode = true
            message = r.error
        } else {
            message = r.error
        }
    }

    func logout() async {
        busy = true
        _ = await run { Core.logout() }
        CredentialStore.clear()
        hasSavedLogin = false
        password = ""
        busy = false
        results = []
        await refreshAccount()
    }

    func search() async {
        let term = query.trimmingCharacters(in: .whitespaces)
        guard !term.isEmpty, canUseStore else { return }
        busy = true; message = nil
        let r = await run { Core.search(term) }
        busy = false
        if r.ok {
            results = ((r["apps"] as? [[String: Any]]) ?? []).compactMap(StoreApp.init)
            if results.isEmpty { message = "No results." }
            await loadMeta(results.map(\.bundleID))
        } else {
            message = r.error
        }
    }

    func versions(for app: StoreApp) async -> (ids: [String], latest: String, error: String?) {
        let r = await run { Core.versions(bundleID: app.bundleID) }
        guard r.ok else { return ([], "", r.error) }
        return ((r["versions"] as? [String]) ?? [], r["latest"] as? String ?? "", nil)
    }

    /// Real version number + release date for a version ID, cached on disk (they never change).
    struct VersionInfo: Codable, Hashable { let version: String; let date: Date? }
    enum VersionInfoResult { case info(VersionInfo), needsLicense(String), failed(String) }

    @Published var versionInfo: [String: VersionInfo] = {
        guard let d = UserDefaults.standard.data(forKey: "versionInfoCache"),
              let m = try? JSONDecoder().decode([String: VersionInfo].self, from: d) else { return [:] }
        return m
    }()

    static func versionKey(_ bundleID: String, _ versionID: String) -> String { bundleID + "#" + versionID }

    func fetchVersionInfo(bundleID: String, versionID: String) async -> VersionInfoResult {
        let key = Self.versionKey(bundleID, versionID)
        if let hit = versionInfo[key] { return .info(hit) }
        let r = await run { Core.versionInfo(bundleID: bundleID, versionID: versionID) }
        guard r.ok else {
            if (r["needsLicense"] as? Bool) == true { return .needsLicense(r.error ?? "Download the app once first.") }
            return .failed(r.error ?? "Lookup failed")
        }
        let dateText = r["date"] as? String ?? ""
        let info = VersionInfo(version: r["version"] as? String ?? "",
                               date: dateText.isEmpty ? nil : ISO8601DateFormatter().date(from: dateText))
        versionInfo[key] = info
        if let d = try? JSONEncoder().encode(versionInfo) { UserDefaults.standard.set(d, forKey: "versionInfoCache") }
        return .info(info)
    }

    func startDownload(_ app: StoreApp, versionID: String = "") async {
        guard canUseStore else { message = "Enable JIT first (see the banner)."; return }
        message = nil
        let dir = Core.ipaFolder
        let r = await run { Core.download(bundleID: app.bundleID, versionID: versionID, to: dir) }
        guard r.ok else { message = r.error; return }
        download = DownloadStatus()
        download.state = "preparing"
        download.name = app.name
        download.bundleID = app.bundleID
        startPolling()
    }

    func cancelDownload() {
        Task { await run { Core.cancel() } }
    }

    func clearDownload() {
        Core.resetStatus()
        download = DownloadStatus()
    }

    private func startPolling() {
        poller?.invalidate()
        poller = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
    }

    private func poll() {
        let s = DownloadStatus(Core.status())
        download = s
        if !s.isActive {
            poller?.invalidate(); poller = nil
            refreshFiles()
        }
    }

    func loadMeta(_ bundleIDs: [String]) async {
        let found = await MetaCache.shared.fetch(bundleIDs: bundleIDs)
        meta.merge(found) { _, new in new }
    }

    func forgetSavedLogin() {
        CredentialStore.clear()
        hasSavedLogin = false
    }

    /// "com.foo.bar_1.2.3.ipa" -> "com.foo.bar"
    static func bundleID(fromFile url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        guard let i = base.lastIndex(of: "_") else { return base }
        return String(base[..<i])
    }

    static func version(fromFile url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        guard let i = base.lastIndex(of: "_") else { return "" }
        return String(base[base.index(after: i)...])
    }

    func refreshFiles() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: Core.ipaFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        files = urls.filter { $0.pathExtension == "ipa" }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        let ids = files.map(Self.bundleID(fromFile:))
        Task { await loadMeta(ids) }
    }

    func importPairing(_ url: URL) {
        do {
            try Installer.importPairing(from: url)
            hasPairing = true
            connectionStatus = "Pairing file imported."
        } catch {
            connectionStatus = error.localizedDescription
        }
    }

    func removePairing() {
        Installer.removePairing()
        hasPairing = false
        connectionStatus = nil
    }

    func testConnection() async {
        connectionStatus = "Connecting…"
        let ip = deviceIP
        let result: Result<String, Error> = await run {
            do { return .success(try Installer.check(ip: ip)) } catch { return .failure(error) }
        }
        switch result {
        case .success(let ip):
            deviceIP = ip
            connectionStatus = "Connected to iOS installer at \(ip) ✓"
        case .failure(let e):
            connectionStatus = e.localizedDescription
        }
    }

    func install(_ url: URL) async {
        guard installing == nil else { return }
        installing = url
        installProgress = 0
        installStage = "Connecting"
        installResult = nil
        let ip = deviceIP
        let bid = Self.bundleID(fromFile: url)
        let result: Result<Void, Error> = await run {
            do {
                // Find a working address first (10.7.0.1 / .2), then install.
                let good = try Installer.check(ip: ip)
                try Installer.install(ipa: url, ip: good, bundleID: bid) { f, stage in
                    Task { @MainActor in
                        self.installProgress = f
                        self.installStage = stage
                    }
                }
                return .success(())
            } catch { return .failure(error) }
        }
        installing = nil
        switch result {
        case .success:
            installResult = "Installed! Look for it on your Home Screen."
        case .failure(let e):
            installResult = e.localizedDescription
        }
    }

    func delete(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        refreshFiles()
    }
}
