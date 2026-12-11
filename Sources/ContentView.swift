import SwiftUI

struct ContentView: View {
    @StateObject private var model = AppModel()

    var body: some View {
        TabView {
            NavigationStack { StoreView() }
                .tabItem { Label("Store", systemImage: "magnifyingglass") }
            NavigationStack { FilesView() }
                .tabItem { Label("IPAs", systemImage: "doc.zipper") }
        }
        .environmentObject(model)
        .task { await model.start() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.jitEnabled = JIT.isEnabled
        }
    }
}

// MARK: - JIT banner

struct JITBanner: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        if !model.jitEnabled {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Label("JIT is off", systemImage: "bolt.slash.fill")
                        .font(.headline).foregroundStyle(.orange)
                    Text("SnoopGet signs Apple's requests the same way ipatool does, which needs JIT. Launch it with JIT from StikJIT, SideStore or LiveContainer (\"Launch with JIT\"), then come back.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Try anyway (may crash)", isOn: $model.ignoreJIT)
                        .font(.footnote)
                }
            }
        }
    }
}

// MARK: - Store tab

struct StoreView: View {
    @EnvironmentObject var model: AppModel
    @State private var manualBundle = ""
    @State private var selected: StoreApp?

    var body: some View {
        Form {
            JITBanner()

            if !model.ready {
                Section { ProgressView("Starting…") }
            } else if !model.signedIn {
                loginSection
            } else {
                DownloadCard()
                Section("Search the App Store") {
                    HStack {
                        TextField("App name", text: $model.query)
                            .submitLabel(.search)
                            .onSubmit { Task { await model.search() } }
                        Button("Go") { Task { await model.search() } }
                            .disabled(model.query.isEmpty || model.busy || !model.canUseStore)
                    }
                    HStack {
                        TextField("…or a bundle ID", text: $manualBundle)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Open") { selected = StoreApp(bundleID: manualBundle.trimmingCharacters(in: .whitespaces)) }
                            .disabled(manualBundle.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                if !model.results.isEmpty {
                    Section("Results") {
                        ForEach(model.results) { app in
                            Button { selected = app } label: { AppRow(app: app) }
                                .foregroundStyle(.primary)
                        }
                    }
                }
            }

            if let msg = model.message {
                Section { Text(msg).foregroundStyle(.red).font(.footnote).textSelection(.enabled) }
            }
        }
        .navigationTitle("SnoopGet")
        .toolbar {
            if model.signedIn {
                Menu {
                    Text(model.accountName.isEmpty ? model.accountEmail : "\(model.accountName)\n\(model.accountEmail)")
                    Button("Sign out", role: .destructive) { Task { await model.logout() } }
                } label: { Image(systemName: "person.crop.circle") }
            }
        }
        .overlay {
            if model.busy {
                ProgressView().padding(24)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .sheet(item: $selected) { app in
            NavigationStack { AppDetailView(app: app) }.environmentObject(model)
        }
    }

    private var loginSection: some View {
        Section {
            TextField("Apple ID email", text: $model.email)
                .textContentType(.username).keyboardType(.emailAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Password", text: $model.password)
                .textContentType(.password)
            if model.needsCode {
                TextField("2FA code", text: $model.code)
                    .keyboardType(.numberPad).textContentType(.oneTimeCode)
            }
            Button(model.needsCode ? "Verify code" : "Sign in") { Task { await model.login() } }
                .disabled(model.email.isEmpty || model.password.isEmpty || model.busy || !model.canUseStore)
        } header: {
            Text("Apple ID")
        } footer: {
            Text("Sent only to Apple. Saved in this app's sandbox so ipatool can refresh your session. First sign-in downloads ~80 MB of Apple signing files once.")
        }
    }
}

struct AppRow: View {
    let app: StoreApp
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(app.name).font(.body)
            Text("\(app.bundleID)\(app.version.isEmpty ? "" : " · \(app.version)")\(app.price > 0 ? String(format: " · %.2f", app.price) : "")")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Download progress

struct DownloadCard: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let d = model.download
        if d.state != "idle" {
            Section("Download") {
                Text(d.name.isEmpty ? d.bundleID : d.name).font(.headline)
                switch d.state {
                case "preparing":
                    ProgressView("Asking Apple…")
                case "downloading":
                    ProgressView(value: d.fraction)
                    Text(d.total > 1 ? "\(bytes(d.bytes)) of \(bytes(d.total))" : "Starting…")
                        .font(.caption).foregroundStyle(.secondary)
                case "finishing":
                    ProgressView("Adding licence…")
                case "done":
                    Label("Saved to IPAs", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if !d.path.isEmpty { ShareLink("Share IPA", item: URL(fileURLWithPath: d.path)) }
                case "cancelled":
                    Text("Cancelled").foregroundStyle(.secondary)
                default:
                    Text(d.error).foregroundStyle(.red).font(.footnote).textSelection(.enabled)
                }
                if d.isActive {
                    Button("Cancel", role: .destructive) { model.cancelDownload() }
                } else {
                    Button("Dismiss") { model.clearDownload() }
                }
            }
        }
    }

    private func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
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

    var body: some View {
        Form {
            Section {
                LabeledContent("Name", value: app.name)
                LabeledContent("Bundle ID", value: app.bundleID)
                if !app.version.isEmpty { LabeledContent("Version", value: app.version) }
                if app.price > 0 {
                    Text("Paid app — only works if it's already in your purchase history.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                Button {
                    Task { await model.startDownload(app); dismiss() }
                } label: { Label("Download latest", systemImage: "arrow.down.circle.fill") }
                .disabled(model.download.isActive || !model.canUseStore)
            }
            Section {
                if versions.isEmpty {
                    Button(loadingVersions ? "Loading versions…" : "Show older versions") {
                        Task {
                            loadingVersions = true
                            let r = await model.versions(for: app)
                            versions = r.ids.reversed(); latest = r.latest; versionError = r.error
                            loadingVersions = false
                        }
                    }
                    .disabled(loadingVersions || !model.canUseStore)
                } else {
                    ForEach(versions, id: \.self) { v in
                        Button {
                            Task { await model.startDownload(app, versionID: v); dismiss() }
                        } label: {
                            HStack {
                                Text(v).monospacedDigit()
                                if v == latest { Spacer(); Text("latest").font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(model.download.isActive)
                    }
                }
                if let e = versionError { Text(e).foregroundStyle(.red).font(.footnote) }
            } header: {
                Text("Versions")
            } footer: {
                Text("These are Apple's version IDs (newest first). The real version number is inside each IPA.")
            }
        }
        .navigationTitle(app.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { Button("Close") { dismiss() } }
    }
}

// MARK: - Files tab

struct FilesView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
            if model.files.isEmpty {
                Text("No IPAs yet. They're also in Files → On My iPhone → SnoopGet → IPAs.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.files, id: \.self) { url in
                HStack {
                    VStack(alignment: .leading) {
                        Text(url.lastPathComponent).font(.callout).lineLimit(2)
                        Text(size(url)).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                        .buttonStyle(.borderless)
                }
                .swipeActions { Button("Delete", role: .destructive) { model.delete(url) } }
            }
        }
        .navigationTitle("IPAs")
        .refreshable { model.refreshFiles() }
        .onAppear { model.refreshFiles() }
    }

    private func size(_ url: URL) -> String {
        let n = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}
