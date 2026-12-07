import Foundation

/// A signed-in iTunes/App Store account session.
struct StoreAccount {
    var dsPersonId: String
    var passwordToken: String
    /// Regional storefront host Apple redirected us to, e.g. "p25-buy.itunes.apple.com".
    /// Download requests must go to the same host the auth landed on.
    var storefrontHost: String
}

/// The result of a successful download-product request.
struct DownloadInfo {
    var downloadURL: URL
    /// FairPlay "sinf" blobs keyed by their id. These get spliced into the IPA's
    /// SC_Info folder so the IPA is a valid *purchased* copy. They do NOT decrypt it.
    var sinfs: [SinfEntry]
    /// Raw metadata dict Apple returns; used to build iTunesMetadata.plist.
    var metadata: [String: Any]
    var bundleShortVersion: String?
}

struct SinfEntry {
    var id: Int
    var data: Data
}

/// Public iTunes lookup result (used to resolve a bundle id / name -> numeric adamId).
struct AppStoreItem: Identifiable {
    var id: Int            // trackId == salableAdamId
    var bundleId: String
    var name: String
    var version: String
    var artworkURL: URL?
}

enum StoreError: LocalizedError {
    case needsTwoFactor
    case badCredentials(String)
    case licenseRequired          // app not in your purchase history
    case notFound
    case server(String)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .needsTwoFactor:      return "A 2FA code is required. Enter the code sent to your trusted device and try again."
        case .badCredentials(let m): return m.isEmpty ? "Incorrect Apple ID or password." : m
        case .licenseRequired:     return "This app isn't in your purchase history. Get it (free) in the App Store once, then retry."
        case .notFound:            return "App not found for that bundle id / name."
        case .server(let m):       return "Store error: \(m)"
        case .malformedResponse:   return "Unexpected response from Apple's servers."
        }
    }
}
