import RotCore
import RotPlatform
import Darwin
import Foundation

public struct WebSearchResult: Codable, Equatable, Sendable {
    public let citation: Citation
    public let domain: String
    public let score: Double?

    public init(citation: Citation, domain: String, score: Double? = nil) {
        self.citation = citation
        self.domain = domain
        self.score = score
    }
}

public enum WebSearchBackend: String, Codable, CaseIterable, Sendable {
    case brave
    case tavily
    case exa
    case perplexity
}

public protocol WebSearchProviding: Sendable {
    var backend: WebSearchBackend { get }
    func search(query: String, maxResults: Int) async throws -> [WebSearchResult]
}

public protocol HostResolving: Sendable {
    func resolveIPs(host: String) async throws -> [String]
}

public struct SystemHostResolver: HostResolving {
    public init() {}

    public func resolveIPs(host: String) async throws -> [String] {
        // Reject literal IPs cleanly by returning them directly.
        if URLSecurityValidator.isIPv4Literal(host) || URLSecurityValidator.isIPv6Literal(host) {
            return [host]
        }
        return try await Task.detached(priority: .utility) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            hints.ai_family = AF_UNSPEC
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, nil, &hints, &result)
            guard status == 0, let first = result else {
                throw AppError(code: .providerUnavailable, userMessage: "Could not resolve host address.", technicalDetail: "gai=\(status)")
            }
            defer { freeaddrinfo(result) }
            var ips: [String] = []
            var ptr: UnsafeMutablePointer<addrinfo>? = first
            while let current = ptr {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(current.pointee.ai_addr, current.pointee.ai_addrlen, &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let bytes = buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
                    ips.append(String(decoding: bytes, as: UTF8.self))
                }
                ptr = current.pointee.ai_next
            }
            return Array(Set(ips))
        }.value
    }
}

/// Strict SSRF validator guarding `web_fetch` and redirect chains.
public enum URLSecurityValidator {
    public static func validate(url: URL, resolver: any HostResolving = SystemHostResolver()) async throws -> URL {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw AppError(code: .securityViolation, userMessage: "Only HTTP and HTTPS URLs are permitted.")
        }
        guard url.user == nil, url.password == nil else {
            throw AppError(code: .securityViolation, userMessage: "URLs containing embedded credentials are blocked.")
        }
        guard let rawHost = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
              !rawHost.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "URL is missing a host.")
        }
        if rawHost == "localhost" || rawHost.hasSuffix(".localhost") || rawHost.hasSuffix(".local") || rawHost.hasSuffix(".internal") {
            throw AppError(code: .securityViolation, userMessage: "Local and internal hostnames are blocked.")
        }
        if isDisallowedIP(rawHost) {
            throw AppError(code: .securityViolation, userMessage: "Private, loopback, or link-local IP addresses are blocked.")
        }
        let resolved = try await resolver.resolveIPs(host: rawHost)
        guard !resolved.isEmpty else {
            throw AppError(code: .providerUnavailable, userMessage: "Host did not resolve to any IP address.")
        }
        for ip in resolved {
            if isDisallowedIP(ip) {
                throw AppError(code: .securityViolation, userMessage: "Host resolves to a blocked private or loopback address.")
            }
        }
        return url
    }

    public static func isIPv4Literal(_ host: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, host, &addr) == 1
    }

    public static func isIPv6Literal(_ host: String) -> Bool {
        let stripped = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        return inet_pton(AF_INET6, stripped, &addr) == 1
    }

    public static func isDisallowedIP(_ raw: String) -> Bool {
        let host = raw.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: "%", maxSplits: 1).first.map(String.init) ?? raw

        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            return isDisallowedIPv4(n)
        }

        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            guard bytes.count == 16 else { return true }
            // :: (unspecified) or ::1 (loopback)
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && (bytes[15] == 0 || bytes[15] == 1) { return true }
            // fc00::/7 (Unique Local Address)
            if (bytes[0] & 0xFE) == 0xFC { return true }
            // fe80::/10 (Link-local)
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            // ff00::/8 (Multicast)
            if bytes[0] == 0xFF { return true }
            // ::ffff:a.b.c.d (IPv4-mapped IPv6)
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mapped = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return isDisallowedIPv4(mapped)
            }
        }
        return false
    }

    private static func isDisallowedIPv4(_ n: UInt32) -> Bool {
        let a = (n >> 24) & 0xFF
        let b = (n >> 16) & 0xFF
        if a == 0 { return true }                           // 0.0.0.0/8
        if a == 10 { return true }                          // 10.0.0.0/8 (RFC1918)
        if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 (CGNAT)
        if a == 127 { return true }                         // 127.0.0.0/8 (loopback)
        if a == 169 && b == 254 { return true }             // 169.254.0.0/16 (link-local / cloud IMDS)
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 (RFC1918)
        if a == 192 && b == 168 { return true }             // 192.168.0.0/16 (RFC1918)
        if a >= 224 { return true }                         // multicast & reserved
        return false
    }
}

