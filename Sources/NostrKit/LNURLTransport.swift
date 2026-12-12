import Foundation
import CoreNostr

/// Asks a Lightning service something over the web (LNURL-pay).
///
/// A zap goes through two such questions before any money moves: what the
/// recipient's service says about itself, and the invoice it makes for a
/// zap request. They are the only part of a zap that does not travel over
/// relays, and so the part an app may want to supply itself — to send the
/// requests through its own HTTP stack, or to answer from a fixture in a
/// test. ``URLSessionLNURLTransport`` is the one used otherwise.
///
/// The address asked comes from an account's profile, or from the answer of
/// a service an account's profile named. An implementation therefore does
/// not read without limit and does not wait without limit.
public protocol LNURLTransport: Sendable {
    /// The body of the answer to a `GET` request for `url`.
    ///
    /// A service reports a failure in the body
    /// (`{"status": "ERROR", "reason": "…"}`), often with a status other
    /// than 200. The body is returned whatever the status, so that the
    /// service's own reason reaches whoever reads the answer.
    ///
    /// - Throws: When the service could not be asked, or did not answer in
    ///   full
    func data(from url: URL) async throws -> Data
}

/// The LNURL transport on `URLSession`.
///
/// Whatever session it is given, each request is sent without cookies and
/// past the cache, has to be answered in full before the timeout, is given
/// up once the body grows past the limit, and follows a redirect only to an
/// address a Lightning service may have: `https`, or `http` on an onion
/// host.
public struct URLSessionLNURLTransport: LNURLTransport {
    /// The most an answer may weigh by default: 256 KB.
    public static let defaultMaximumBodySize = 256 * 1024

    private let session: URLSession
    private let timeout: TimeInterval
    private let maximumBodySize: Int

    /// Creates the transport.
    ///
    /// - Parameters:
    ///   - session: The session to send requests on
    ///   - timeout: How long a service has to answer completely, in seconds
    ///     (1 to 120)
    ///   - maximumBodySize: The size in bytes past which an answer is given
    ///     up
    public init(
        session: URLSession = .shared,
        timeout: TimeInterval = 10,
        maximumBodySize: Int = URLSessionLNURLTransport.defaultMaximumBodySize
    ) {
        self.session = session
        self.timeout = timeout.isFinite ? min(max(timeout, 1), 120) : 10
        self.maximumBodySize = max(0, maximumBodySize)
    }

    public func data(from url: URL) async throws -> Data {
        guard Self.isAcceptable(url) else {
            throw LNURLError.invalidLNURL
        }

        // The request's own timeout only limits the silence between two
        // packets; a host that keeps sending a little would be read for as
        // long as it liked.
        return try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask { [timeout] in
                try await Task.sleep(for: .seconds(timeout))
                throw NostrError.timeout(operation: "LNURL request", duration: timeout)
            }
            group.addTask {
                try await body(at: url)
            }
            defer { group.cancelAll() }

            guard let body = try await group.next() else {
                throw NostrError.timeout(operation: "LNURL request", duration: timeout)
            }
            return body
        }
    }

    private func body(at url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false

        let (bytes, response) = try await session.bytes(for: request, delegate: RedirectGuard())

        guard response is HTTPURLResponse else {
            throw NostrError.networkError(operation: .receive, reason: "The Lightning service did not answer over HTTP")
        }

        let tooLarge = NostrError.networkError(
            operation: .receive,
            reason: "The Lightning service's answer is larger than \(maximumBodySize) bytes"
        )
        guard response.expectedContentLength <= Int64(maximumBodySize) else { throw tooLarge }

        var body = Data()
        for try await byte in bytes {
            guard body.count < maximumBodySize else { throw tooLarge }
            body.append(byte)
        }
        return body
    }

    /// Whether a Lightning service may be asked at `url`: over `https`, or
    /// over `http` on an onion host (LUD-01).
    static func isAcceptable(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return host.lowercased().hasSuffix(".onion")
        default: return false
        }
    }
}

/// Follows a redirect only where a Lightning service may be: a service that
/// moved from one `https` address to another is still asked, and one that
/// points at plain `http` is not. Answering a redirect with "no request"
/// makes the redirect itself the response.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, URLSessionLNURLTransport.isAcceptable(url) else { return nil }
        return request
    }
}
