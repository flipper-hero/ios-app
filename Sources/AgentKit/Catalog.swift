import Foundation

public struct CatalogApp: Sendable, Equatable {
    public var id: String
    public var alias: String
    public var name: String
    public var version: String
    public var versionID: String
    public var summary: String
    public var categoryID: String
}

public enum CatalogError: Error, CustomStringConvertible, LocalizedError {
    case http(Int)
    case malformed
    case notFound(String)
    case tooLarge(Int)

    public var description: String {
        switch self {
        case .http(let code): L("App catalog returned HTTP \(code)")
        case .malformed: L("Unexpected response from the app catalog")
        case .notFound(let q): L("No app found for '\(q)'")
        case .tooLarge(let n): L("Download is \(n) bytes, which is above the limit")
        }
    }

    public var errorDescription: String? { description }
}

/// Read-only client for the official Flipper app catalog (FapHub).
/// Builds are requested for the exact SDK version the connected device reports, so an
/// installed app cannot be incompatible with the running firmware.
public struct FapHubClient: Sendable {
    public static let maxDownloadBytes = 4 * 1024 * 1024
    public var base: URL
    public var session: URLSession

    public init(base: URL = URL(string: "https://catalog.flipperzero.one/api/v0")!,
                session: URLSession = .shared) {
        self.base = base
        self.session = session
    }

    private func get(_ path: String, query: [URLQueryItem]) async throws -> Data {
        var components = URLComponents(url: base.appending(path: path), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 45
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw CatalogError.http(status) }
        return data
    }

    public func search(_ query: String, api: String, target: String = "f7", limit: Int = 8) async throws -> [CatalogApp] {
        let data = try await get("application", query: [
            .init(name: "query", value: query),
            .init(name: "limit", value: String(limit)),
            .init(name: "api", value: api),
            .init(name: "target", value: target),
        ])
        return try Self.parseApps(data)
    }

    static func parseApps(_ data: Data) throws -> [CatalogApp] {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CatalogError.malformed
        }
        return raw.compactMap { item in
            guard let id = item["_id"] as? String,
                  let version = item["current_version"] as? [String: Any],
                  let versionID = version["_id"] as? String else { return nil }
            return CatalogApp(
                id: id,
                alias: item["alias"] as? String ?? "",
                name: version["name"] as? String ?? item["alias"] as? String ?? "app",
                version: version["version"] as? String ?? "?",
                versionID: versionID,
                summary: version["short_description"] as? String ?? "",
                categoryID: item["category_id"] as? String ?? ""
            )
        }
    }

    /// Category id to display name, used to pick the folder under /ext/apps.
    public func categories(api: String, target: String = "f7") async throws -> [String: String] {
        let data = try await get("category", query: [
            .init(name: "api", value: api), .init(name: "target", value: target),
        ])
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CatalogError.malformed
        }
        let pairs: [(String, String)] = raw.compactMap { item in
            guard let id = item["_id"] as? String, let name = item["name"] as? String else { return nil }
            return (id, name)
        }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }

    public func downloadBuild(versionID: String, api: String, target: String = "f7") async throws -> Data {
        let data = try await get("application/version/\(versionID)/build/compatible", query: [
            .init(name: "target", value: target), .init(name: "api", value: api),
        ])
        guard data.count <= Self.maxDownloadBytes else { throw CatalogError.tooLarge(data.count) }
        guard data.starts(with: [0x7F, 0x45, 0x4C, 0x46]) else {
            throw CatalogError.malformed // .fap files are ELF
        }
        return data
    }
}

enum GitHubHostGuard {
    static func isAllowedRawURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        return host == "raw.githubusercontent.com" || host == "github.com"
    }

    static func isAllowedFirmwareURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host()?.lowercased() else { return false }
        return host == "github.com" || host == "raw.githubusercontent.com" || host.hasSuffix(".githubusercontent.com")
    }

    static func validatedRedirect(_ request: URLRequest, allowSubdomainsOfGitHubUserContent: Bool) -> URLRequest? {
        guard let nextURL = request.url else { return nil }
        let allowed = allowSubdomainsOfGitHubUserContent ? isAllowedFirmwareURL(nextURL) : isAllowedRawURL(nextURL)
        guard allowed else { return nil }
        var next = request
        next.setValue("FlipperHero", forHTTPHeaderField: "User-Agent")
        return next
    }
}

final class GitHubRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let allowSubdomainsOfGitHubUserContent: Bool

    init(allowSubdomainsOfGitHubUserContent: Bool = false) {
        self.allowSubdomainsOfGitHubUserContent = allowSubdomainsOfGitHubUserContent
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(GitHubHostGuard.validatedRedirect(request, allowSubdomainsOfGitHubUserContent: allowSubdomainsOfGitHubUserContent))
    }
}

/// Searches GitHub for Flipper-compatible files and fetches raw file contents.
public struct GitHubClient: Sendable {
    public static let maxDownloadBytes = 1 * 1024 * 1024
    static let maxTreeBytes = 8 * 1024 * 1024
    public var session: URLSession
    public var token: String?

    public init(session: URLSession = .shared, token: String? = nil) {
        self.session = session
        self.token = token
    }

    public struct Hit: Sendable, Equatable {
        public var repository: String
        public var path: String
        public var rawURL: String
    }

