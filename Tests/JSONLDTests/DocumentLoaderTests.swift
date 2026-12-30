import Foundation
import Testing
@testable import JSONLD
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Answers requests without a network.
private final class StubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        func respond(_ status: Int, _ headers: [String: String] = [:], _ body: String) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        switch url.path {
        case "/ok": respond(200, ["Content-Type": "text/plain"], #"{"@context": {"p": "https://example.com/p"}}"#)
        case "/missing": respond(404, [:], #"{"@context": {}}"#)
        case "/large": respond(200, [:], "\"" + String(repeating: "x", count: 5_000) + "\"")
        case "/declared": respond(200, ["Content-Length": "999999999"], "1")
        case "/duplicate": respond(200, [:], #"{"a": 1, "a": 2}"#)
        case "/integer": respond(200, [:], "[9223372036854775808]")
        default:
            let target = URL(string: url.query ?? "")!
            let response = HTTPURLResponse(
                url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
    }
}

@Suite("URLSession document loader", .timeLimit(.minutes(1)))
struct DocumentLoaderTests {
    private static func loader(http: Bool = false, maxBytes: Int = 1_000) -> URLSessionDocumentLoader {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return URLSessionDocumentLoader(
            session: URLSession(configuration: configuration), allowsInsecureHTTP: http, maxDocumentBytes: maxBytes)
    }

    private static func load(_ url: String, _ loader: URLSessionDocumentLoader = loader()) async throws -> JSONLD.RemoteDocument {
        try await loader.load(url: URL(string: url)!)
    }

    @Test("Fetches JSON over https, whatever its content type")
    func fetches() async throws {
        let document = try await Self.load("https://example.com/ok")
        #expect(document.document == ["@context": ["p": "https://example.com/p"]])
        #expect(document.contentType == "text/plain")
    }

    @Test("Refuses every scheme but https")
    func schemes() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        try Data("{}".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        for url in [file.absoluteString, "http://example.com/ok", "ftp://example.com/ok", "data:application/json,1"] {
            await #expect(throws: URLSessionDocumentLoader.LoadError.disallowedURL(url)) { _ = try await Self.load(url) }
        }
        _ = try await Self.load("http://example.com/ok", Self.loader(http: true))
        await #expect(throws: URLSessionDocumentLoader.LoadError.self) {
            _ = try await Self.load(file.absoluteString, Self.loader(http: true))
        }
    }

    // On Linux, Foundation cannot pass a redirect from a custom URLProtocol to its session.
    #if !canImport(FoundationNetworking)
    @Test("Refuses a redirect to a scheme that is not allowed")
    func redirects() async throws {
        await #expect(throws: URLSessionDocumentLoader.LoadError.disallowedURL("http://example.com/ok")) {
            _ = try await Self.load("https://example.com/redirect?http://example.com/ok")
        }
    }
    #endif

    @Test("Refuses error statuses, and does not remember them")
    func statuses() async throws {
        let loader = Self.loader()
        for _ in 0..<2 {
            await #expect(throws: URLSessionDocumentLoader.LoadError.unexpectedStatus(404)) {
                _ = try await Self.load("https://example.com/missing", loader)
            }
        }
    }

    @Test("Refuses documents above the size limit", arguments: ["large", "declared"])
    func size(path: String) async throws {
        await #expect(throws: URLSessionDocumentLoader.LoadError.documentTooLarge(limit: 1_000)) {
            _ = try await Self.load("https://example.com/\(path)")
        }
    }

    @Test("Refuses duplicate keys, and accepts integers beyond Int64")
    func parsing() async throws {
        await #expect(throws: JSONLD.Error.self) { _ = try await Self.load("https://example.com/duplicate") }
        #expect(try await Self.load("https://example.com/integer").document == [.double(9223372036854775808)])
    }
}
