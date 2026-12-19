import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Theme

enum Theme {
    static let accent = Color(red: 0.42, green: 0.36, blue: 0.98)
    static let accent2 = Color(red: 0.78, green: 0.33, blue: 0.95)
    static let gradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
}

struct GradientButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? .subheadline.bold() : .headline)
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 16 : 20)
            .padding(.vertical, compact ? 7 : 14)
            .frame(maxWidth: compact ? nil : .infinity)
            .background(Theme.gradient, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct AppIconView: View {
    let url: URL?
    var size: CGFloat = 56
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        Group {
            if let url {
                AsyncImage(url: url) { phase in
                    if let img = phase.image { img.resizable().scaledToFill() } else { placeholder }
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
    private var placeholder: some View {
        ZStack {
            Theme.gradient.opacity(0.35)
            Image(systemName: "app.dashed").font(.system(size: size * 0.4)).foregroundStyle(.white.opacity(0.9))
        }
    }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

// MARK: - Root

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        Group {
            if !model.ready {
                SplashView()
            } else if !model.signedIn {
                LoginView()
            } else {
                MainTabs()
            }
        }
        .tint(Theme.accent)
        .environmentObject(model)
        .task { await model.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            let was = model.jitEnabled
            model.jitEnabled = JIT.isEnabled
            if !was && model.jitEnabled { Task { await model.autoSignIn() } }
        }
    }
}

struct SplashView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "arrow.down.app.fill")
                .font(.system(size: 64)).foregroundStyle(Theme.gradient)
            Text("SnoopGet").font(.largeTitle.bold())
            if let m = model.message { Text(m).foregroundStyle(.red).font(.footnote).padding() }
            else { ProgressView() }
        }
    }
}

struct MainTabs: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        TabView {
            NavigationStack { StoreView() }
                .tabItem { Label("Store", systemImage: "bag.fill") }
            NavigationStack { LibraryView() }
                .tabItem { Label("Library", systemImage: "square.stack.3d.up.fill") }
                .badge(model.files.count)
            NavigationStack { AccountView() }
                .tabItem { Label("Account", systemImage: "person.crop.circle.fill") }
        }
        .overlay(alignment: .bottom) { DownloadBar().padding(.bottom, 56) }
        .animation(.easeInOut(duration: 0.25), value: model.download.state)
    }
}

// MARK: - JIT banner

struct JITBanner: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        if !model.jitEnabled {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "bolt.slash.fill").font(.title2).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("JIT is off").font(.headline)
                    Text("Open SnoopGet from StikDebug, SideStore or LiveContainer with JIT to sign in and download.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Try anyway (may crash)", isOn: $model.ignoreJIT).font(.footnote).tint(.orange)
                }
            }
            .padding(14)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

// MARK: - Login