    public func searchCode(_ query: String, fileExtension: String?, limit: Int = 8) async throws -> [Hit] {
        if let token, !token.isEmpty {
            return try await searchCodeAuthenticated(query, fileExtension: fileExtension, token: token, limit: limit)
        }
        return try await searchPublicFlipperRepos(query, fileExtension: fileExtension, limit: limit)
    }

    private func searchCodeAuthenticated(_ query: String, fileExtension: String?, token: String, limit: Int) async throws -> [Hit] {
        var q = query
        if let fileExtension { q += " extension:\(fileExtension)" }
        var components = URLComponents(string: "https://api.github.com/search/code")!
        components.queryItems = [.init(name: "q", value: q), .init(name: "per_page", value: String(limit))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 45
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FlipperHero", forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw CatalogError.http(status) }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { throw CatalogError.malformed }
        return items.compactMap { item in
            guard let path = item["path"] as? String,
                  let repo = (item["repository"] as? [String: Any])?["full_name"] as? String,
                  let html = item["html_url"] as? String,
                  let rawURL = Self.rawURL(fromHTML: html) else { return nil }
            return Hit(repository: repo, path: path, rawURL: rawURL)
        }
    }

    /// Searches public Flipper repositories + recursive git trees without requiring GitHub authentication.
    private func searchPublicFlipperRepos(_ query: String, fileExtension: String?, limit: Int) async throws -> [Hit] {
        let terms = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let ext = fileExtension?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        let repos = try await candidateRepos(for: terms, fileExtension: ext)
        var scored: [(score: Int, hit: Hit)] = []
        for (repo, branch) in repos.prefix(3) {
            guard let paths = try? await fetchTreePaths(repo: repo, branch: branch) else { continue }
            for path in paths {
                if let ext, !ext.isEmpty, !path.lowercased().hasSuffix(".\(ext)") { continue }
                let lowerPath = path.lowercased()
                let matchCount = terms.filter { lowerPath.contains($0) }.count
                guard terms.isEmpty || matchCount > 0 else { continue }
                let score = (matchCount == terms.count ? 100 : 0) + matchCount * 10 - min(path.count / 10, 9)
                if let rawURL = Self.rawURL(repo: repo, branch: branch, path: path) {
                    scored.append((score, Hit(repository: repo, path: path, rawURL: rawURL)))
                }
            }
        }
        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.hit.path < rhs.hit.path
        }.prefix(limit).map(\.hit)
    }

    private func candidateRepos(for terms: [String], fileExtension: String?) async throws -> [(String, String)] {
        var candidates: [(String, String)] = []
        var seen: Set<String> = []
        func append(_ repo: String, _ branch: String) {
            if seen.insert(repo).inserted { candidates.append((repo, branch)) }
        }
        if fileExtension == "ir" {
            append("UberGuidoZ/Flipper-IRDB", "main")
        }
        append("UberGuidoZ/Flipper", "main")

        let queryText = (terms + ["flipperzero"]).joined(separator: " ")
        var components = URLComponents(string: "https://api.github.com/search/repositories")!
        components.queryItems = [.init(name: "q", value: queryText), .init(name: "sort", value: "stars"), .init(name: "per_page", value: "4")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FlipperHero", forHTTPHeaderField: "User-Agent")
        if let (data, response) = try? await session.data(for: request) {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let items = root["items"] as? [[String: Any]] {
                for item in items {
                    if let fullName = item["full_name"] as? String {
                        let branch = item["default_branch"] as? String ?? "main"
                        append(fullName, branch)
                    }
                }
            } else if status == 403 || status == 429 || status >= 500 {
                throw CatalogError.http(status)
            }
        }
        return candidates
    }

    private func fetchTreePaths(repo: String, branch: String) async throws -> [String] {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(repo)/git/trees/\(branch)"
        components.queryItems = [.init(name: "recursive", value: "1")]
        guard let url = components.url else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("FlipperHero", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status), data.count <= Self.maxTreeBytes else { return [] }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tree = root["tree"] as? [[String: Any]] else { return [] }
        return tree.compactMap { entry in
            guard (entry["type"] as? String) == "blob" else { return nil }
            return entry["path"] as? String
        }
    }

    static func rawURL(repo: String, branch: String, path: String) -> String? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "raw.githubusercontent.com"
        components.path = "/\(repo)/\(branch)/\(path)"
        return components.url?.absoluteString
    }

    static func rawURL(fromHTML html: String) -> String? {
        guard let url = URL(string: html), url.host()?.lowercased() == "github.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        // Expected: [owner, repo, "blob", ref, path...]
        guard parts.count >= 5, parts[2] == "blob" else { return nil }
        let repo = "\(parts[0])/\(parts[1])"
        let branch = parts[3]
        let filePath = parts.dropFirst(4).joined(separator: "/")
        return rawURL(repo: repo, branch: branch, path: filePath)
    }

    public func fetchRaw(_ urlString: String) async throws -> Data {
        guard let url = URL(string: urlString), GitHubHostGuard.isAllowedRawURL(url) else {
            throw CatalogError.malformed
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 45
        request.setValue("FlipperHero", forHTTPHeaderField: "User-Agent")
        let delegate = GitHubRedirectDelegate()
        let (data, response) = try await session.data(for: request, delegate: delegate)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw CatalogError.http(status) }
        if response.expectedContentLength > Int64(Self.maxDownloadBytes) {
            throw CatalogError.tooLarge(Int(clamping: response.expectedContentLength))
        }
        guard data.count <= Self.maxDownloadBytes else { throw CatalogError.tooLarge(data.count) }
        return data
    }
}
