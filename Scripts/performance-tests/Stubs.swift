// What Networking/PlaylistParsers.swift names from the rest of the app. Nothing here is called: the
// tests parse text and never download.

import Foundation

enum APIError: Error {
    case invalidResponse
    case serverError(Int)
    case emptyResponse(Int)
}

enum HTTPRouter {
    static func download(for request: URLRequest, using session: URLSession) async throws -> (URL, URLResponse) {
        throw APIError.invalidResponse
    }
}