struct LoginView: View {
    @EnvironmentObject var model: AppModel
    @FocusState private var focus: Field?
    enum Field { case email, password, code }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.app.fill")
                        .font(.system(size: 72)).foregroundStyle(Theme.gradient)
                        .padding(.top, 40)
                    Text("SnoopGet").font(.largeTitle.bold())
                    Text("Download the IPAs you own, right on your iPhone.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }

                JITBanner()

                if model.autoSigningIn {
                    Card {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Signing in as \(model.email)…").font(.subheadline)
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        field(icon: "envelope.fill") {
                            TextField("Apple ID email", text: $model.email)
                                .textContentType(.username).keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .focused($focus, equals: .email)
                                .submitLabel(.next).onSubmit { focus = .password }
                        }
                        field(icon: "lock.fill") {
                            SecureField("Password", text: $model.password)
                                .textContentType(.password)
                                .focused($focus, equals: .password)
                                .submitLabel(.go).onSubmit { signIn() }
                        }
                        if model.needsCode {
                            field(icon: "number") {
                                TextField("6-digit code", text: $model.code)
                                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
                                    .focused($focus, equals: .code)
                            }
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        Toggle("Stay signed in", isOn: $model.rememberMe)
                            .font(.subheadline).padding(.horizontal, 4)
                    }

                    Button(action: signIn) {
                        HStack {
                            if model.busy { ProgressView().tint(.white) }
                            Text(model.needsCode ? "Verify" : "Sign In")
                        }
                    }
                    .buttonStyle(GradientButtonStyle())
                    .disabled(model.email.isEmpty || model.password.isEmpty || model.busy || !model.canUseStore)
                    .opacity(model.email.isEmpty || model.password.isEmpty || !model.canUseStore ? 0.5 : 1)
                }

                if let m = model.message {
                    Text(m).font(.footnote).foregroundStyle(model.needsCode ? Color.secondary : .red)
                        .multilineTextAlignment(.center).textSelection(.enabled)
                }

                Text("Your Apple ID is sent only to Apple. With \"Stay signed in\" it's kept on this device so SnoopGet can sign you back in automatically.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding(.top, 8)
            }
            .padding(.horizontal, 24)
            .animation(.spring(response: 0.3, dampingFraction: 0.85), value: model.needsCode)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .onChange(of: model.needsCode) { if $0 { focus = .code } }
    }

    private func signIn() { Task { await model.login() } }

    private func field<C: View>(icon: String, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 22)
            c()
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Store

struct StoreView: View {
    @EnvironmentObject var model: AppModel
    @State private var selected: StoreApp?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                JITBanner()

                if model.results.isEmpty && !model.busy {
                    emptyState
                }

                if model.busy && model.results.isEmpty {
                    ProgressView().padding(.top, 60)
                }

                ForEach(model.results) { app in
                    Button { selected = app } label: { ResultRow(app: app, meta: model.meta[app.bundleID]) }
                        .buttonStyle(.plain)
                }

                if let m = model.message {
                    Text(m).font(.footnote).foregroundStyle(.red).textSelection(.enabled).padding()
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 90)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Store")
        .toolbar { if model.busy { ProgressView() } }
        .searchable(text: $model.query, prompt: "Apps, or a bundle ID")
        .onSubmit(of: .search) { submit() }
        .sheet(item: $selected) { app in
            NavigationStack { AppDetailView(app: app) }
                .environmentObject(model)
                .presentationDragIndicator(.visible)
        }
    }

    private var looksLikeBundleID: Bool {
        let q = model.query.trimmingCharacters(in: .whitespaces)
        return q.split(separator: ".").count >= 3 && !q.contains(" ")
    }

    private func submit() {
        let q = model.query.trimmingCharacters(in: .whitespaces)
        if looksLikeBundleID { selected = StoreApp(bundleID: q) } else { Task { await model.search() } }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass.circle.fill")
                .font(.system(size: 64)).foregroundStyle(Theme.gradient)
            Text("Find an app").font(.title2.bold())
            Text("Search by name, or type a bundle ID like com.example.app to go straight to it.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(.top, 70).padding(.horizontal, 30)
    }
}

struct ResultRow: View {
    let app: StoreApp
    let meta: AppMeta?
    var body: some View {
        HStack(spacing: 14) {
            AppIconView(url: meta?.artwork, size: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.headline).lineLimit(1)
                Text(meta?.seller ?? app.bundleID).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 8) {
                    if let r = meta?.rating, r > 0 {
                        Label(String(format: "%.1f", r), systemImage: "star.fill").foregroundStyle(.orange)
                    }
                    if !app.version.isEmpty { Text("v\(app.version)") }
                    if let s = meta?.sizeBytes { Text(formatBytes(s)) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Text(app.price > 0 ? (meta?.priceText ?? "Paid") : "GET")
                .font(.subheadline.bold())
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Theme.accent.opacity(0.12), in: Capsule())
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - App detail

struct AppDetailView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let app: StoreApp

    @State private var versions: [String] = []
    @State private var latest = ""
    @State private var loadingVersions = false
    @State private var versionError: String?
    @State private var infoNote: String?
    @State private var infoLoading: String?

    private var meta: AppMeta? { model.meta[app.bundleID] }
    private var name: String { app.name == app.bundleID ? (meta?.name ?? app.name) : app.name }
    /// Apple's numeric App Store ID (trackId / adamId). Search results carry it;
    /// a bundle-ID jump gets it from the iTunes lookup instead.
    private var storeID: Int64? { app.id != 0 ? app.id : meta?.trackID }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top, spacing: 16) {
                    AppIconView(url: meta?.artwork, size: 108)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(name).font(.title2.bold()).lineLimit(3)
                        if let s = meta?.seller { Text(s).foregroundStyle(.secondary) }
                        Spacer(minLength: 4)
                        Button { download("") } label: {
                            Label("Download", systemImage: "arrow.down")
                        }
                        .buttonStyle(GradientButtonStyle(compact: true))
                        .disabled(model.download.isActive || !model.canUseStore)
                        .opacity(model.download.isActive || !model.canUseStore ? 0.5 : 1)
                    }
                }

                stats

                if app.price > 0 {
                    Label("Paid app – downloads only if it's in your purchase history.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        CopyableIDRow(label: "App Store ID", value: storeID.map(String.init) ?? "",
                                      placeholder: "–")
                        Divider()
                        CopyableIDRow(label: "Version", value: meta?.version ?? app.version, placeholder: "–")
                        Divider()
                        CopyableIDRow(label: "Bundle ID", value: app.bundleID, placeholder: "–")
                    }
                }

                versionsCard
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Done") { dismiss() } }
        .task { await model.loadMeta([app.bundleID]) }
        .task(id: versions) { if !versions.isEmpty { await loadVersionDetails() } }
    }

