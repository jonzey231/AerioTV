import Foundation

// The one seam between the Plex and Seerr clients and the network, so they can be unit tested.
// Foundation only. Tokens travel in headers, never in an address, and a redirect is never followed:
// it would carry the token or cookie to wherever the answer points.

struct MediaHTTPRequest: Sendable {
    let method: String
    let url: String
    var headers: [String: String] = [:]
    var body: Data? = nil
    var timeout: TimeInterval = 15
}

struct MediaHTTPResponse: Sendable {
    let status: Int
    let body: String
    /// The `Set-Cookie` header text, when the server sent one.
    var setCookie: String? = nil
}

protocol MediaTransport: Sendable {
    /// Nil when the server could not be reached.
    func send(_ request: MediaHTTPRequest) async -> MediaHTTPResponse?
}

final class URLSessionMediaTransport: NSObject, MediaTransport, URLSessionTaskDelegate, @unchecked Sendable {
    private let userAgent: String
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        // Cookies are handled by the caller, so a session cookie never leaks between servers.
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    init(userAgent: String) {
        self.userAgent = userAgent
        super.init()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: MediaHTTPRequest) async -> MediaHTTPResponse? {
        guard let url = URL(string: request.url) else { return nil }
        var r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: request.timeout)
        r.httpMethod = request.method
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in request.headers { r.setValue(v, forHTTPHeaderField: k) }
        if let body = request.body {
            r.httpBody = body
            if r.value(forHTTPHeaderField: "Content-Type") == nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        }
        do {
            let (data, response) = try await session.data(for: r)
            guard let http = response as? HTTPURLResponse else { return nil }
            let cookie = http.allHeaderFields.first { ($0.key as? String)?.lowercased() == "set-cookie" }?.value as? String
            return MediaHTTPResponse(status: http.statusCode, body: String(decoding: data, as: UTF8.self), setCookie: cookie)
        } catch {
            // Not logged: the message carries the server address.
            return nil
        }
    }
}
