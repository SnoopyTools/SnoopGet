import SwiftUI
import ApplePackage

struct ContentView: View {
    @StateObject private var vm = StoreViewModel()

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                if vm.account != nil {
                    searchSection
                    resultsSection
                }
                if let ipa = vm.finishedIPA {
                    Section("Done") {
                        Label(ipa.lastPathComponent, systemImage: "doc.zipper")
                        ShareLink("Export / save IPA", item: ipa)
                    }
                }
                if let error = vm.errorMessage {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("SnoopGet")
            .overlay {
                if vm.busy {
                    ProgressView(vm.busyLabel)
                        .padding()
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    @ViewBuilder private var accountSection: some View {
        if vm.account == nil {
            Section("Apple ID") {
                TextField("Apple ID email", text: $vm.appleId)
                    .textContentType(.username).keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("Password", text: $vm.password)
                if vm.awaitingCode {
                    TextField("2FA code", text: $vm.mfaCode)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                }
                Button(vm.awaitingCode ? "Verify code" : "Sign in") {
                    Task { await vm.signIn() }
                }
                .disabled(vm.appleId.isEmpty || vm.password.isEmpty || vm.busy)
            }
            Section {
                Text("Signs in to Apple's store directly (SAP-signed, via ApplePackage). Credentials are sent only to Apple and kept in memory for this session.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Section("Account") {
                Label("Signed in", systemImage: "checkmark.seal.fill").foregroundStyle(.green)
                Button("Sign out", role: .destructive) { vm.signOut() }
            }
        }
    }

    private var searchSection: some View {
        Section("Find app") {
            TextField("Bundle id or app name", text: $vm.query)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Search") { Task { await vm.search() } }
                .disabled(vm.query.isEmpty || vm.busy)
        }
    }

    @ViewBuilder private var resultsSection: some View {
        if !vm.results.isEmpty {
            Section("Results") {
                Toggle("Splice purchase info (installable IPA)", isOn: $vm.splicePurchaseInfo)
                ForEach(vm.results) { app in
                    Button { Task { await vm.download(app) } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name).font(.headline)
                            Text("\(app.bundleID) · v\(app.version)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

@MainActor
final class StoreViewModel: ObservableObject {
    @Published var appleId = ""
    @Published var password = ""
    @Published var mfaCode = ""
    @Published var awaitingCode = false

    @Published var query = ""
    @Published var splicePurchaseInfo = true

    @Published var account: ApplePackage.Account?
    @Published var results: [ApplePackage.Software] = []
    @Published var finishedIPA: URL?

    @Published var busy = false
    @Published var busyLabel = ""
    @Published var errorMessage: String?

    // The SAP session must be reused between the password step and the 2FA-code step.
    private var authenticator: ApplePackage.Authenticator?

    private var countryCode: String {
        guard let account else { return "US" }
        return ApplePackage.Configuration.countryCode(for: account.store) ?? "US"
    }

    func signIn() async {
        await run("Signing in…") {
            do {
                let session: ApplePackage.Authenticator
                if let authenticator {
                    session = authenticator
                } else {
                    session = try await ApplePackage.Authenticator()
                    authenticator = session
                }
                let acct = try await session.authenticate(
                    email: appleId,
                    password: password,
                    code: awaitingCode ? mfaCode : "")
                account = acct
                awaitingCode = false
                authenticator = nil
                password = ""; mfaCode = ""
            } catch ApplePackage.AuthenticationError.verificationCodeRequired {
                awaitingCode = true
                errorMessage = "Enter the 6-digit code sent to your trusted device, then tap Verify."
            }
        }
    }

    func signOut() {
        account = nil; results = []; finishedIPA = nil
        awaitingCode = false; authenticator = nil
    }

    func search() async {
        await run("Searching…") {
            // Try an exact bundle-id lookup first, else a term search.
            if query.contains("."), !query.contains(" "),
               let app = try? await ApplePackage.Lookup.lookup(bundleID: query, countryCode: countryCode) {
                results = [app]
            } else {
                results = try await ApplePackage.Searcher.search(
                    term: query, countryCode: countryCode, limit: 20, entityType: .iPhone)
            }
        }
    }

    func download(_ app: ApplePackage.Software) async {
        guard var acct = account else { return }
        finishedIPA = nil
        await run("Requesting…") {
            let output = try await ApplePackage.Download.download(
                account: &acct, app: app, entityType: .iPhone)
            account = acct   // token may have rotated

            busyLabel = "Downloading…"
            let ipaURL = try await fetchToDocuments(
                urlString: output.downloadURL,
                name: app.name,
                version: output.bundleShortVersionString)

            if splicePurchaseInfo {
                busyLabel = "Finalizing…"
                try await ApplePackage.SignatureInjector.inject(
                    sinfs: output.sinfs,
                    iTunesMetadata: output.iTunesMetadata,
                    into: ipaURL.path)
            }
            finishedIPA = ipaURL
        }
    }

    private func fetchToDocuments(urlString: String, name: String, version: String) async throws -> URL {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        let (tempURL, _) = try await URLSession.shared.download(from: url)
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let safeName = name.replacingOccurrences(of: "/", with: "_")
        let dest = docs.appendingPathComponent("\(safeName)_\(version).ipa")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
        return dest
    }

    private func run(_ label: String, _ work: () async throws -> Void) async {
        busy = true; busyLabel = label; errorMessage = nil
        defer { busy = false }
        do { try await work() }
        catch { errorMessage = errorMessage ?? error.localizedDescription }
    }
}