    private var stats: some View {
        HStack(spacing: 0) {
            stat(top: meta?.rating.map { String(format: "%.1f ★", $0) } ?? "–",
                 bottom: meta?.ratingCount.map { "\($0.formatted()) ratings" } ?? "Rating")
            Divider().frame(height: 34)
            stat(top: (meta?.version ?? app.version).isEmpty ? "–" : (meta?.version ?? app.version), bottom: "Version")
            Divider().frame(height: 34)
            stat(top: meta?.sizeBytes.map(formatBytes) ?? "–", bottom: "Size")
            Divider().frame(height: 34)
            stat(top: meta?.genre ?? "–", bottom: "Category")
        }
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func stat(top: String, bottom: String) -> some View {
        VStack(spacing: 2) {
            Text(top).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7)
            Text(bottom).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var versionsCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Older versions").font(.headline)
                    Spacer()
                    if loadingVersions { ProgressView() }
                }
                if versions.isEmpty {
                    Button("Load version list") { loadVersions() }
                        .disabled(loadingVersions || !model.canUseStore)
                    Text("Shows Apple's version IDs newest first, with each one's version number and release date.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    if let infoNote {
                        Label(infoNote, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(versions, id: \.self) { v in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v).font(.callout.monospacedDigit())
                                    .textSelection(.enabled)
                                    .contextMenu { Button { copyToClipboard(v) } label: { Label("Copy version ID", systemImage: "doc.on.doc") } }
                                versionDetail(v)
                            }
                            if v == latest {
                                Text("LATEST").font(.caption2.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Theme.gradient, in: Capsule())
                            }
                            Spacer()
                            Button { download(v) } label: { Image(systemName: "arrow.down.circle.fill").font(.title2) }
                                .disabled(model.download.isActive)
                        }
                        if v != versions.last { Divider() }
                    }
                }
                if let e = versionError { Text(e).font(.footnote).foregroundStyle(.red) }
            }
        }
    }

    @ViewBuilder
    private func versionDetail(_ v: String) -> some View {
        if let info = model.versionInfo[AppModel.versionKey(app.bundleID, v)] {
            Text([info.version.isEmpty ? nil : "v" + info.version,
                  info.date?.formatted(date: .abbreviated, time: .omitted)]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
        } else if infoLoading == v {
            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Looking up…") }
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func loadVersions() {
        Task {
            loadingVersions = true
            let r = await model.versions(for: app)
            versions = r.ids.reversed(); latest = r.latest; versionError = r.error
            loadingVersions = false
        }
    }

    /// Fills in version numbers one at a time, newest first. Stops when the view
    /// goes away (the .task is cancelled) or Apple says the app isn't owned yet.
    private func loadVersionDetails() async {
        infoNote = nil
        var failures = 0
        for v in versions {
            if Task.isCancelled { break }
            if model.versionInfo[AppModel.versionKey(app.bundleID, v)] != nil { continue }
            infoLoading = v
            let result = await model.fetchVersionInfo(bundleID: app.bundleID, versionID: v)
            infoLoading = nil
            switch result {
            case .info: failures = 0
            case .needsLicense(let msg): infoNote = msg; return
            case .failed(let msg):
                failures += 1
                if failures >= 3 { infoNote = "Couldn't get version numbers: \(msg)"; return }
            }
        }
    }

    private func download(_ v: String) {
        var a = app
        a.name = name
        Task { await model.startDownload(a, versionID: v); dismiss() }
    }
}

// MARK: - Download bar

struct DownloadBar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let d = model.download
        if d.state != "idle" {
            HStack(spacing: 12) {
                AppIconView(url: model.meta[d.bundleID]?.artwork, size: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(d.name.isEmpty ? d.bundleID : d.name).font(.subheadline.bold()).lineLimit(1)
                    switch d.state {
                    case "downloading":
                        ProgressView(value: d.fraction).tint(Theme.accent)
                        Text(d.total > 1 ? "\(formatBytes(d.bytes)) of \(formatBytes(d.total))" : "Starting…")
                            .font(.caption2).foregroundStyle(.secondary)
                    case "preparing":
                        Text("Asking Apple…").font(.caption).foregroundStyle(.secondary)
                    case "finishing":
                        Text("Adding licence…").font(.caption).foregroundStyle(.secondary)
                    case "done":
                        Text("Saved to Library").font(.caption).foregroundStyle(.green)
                    case "cancelled":
                        Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                    default:
                        Text(d.error).font(.caption).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
                if d.isActive {
                    Button { model.cancelDownload() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                        .foregroundStyle(.secondary)
                } else {
                    if d.state == "done", !d.path.isEmpty {
                        ShareLink(item: URL(fileURLWithPath: d.path)) { Image(systemName: "square.and.arrow.up").font(.title3) }
                    }
                    Button { withAnimation { model.clearDownload() } } label: { Image(systemName: "xmark").font(.headline) }
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
            .padding(.horizontal, 12)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .task { await model.loadMeta([d.bundleID]) }
        }
    }
}

// MARK: - Library

struct LibraryView: View {
    @EnvironmentObject var model: AppModel
    @State private var needPairing = false

    var body: some View {
        List {
            if model.files.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "shippingbox.fill").font(.system(size: 54)).foregroundStyle(Theme.gradient)
                    Text("No IPAs yet").font(.title3.bold())
                    Text("Downloads appear here and in Files → On My iPhone → SnoopGet → IPAs.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity).padding(.vertical, 40)
                .listRowBackground(Color.clear)
            }
            ForEach(model.files, id: \.self) { url in
                let bid = AppModel.bundleID(fromFile: url)
                let m = model.meta[bid]
                HStack(spacing: 12) {
                    AppIconView(url: m?.artwork, size: 50)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(m?.name ?? bid).font(.headline).lineLimit(1)
                        Text("\(AppModel.version(fromFile: url)) · \(size(url))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(bid).font(.caption2.monospaced()).foregroundStyle(.tertiary).lineLimit(1)
                    }
                    Spacer()
                    if model.installing == url {
                        ProgressView(value: model.installProgress).progressViewStyle(.circular).tint(Theme.accent)
                    } else {
                        Button {
                            if model.hasPairing { Task { await model.install(url) } } else { needPairing = true }
                        } label: {
                            Text("INSTALL").font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(Theme.gradient, in: Capsule())
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.installing != nil)
                    }
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
                .swipeActions { Button("Delete", role: .destructive) { model.delete(url) } }
                .contextMenu {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                    Button(role: .destructive) { model.delete(url) } label: { Label("Delete", systemImage: "trash") }
                }
            }
        }
        .navigationTitle("Library")
        .safeAreaInset(edge: .top) { installBanner }
        .alert("Set up installing first", isPresented: $needPairing) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Go to Account → Install on this iPhone and import your pairing file (the same one StikDebug/SideStore uses). Keep LocalDevVPN or StikDebug's VPN on while installing.")
        }
        .refreshable { model.refreshFiles() }
        .onAppear { model.refreshFiles() }
        .safeAreaInset(edge: .bottom) { Color.clear.frame(height: model.download.state == "idle" ? 0 : 80) }
    }

    private func size(_ url: URL) -> String {
        formatBytes(Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
    }

    @ViewBuilder private var installBanner: some View {
        if model.installing != nil {
            HStack(spacing: 10) {
                ProgressView(value: model.installProgress).tint(Theme.accent)
                Text("\(model.installStage) \(Int(model.installProgress * 100))%")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal)
        } else if let r = model.installResult {
            HStack(alignment: .top) {
                Image(systemName: r.hasPrefix("Installed") ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(r.hasPrefix("Installed") ? .green : .orange)
                Text(r).font(.caption).textSelection(.enabled)
                Spacer()
                Button { model.installResult = nil } label: { Image(systemName: "xmark") }.foregroundStyle(.secondary)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal)
        }
    }
}

// MARK: - Account

struct AccountView: View {
    @EnvironmentObject var model: AppModel
    @State private var confirmSignOut = false
    @State private var importing = false

    private var initials: String {
        let src = model.accountName.isEmpty ? model.accountEmail : model.accountName
        return src.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Text(initials.isEmpty ? "?" : initials)
                        .font(.title2.bold()).foregroundStyle(.white)
                        .frame(width: 60, height: 60)
                        .background(Theme.gradient, in: Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.accountName.isEmpty ? "Apple ID" : model.accountName).font(.headline)
                        Text(model.accountEmail).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 6)
            }

            Section("Status") {
                row("JIT", value: model.jitEnabled ? "On" : "Off", color: model.jitEnabled ? .green : .orange)
                row("Stay signed in", value: model.hasSavedLogin ? "Saved" : "Off", color: model.hasSavedLogin ? .green : .secondary)
                row("Downloads", value: "\(model.files.count)", color: .secondary)
            }

            Section {
                row("Pairing file", value: model.hasPairing ? "Imported" : "Missing", color: model.hasPairing ? .green : .orange)
                Button(model.hasPairing ? "Replace pairing file" : "Import pairing file") { importing = true }
                HStack {
                    Text("Device address")
                    TextField("10.7.0.1", text: $model.deviceIP)
                        .multilineTextAlignment(.trailing).keyboardType(.decimalPad)
                        .foregroundStyle(.secondary)
                }
                Button("Test connection") { Task { await model.testConnection() } }
                    .disabled(!model.hasPairing)
                if let s = model.connectionStatus {
                    Text(s).font(.footnote).foregroundStyle(s.contains("✓") || s.hasPrefix("Pairing") ? .green : .secondary)
                        .textSelection(.enabled)
                }
                if model.hasPairing {
                    Button("Remove pairing file", role: .destructive) { model.removePairing() }
                }
            } header: {
                Text("Install on this iPhone")
            } footer: {
                Text("Installs downloaded IPAs through iOS's own installer, like iMazing does from a PC. Use the same pairing file as StikDebug or SideStore, and keep LocalDevVPN (or StikDebug's VPN) connected. The App Store must be signed in to the Apple ID that downloaded the app.")
            }

            Section {
                if model.hasSavedLogin {
                    Button("Forget saved password") { model.forgetSavedLogin() }
                }
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
            } footer: {
                Text("Signing out also removes the saved password from this device.")
            }

            Section("About") {
                row("Engine", value: "ipatool", color: .secondary)
                row("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "", color: .secondary)
            }
        }
        .navigationTitle("Account")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
            if case .success(let url) = result { model.importPairing(url) }
        }
        .confirmationDialog("Sign out of \(model.accountEmail)?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { Task { await model.logout() } }
        }
    }

    private func row(_ title: String, value: String, color: Color) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(color) }
    }
}


// MARK: - Copyable IDs

func copyToClipboard(_ text: String) {
    UIPasteboard.general.string = text
    UINotificationFeedbackGenerator().notificationOccurred(.success)
}

struct CopyableIDRow: View {
    let label: String
    let value: String
    let placeholder: String
    @State private var copied = false

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(value.isEmpty ? placeholder : value)
                    .font(.callout.monospaced())
                    .foregroundStyle(value.isEmpty ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            if !value.isEmpty {
                Button {
                    copyToClipboard(value)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark.circle.fill" : "doc.on.doc")
                        .font(.body)
                        .foregroundStyle(copied ? .green : Theme.accent)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy \(label)")
            }
        }
    }
}
