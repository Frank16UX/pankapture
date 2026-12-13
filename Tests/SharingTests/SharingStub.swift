import Foundation
import Synchronization
@testable import Sharing

/// A stand-in for the sharing site: each test gets its own host, and the
/// handler answers every request sent to it.
final class SiteStub: URLProtocol {
    struct Request: Sendable {
        var host: String
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
    }

    struct Answer: Sendable {
        var status: Int
        var body: Data

        static func json(_ text: String, status: Int = 200) -> Answer { Answer(status: status, body: Data(text.utf8)) }
        static let empty = Answer(status: 204, body: Data())
    }

    typealias Handler = @Sendable (Request) -> Answer

    private static let handlers = Mutex<[String: Handler]>([:])

    /// A client whose requests go to `handler`.
    static func client(token: String? = "pkd_test", handler: @escaping Handler) -> (SharingClient, URL) {
        let host = "site-\(UUID().uuidString.lowercased()).test"
        handlers.withLock { $0[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SiteStub.self]
        let site = URL(string: "https://\(host)")!
        return (SharingClient(site: site, token: token, session: URLSession(configuration: configuration)), site)
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, new in new })
        let headers = (request.allHTTPHeaderFields ?? [:]).reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value }
        let answer = handler(Request(host: host, method: request.httpMethod ?? "GET", path: url.path, query: query, headers: headers, body: body))
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