/// Clean HTML -> plain Markdown extractor stripping scripts, styles, SVGs, and comments.
public enum HTMLToMarkdown {
    public static func extract(from html: String) -> String {
        var text = html
        let dropTags = ["script", "style", "noscript", "svg", "iframe", "template"]
        for tag in dropTags {
            let pattern = #"(?is)<\s*\#(tag)\b[^>]*>.*?<\s*/\s*\#(tag)\s*>"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
            }
        }
        // Strip HTML comments
        if let comments = try? NSRegularExpression(pattern: #"<!--[\s\S]*?-->"#) {
            text = comments.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: " ")
        }
        // Convert headings, list items, breaks, and paragraphs
        let replacements: [(String, String)] = [
            (#"(?is)<\s*h1[^>]*>"#, "\n# "),
            (#"(?is)<\s*h2[^>]*>"#, "\n## "),
            (#"(?is)<\s*h3[^>]*>"#, "\n### "),
            (#"(?is)<\s*/\s*h[1-6]\s*>"#, "\n"),
            (#"(?is)<\s*li[^>]*>"#, "\n- "),
            (#"(?is)<\s*br\s*/?\s*>"#, "\n"),
            (#"(?is)<\s*/\s*(p|div|section|article|tr)\s*>"#, "\n\n"),
            (#"(?is)<[^>]+>"#, " ")
        ]
        for (pattern, replacement) in replacements {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: replacement)
            }
        }
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&nbsp;", " ")
        ]
        for (entity, value) in entities {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        // Collapse blank lines and horizontal spaces
        let lines = text.components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
        var out: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 && !out.isEmpty { out.append("") }
            } else {
                blankRun = 0
                out.append(line)
            }
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Handle redirects manually so EVERY hop is SSRF-validated before connection!
        completionHandler(nil)
    }
}

/// API-backed web research service (Brave, Tavily, Exa, Perplexity) + SSRF-guarded `web_fetch`.
/// Replaces `provider.js` WebKit DOM scraping entirely.
public actor WebResearchService {
    public let secretStore: any SecretStoring
    public let session: URLSession
    public let resolver: any HostResolving
    public let maxFetchBytes: Int
    public let maxRedirects: Int
    private var cache: [String: (timestamp: Double, results: [WebSearchResult])] = [:]
    private var cacheGeneration = UUID()
    public func clearCache() {
        cacheGeneration = UUID()
        cache.removeAll()
    }

    private let cacheTTLSeconds: TimeInterval = 900

    public init(
        secretStore: any SecretStoring,
        session: URLSession? = nil,
        resolver: any HostResolving = SystemHostResolver(),
        maxFetchBytes: Int = 2_000_000,
        maxRedirects: Int = 5
    ) {
        self.secretStore = secretStore
        self.session = session ?? URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        self.resolver = resolver
        self.maxFetchBytes = maxFetchBytes
        self.maxRedirects = maxRedirects
    }

    public static func keychainAccount(for backend: WebSearchBackend) -> String {
        switch backend {
        case .brave: "search.brave.api_key"
        case .tavily: "search.tavily.api_key"
        case .exa: "search.exa.api_key"
        case .perplexity: "search.perplexity.api_key"
        }
    }

    public func search(
        query: String,
        backend: WebSearchBackend,
        expectedCredential: String? = nil,
        maxResults: Int = 6,
        now: Double = Date().timeIntervalSince1970
    ) async throws -> [WebSearchResult] {
        let generation = cacheGeneration
        let cleanQuery = SecretRedactor.redact(query.trimmingCharacters(in: .whitespacesAndNewlines)).text
        guard !cleanQuery.isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Search query cannot be empty.")
        }
        guard let apiKey = try await secretStore.get(account: Self.keychainAccount(for: backend)), !apiKey.isEmpty else {
            throw AppError(
                code: .noProviderConfigured,
                userMessage: "No API key configured for \(backend.rawValue) search.",
                suggestedAction: "Add your key in Settings → Models & Search."
            )
        }
        try Task.checkCancellation()
        let revision = SessionIdentity.tag(apiKey)
        guard expectedCredential == nil || expectedCredential == revision else {
            throw AppError(code: .privacyBlocked, userMessage: "The search account changed. Ask again.")
        }
        let cacheKey = "\(revision):\(backend.rawValue):\(maxResults):\(cleanQuery.lowercased())"
        guard generation == cacheGeneration else { throw CancellationError() }
        if let hit = cache[cacheKey], now - hit.timestamp < cacheTTLSeconds {
            return hit.results
        }
        let results: [WebSearchResult]
        switch backend {
        case .brave:
            results = try await searchBrave(query: cleanQuery, apiKey: apiKey, maxResults: maxResults)
        case .tavily:
            results = try await searchTavily(query: cleanQuery, apiKey: apiKey, maxResults: maxResults)
        case .exa:
            results = try await searchExa(query: cleanQuery, apiKey: apiKey, maxResults: maxResults)
        case .perplexity:
            results = try await searchPerplexity(query: cleanQuery, apiKey: apiKey, maxResults: maxResults)
        }
        guard generation == cacheGeneration, !Task.isCancelled else { throw CancellationError() }
        cache[cacheKey] = (now, results)
        return results
    }

    private func searchBrave(query: String, apiKey: String, maxResults: Int) async throws -> [WebSearchResult] {
        var comps = URLComponents(string: "https://api.search.brave.com/res/v1/web/search")!
        comps.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "count", value: String(min(20, max(1, maxResults))))]
        var req = URLRequest(url: comps.url!, timeoutInterval: 20)
        req.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let data = try await performCheckedRequest(req, providerName: "Brave")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let web = obj["web"] as? [String: Any],
              let items = web["results"] as? [[String: Any]] else {
            return []
        }
        return items.prefix(maxResults).compactMap { item in
            guard let urlStr = item["url"] as? String, let title = item["title"] as? String else { return nil }
            let snippet = item["description"] as? String
            let domain = URL(string: urlStr)?.host ?? ""
            return WebSearchResult(
                citation: Citation(title: title, url: urlStr, snippet: snippet, source: "brave"),
                domain: domain
            )
        }
    }

    private func searchTavily(query: String, apiKey: String, maxResults: Int) async throws -> [WebSearchResult] {
        var req = URLRequest(url: URL(string: "https://api.tavily.com/search")!, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "api_key": apiKey,
            "query": query,
            "max_results": min(10, max(1, maxResults)),
            "search_depth": "basic"
        ])
        let data = try await performCheckedRequest(req, providerName: "Tavily")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["results"] as? [[String: Any]] else {
            return []
        }
        return items.prefix(maxResults).compactMap { item in
            guard let urlStr = item["url"] as? String, let title = item["title"] as? String else { return nil }
            return WebSearchResult(
                citation: Citation(title: title, url: urlStr, snippet: item["content"] as? String, source: "tavily"),
                domain: URL(string: urlStr)?.host ?? "",
                score: item["score"] as? Double
            )
        }
    }

    private func searchExa(query: String, apiKey: String, maxResults: Int) async throws -> [WebSearchResult] {
        var req = URLRequest(url: URL(string: "https://api.exa.ai/search")!, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": query,
            "numResults": min(10, max(1, maxResults)),
            "contents": ["text": ["maxCharacters": 800]]
        ])
        let data = try await performCheckedRequest(req, providerName: "Exa")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = obj["results"] as? [[String: Any]] else {
            return []
        }
        return items.prefix(maxResults).compactMap { item in
            guard let urlStr = item["url"] as? String else { return nil }
            let title = (item["title"] as? String) ?? urlStr
            return WebSearchResult(
                citation: Citation(title: title, url: urlStr, snippet: item["text"] as? String, source: "exa"),
                domain: URL(string: urlStr)?.host ?? "",
                score: item["score"] as? Double
            )
        }
    }

    private func searchPerplexity(query: String, apiKey: String, maxResults: Int) async throws -> [WebSearchResult] {
        var req = URLRequest(url: URL(string: "https://api.perplexity.ai/chat/completions")!, timeoutInterval: 25)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "sonar",
            "messages": [["role": "user", "content": query]]
        ])
        let data = try await performCheckedRequest(req, providerName: "Perplexity")
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let choices = obj["choices"] as? [[String: Any]] ?? []
        let answer = ((choices.first?["message"] as? [String: Any])?["content"] as? String) ?? ""
        let urls = obj["citations"] as? [String] ?? []
        if urls.isEmpty && !answer.isEmpty {
            return [WebSearchResult(citation: Citation(title: "Perplexity Sonar", url: "https://www.perplexity.ai", snippet: answer, source: "perplexity"), domain: "perplexity.ai")]
        }
        return urls.prefix(maxResults).enumerated().map { idx, urlStr in
            let snippet = idx == 0 ? answer : nil
            return WebSearchResult(
                citation: Citation(title: URL(string: urlStr)?.host ?? urlStr, url: urlStr, snippet: snippet, source: "perplexity"),
                domain: URL(string: urlStr)?.host ?? ""
            )
        }
    }

    /// SSRF-guarded streaming URL fetch with per-hop redirect validation, byte cap,
    /// HTML-to-Markdown conversion, secret redaction, and `UntrustedFence` wrapping.
    public func webFetch(urlString: String) async throws -> (finalURL: URL, fencedMarkdown: String, byteCount: Int) {
        guard var currentURL = URL(string: urlString) else {
            throw AppError(code: .invalidInput, userMessage: "Invalid URL.")
        }

        for hop in 0...maxRedirects {
            currentURL = try await URLSecurityValidator.validate(url: currentURL, resolver: resolver)
            var req = URLRequest(url: currentURL, timeoutInterval: 20)
            req.setValue("Rot/2.0 (read-only research)", forHTTPHeaderField: "User-Agent")
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else {
                throw AppError(code: .providerUnavailable, userMessage: "Invalid HTTP response.")
            }
            if (300...399).contains(http.statusCode), let location = http.value(forHTTPHeaderField: "Location") {
                guard hop < maxRedirects else {
                    throw AppError(code: .securityViolation, userMessage: "Too many HTTP redirects.")
                }
                guard let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
                    throw AppError(code: .securityViolation, userMessage: "Malformed redirect target.")
                }
                currentURL = nextURL
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                throw AppError(
                    code: .providerUnavailable,
                    userMessage: "Web page request returned HTTP \(http.statusCode).",
                    retryable: http.statusCode >= 500
                )
            }
            if let contentLenStr = http.value(forHTTPHeaderField: "Content-Length"),
               let contentLen = Int(contentLenStr), contentLen > maxFetchBytes {
                throw AppError(code: .securityViolation, userMessage: "Web page exceeds the \(maxFetchBytes)-byte limit.")
            }

            var buffer = Data()
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count > maxFetchBytes {
                    throw AppError(code: .securityViolation, userMessage: "Web page exceeded maximum streamed byte limit.")
                }
            }
            let mime = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            let rawText = String(data: buffer, encoding: .utf8) ?? String(data: buffer, encoding: .isoLatin1) ?? ""
            let markdown = mime.contains("html") ? HTMLToMarkdown.extract(from: rawText) : rawText
            let scrubbed = SecretRedactor.redact(markdown).text
            let fenced = UntrustedFence.wrap(scrubbed, source: "web_fetch:\(currentURL.host ?? "unknown")").wrapped
            return (currentURL, fenced, buffer.count)
        }
        throw AppError(code: .securityViolation, userMessage: "Redirect loop aborted.")
    }

    private func performCheckedRequest(_ req: URLRequest, providerName: String) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw AppError(code: .providerUnavailable, userMessage: "\(providerName) returned an invalid response.")
        }
        switch http.statusCode {
        case 200...299:
            return data
        case 401, 403:
            throw AppError(code: .providerAuthFailed, userMessage: "\(providerName) rejected the API key.")
        case 429:
            throw AppError(code: .providerRateLimited, userMessage: "\(providerName) rate limit reached.", retryable: true)
        default:
            throw AppError(code: .providerUnavailable, userMessage: "\(providerName) search failed (HTTP \(http.statusCode)).", retryable: http.statusCode >= 500)
        }
    }
}
