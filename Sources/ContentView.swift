import SwiftUI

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
            .overlay { if vm.busy { ProgressView(vm.busyLabel).padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12)) } }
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
                Text("Signs in to Apple's store directly. Credentials are sent only to Apple and kept in memory for this session — nothing is stored or sent anywhere else.")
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
            Picker("Country", selection: $vm.country) {
                ForEach(["GB", "US", "IE", "DE", "FR", "JP"], id: \.self) { Text($0) }
            }
            Button("Search") { Task { await vm.search() } }
                .disabled(vm.query.isEmpty || vm.busy)
        }
    }

    @ViewBuilder private var resultsSection: some View {
        if !vm.results.isEmpty {
            Section("Results") {
                Toggle("Splice purchase info (installable IPA)", isOn: $vm.splicePurchaseInfo)
                ForEach(vm.results) { item in
                    Button { Task { await vm.download(item) } } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).font(.headline)
                            Text("\(item.bundleId) · v\(item.version)")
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
    @Published var country = "GB"
    @Published var splicePurchaseInfo = true

    @Published var account: StoreAccount?
    @Published var results: [AppStoreItem] = []
    @Published var finishedIPA: URL?

    @Published var busy = false
    @Published var busyLabel = ""
    @Published var errorMessage: String?

    private let client = StoreClient()

    func signIn() async {
        await run("Signing in…") {
            do {
                let acct = try await client.authenticate(
                    appleId: appleId,
                    password: password,
                    mfaCode: awaitingCode ? mfaCode : nil)
                account = acct
                awaitingCode = false
                password = ""; mfaCode = ""   // don't keep them around
            } catch StoreError.needsTwoFactor {
                awaitingCode = true
                errorMessage = StoreError.needsTwoFactor.errorDescription
            }
        }
    }

    func signOut() {
        account = nil; results = []; finishedIPA = nil; awaitingCode = false
    }

    func search() async {
        await run("Searching…") {
            results = try await client.lookup(query: query, country: country)
        }
    }

    func download(_ item: AppStoreItem) async {
        guard let account else { return }
        finishedIPA = nil
        await run("Requesting…") {
            let info = try await client.requestDownload(account: account, adamId: item.id)
            busyLabel = "Downloading 0%"
            let ipa = try await IPAWriter.download(
                info,
                appName: item.name,
                splicePurchaseInfo: splicePurchaseInfo,
                progress: { p in Task { @MainActor in self.busyLabel = "Downloading \(Int(p * 100))%" } })
            finishedIPA = ipa
        }
    }

    private func run(_ label: String, _ work: () async throws -> Void) async {
        busy = true; busyLabel = label; errorMessage = nil
        defer { busy = false }
        do { try await work() }
        catch let e as StoreError { if case .needsTwoFactor = e {} else { errorMessage = e.errorDescription } }
        catch { errorMessage = error.localizedDescription }
    }
}
