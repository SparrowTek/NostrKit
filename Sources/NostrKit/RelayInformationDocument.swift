import Foundation
import CoreNostr

// What a relay says about itself (NIP-11) is one type, CoreNostr's
// `RelayInformation`. This is how NostrKit asks a relay for it.
extension RelayInformation {

    /// The media type a relay's information document is asked for with.
    static let documentMediaType = "application/nostr+json"

    /// The HTTP request for the information document of the relay at
    /// `relayURL`.
    ///
    /// A relay serves the document at the address of its WebSocket, to a
    /// request that asks for ``documentMediaType``. Only the scheme changes
    /// on the way there: the path and the query are part of the relay's
    /// address, and stay as they are.
    ///
    /// - Parameters:
    ///   - relayURL: The relay's WebSocket address (`wss://…` or `ws://…`)
    ///   - timeout: How long the relay has to answer, in seconds
    /// - Returns: The request, or `nil` if `relayURL` is not the address of a
    ///   relay.
    static func documentRequest(forRelayAt relayURL: String, timeout: TimeInterval = 10) -> URLRequest? {
        guard var components = URLComponents(string: relayURL),
              components.host?.isEmpty == false else { return nil }

        switch components.scheme?.lowercased() {
        case "wss": components.scheme = "https"
        case "ws": components.scheme = "http"
        default: return nil
        }
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(documentMediaType, forHTTPHeaderField: "Accept")
        return request
    }

    /// Reads an information document as a relay serves it.
    ///
    /// - Throws: `DecodingError` if `document` is not a JSON object. Inside
    ///   one, CoreNostr reads what it can and leaves the rest out.
    init(document: Data) throws {
        self = try JSONDecoder().decode(RelayInformation.self, from: document)
    }

    /// Asks the relay at `relayURL` for its information document.
    ///
    /// - Parameters:
    ///   - relayURL: The relay's WebSocket address
    ///   - timeout: How long the relay has to answer, in seconds
    ///   - session: The session the request is made on
    /// - Throws: ``RelayServiceError/invalidURL(_:)`` if `relayURL` is not
    ///   the address of a relay; `URLError` if the relay cannot be reached or
    ///   answers with anything but the document; `DecodingError` if what it
    ///   serves is not one.
    static func fetch(
        fromRelayAt relayURL: String,
        timeout: TimeInterval = 10,
        session: URLSession = .shared
    ) async throws -> RelayInformation {
        guard let request = documentRequest(forRelayAt: relayURL, timeout: timeout) else {
            throw RelayServiceError.invalidURL(relayURL)
        }

        let (document, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try RelayInformation(document: document)
    }
}
