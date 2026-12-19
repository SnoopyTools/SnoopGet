import Foundation

/// Public App Store metadata (icon, seller, size, rating) from Apple's
/// iTunes Lookup API. Only used for display; downloads go through ipatool.
struct AppMeta: Codable, Hashable {
    var artwork: URL?
    var seller: String?
    var genre: String?
    var sizeBytes: Int64?
    var rating: Double?
    var ratingCount: Int?
    var priceText: String?
    var version: String?
    var name: String?
    var trackID: Int64?
}

actor MetaCache {
    static let shared = MetaCache()
    private var byBundle: [String: AppMeta] = [:]
    private var missing: Set<String> = []

    private static var country: String {
        (Locale.current.region?.identifier ?? "US").lowercased()
    }

    func cached(_ bundleID: String) -> AppMeta? { byBundle[bundleID] }

    /// Looks up many apps in one request (by bundle ID).
    func fetch(bundleIDs: [String]) async -> [String: AppMeta] {
        let need = bundleIDs.filter { byBundle[$0] == nil && !missing.contains($0) }
        if !need.isEmpty {
            for chunk in stride(from: 0, to: need.count, by: 40).map({ Array(need[$0..<min($0 + 40, need.count)]) }) {
                for country in [Self.country, "us"] {
                    let remaining = chunk.filter { byBundle[$0] == nil }
                    if remaining.isEmpty { break }
                    await lookup(remaining, country: country)
                }
            }
            for b in need where byBundle[b] == nil { missing.insert(b) }
        }
        var out: [String: AppMeta] = [:]
        for b in bundleIDs { if let m = byBundle[b] { out[b] = m } }
        return out
    }

    private func lookup(_ ids: [String], country: String) async {
        var c = URLComponents(string: "https://itunes.apple.com/lookup")!
        c.queryItems = [
            .init(name: "bundleId", value: ids.joined(separator: ",")),
            .init(name: "country", value: country),
            .init(name: "entity", value: "software"),
        ]
        guard let url = c.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return }
        for r in results {
            guard let bid = r["bundleId"] as? String else { continue }
            let art = (r["artworkUrl512"] as? String) ?? (r["artworkUrl100"] as? String)
            byBundle[bid] = AppMeta(
                artwork: art.flatMap(URL.init(string:)),
                seller: r["sellerName"] as? String ?? r["artistName"] as? String,
                genre: r["primaryGenreName"] as? String,
                sizeBytes: Int64(r["fileSizeBytes"] as? String ?? ""),
                rating: (r["averageUserRating"] as? NSNumber)?.doubleValue,
                ratingCount: (r["userRatingCount"] as? NSNumber)?.intValue,
                priceText: r["formattedPrice"] as? String,
                version: r["version"] as? String,
                name: r["trackName"] as? String,
                trackID: (r["trackId"] as? NSNumber)?.int64Value
            )
        }
    }
}
