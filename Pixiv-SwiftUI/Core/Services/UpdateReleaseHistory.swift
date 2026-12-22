import Foundation

@MainActor
final class UpdateReleaseHistory {
    static let shared = UpdateReleaseHistory()

    struct Release: Identifiable {
        let id: String
        let version: String
        let notes: String
        let publishedAt: Date?
    }

    struct Snapshot {
        var releases: [Release] = []
        var latestNotes: String?
        var latestPublishedAt: Date?
        var isComplete = false
        fileprivate var nextPage = 1
    }

    private struct CacheKey: Hashable {
        let current: String
        let latest: String
    }

    private struct APIRelease: Decodable {
        let tagName: String
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let publishedAt: Date?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body, draft, prerelease
            case publishedAt = "published_at"
        }
    }

    private struct Version: Comparable {
        let components: [Int]

        init?(_ value: String) {
            let normalized = value.hasPrefix("v") ? String(value.dropFirst()) : value
            let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
            guard !parts.isEmpty else { return nil }
            var components: [Int] = []
            for part in parts {
                guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                      let number = Int(part) else { return nil }
                components.append(number)
            }
            while components.last == 0 {
                components.removeLast()
            }
            self.components = components
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            for index in 0..<max(lhs.components.count, rhs.components.count) {
                let left = index < lhs.components.count ? lhs.components[index] : 0
                let right = index < rhs.components.count ? rhs.components[index] : 0
                if left != right { return left < right }
            }
            return false
        }
    }

    private let session: URLSession
    private var cache: [CacheKey: Snapshot] = [:]

    private convenience init() {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        self.init(session: URLSession(configuration: configuration))
    }

    init(session: URLSession) {
        self.session = session
    }

    func cachedSnapshot(current: String, latest: String) -> Snapshot {
        cache[CacheKey(current: current, latest: latest)] ?? Snapshot()
    }

    func loadNextPage(current: String, latest: String) async throws -> Snapshot {
        let key = CacheKey(current: current, latest: latest)
        var snapshot = cache[key] ?? Snapshot()
        guard !snapshot.isComplete else { return snapshot }
        guard let currentVersion = Version(current), let latestVersion = Version(latest) else {
            throw UpdateCheckerError.noReleaseFound
        }
        let page = snapshot.nextPage
        let endpoint = "https://api.github.com/repos/Eslzzyl/Pixiv-SwiftUI/releases"
        guard let url = URL(string: "\(endpoint)?per_page=100&page=\(page)") else {
            throw UpdateCheckerError.noReleaseFound
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else {
            throw UpdateCheckerError.networkError("Invalid response")
        }
        guard response.statusCode == 200 else {
            throw UpdateCheckerError.networkError("HTTP \(response.statusCode)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let releases = try decoder.decode([APIRelease].self, from: data)
        snapshot = cache[key] ?? snapshot
        guard snapshot.nextPage == page else { return snapshot }
        var knownVersions = Set(snapshot.releases.compactMap { Version($0.version) }.map(\.components))
        for release in releases {
            guard !release.draft, !release.prerelease,
                  let version = Version(release.tagName),
                  version > currentVersion, version <= latestVersion else { continue }
            let body = release.body?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = body.flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "暂无更新日志")
            if version == latestVersion {
                snapshot.latestNotes = notes
                snapshot.latestPublishedAt = release.publishedAt
            } else if knownVersions.insert(version.components).inserted {
                snapshot.releases.append(Release(
                    id: release.tagName,
                    version: release.tagName.hasPrefix("v") ? String(release.tagName.dropFirst()) : release.tagName,
                    notes: notes,
                    publishedAt: release.publishedAt
                ))
            }
        }
        snapshot.releases.sort {
            $0.version.compare($1.version, options: .numeric) == .orderedDescending
        }
        snapshot.nextPage += 1
        snapshot.isComplete = !(response.value(forHTTPHeaderField: "Link")?.contains("rel=\"next\"") ?? false)
        cache[key] = snapshot
        return snapshot
    }
}
