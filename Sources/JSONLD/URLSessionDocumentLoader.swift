import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// URLSession is unavailable on platforms without a network stack
// (notably wasm/WASI). On those targets the loader and its helper
// are compiled out; users supply their own ``JSONLDDocumentLoader``.
#if canImport(Darwin) || canImport(FoundationNetworking)

/// Default `JSONLDDocumentLoader` backed by URLSession.
///
/// Fetches JSON documents over HTTPS. Honours (best-effort) the `Link`
/// header for external `@context` references — see
/// [JSON-LD 1.1 §6.1](https://www.w3.org/TR/json-ld11/#interpreting-json-as-json-ld).
///
/// The document decides which contexts are fetched, so the loader is strict:
///
/// - It refuses every URL that is not `https`, such as `file:`, also as the
///   target of a redirect. Plain `http` has to be allowed explicitly.
/// - It refuses responses other than 2xx and bodies above a size limit.
/// - It refuses JSON that ``JSONLD/JSON/init(parsing:maxNestingDepth:)``
///   cannot hold exactly.
///
/// It does **not** check which host a URL names. A server that processes
/// documents from strangers should use a loader with a fixed list of
/// contexts, so that a document cannot make it send requests to addresses
/// inside its own network.
///
/// Backed by an `actor`-isolated LRU cache to amortise repeated
/// fetches of the same context. The cache is bounded by entry
/// count, not byte size.
public final class URLSessionDocumentLoader: JSONLDDocumentLoader, @unchecked Sendable {
    private let session: URLSession
    private let allowsInsecureHTTP: Bool
    private let maxDocumentBytes: Int
    private let cache: Cache

    /// Why a document was refused.
    public enum LoadError: Swift.Error, Equatable, CustomStringConvertible {
        /// The URL, or the target of a redirect, has a scheme that is not allowed.
        case disallowedURL(String)
        /// The server answered with a status other than 2xx.
        case unexpectedStatus(Int)
        /// The document is larger than the limit, in bytes.
        case documentTooLarge(limit: Int)

        public var description: String {
            switch self {
            case .disallowedURL(let url): return "URL not allowed: \(url)"
            case .unexpectedStatus(let status): return "unexpected HTTP status \(status)"
            case .documentTooLarge(let limit): return "document larger than \(limit) bytes"
            }
        }
    }

    /// Build a loader.
    ///
    /// - Parameters:
    ///   - session: The URLSession to take the configuration from. Defaults
    ///     to `.shared`. A session with its own delegate is used as it is;
    ///     redirects and body size are then only checked once the response
    ///     has arrived.
    ///   - cacheCapacity: Maximum number of documents to retain in the
    ///     LRU cache, by entry count (not by byte size).
    ///   - allowsInsecureHTTP: Whether `http` URLs may be fetched. Anyone on
    ///     the network path can change what they return.
    ///   - maxDocumentBytes: The largest document to accept.
    public init(
        session: URLSession = .shared,
        cacheCapacity: Int = 64,
        allowsInsecureHTTP: Bool = false,
        maxDocumentBytes: Int = 4 * 1024 * 1024
    ) {
        self.session = session
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.maxDocumentBytes = maxDocumentBytes
        self.cache = Cache(capacity: cacheCapacity)
    }

    public func load(url: URL) async throws -> JSONLD.RemoteDocument {
        try Self.check(url, allowsInsecureHTTP: allowsInsecureHTTP)
        if let cached = await cache.get(url) { return cached }

        var request = URLRequest(url: url)
        request.setValue(
            "application/ld+json, application/json;q=0.9, */*;q=0.5",
            forHTTPHeaderField: "Accept"
        )

        let (data, response) = try await fetch(request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw LoadError.disallowedURL(url.absoluteString)
        }
        let finalURL = httpResponse.url ?? url
        try Self.check(finalURL, allowsInsecureHTTP: allowsInsecureHTTP)
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw LoadError.unexpectedStatus(httpResponse.statusCode)
        }
        guard data.count <= maxDocumentBytes else {
            throw LoadError.documentTooLarge(limit: maxDocumentBytes)
        }
        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")
            ?? "application/octet-stream"

        let parsed = try JSONLD.JSON(parsing: data)

        // Best-effort Link-header extraction. Full RFC-8288 parsing
        // is its own can of worms; this picks up the common JSON-LD
        // context-link form.
        var contextURL: URL? = nil
        if let link = httpResponse.value(forHTTPHeaderField: "Link"),
           link.contains("http://www.w3.org/ns/json-ld#context"),
           let urlMatch = link.range(of: #"<([^>]+)>"#, options: .regularExpression)
        {
            let inside = link[urlMatch].dropFirst().dropLast()
            contextURL = URL(string: String(inside), relativeTo: finalURL)?.absoluteURL
        }

        let doc = JSONLD.RemoteDocument(
            contentType: contentType,
            documentURL: finalURL,
            document: parsed,
            contextURL: contextURL,
            profile: nil
        )
        await cache.put(url, doc)
        return doc
    }

    private static func check(_ url: URL, allowsInsecureHTTP: Bool) throws {
        let scheme = url.scheme?.lowercased()
        guard scheme == "https" || (allowsInsecureHTTP && scheme == "http") else {
            throw LoadError.disallowedURL(url.absoluteString)
        }
    }

    private func fetch(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard session.delegate == nil else { return try await session.data(for: request) }
        // Only a delegate sees redirects and the body as it arrives.
        let allowsInsecureHTTP = allowsInsecureHTTP
        let transfer = Transfer(maxBytes: maxDocumentBytes) {
            try Self.check($0, allowsInsecureHTTP: allowsInsecureHTTP)
        }
        let limited = URLSession(configuration: session.configuration, delegate: transfer, delegateQueue: nil)
        defer { limited.finishTasksAndInvalidate() }
        let task = limited.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                transfer.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Receives one document, and stops at a disallowed redirect, an error
    /// status or too many bytes. The session calls it on one serial queue.
    private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let checkURL: @Sendable (URL) throws -> Void
        private var continuation: CheckedContinuation<(Data, URLResponse), any Error>?
        private var body = Data()
        private var failure: (any Error)?

        init(maxBytes: Int, checkURL: @escaping @Sendable (URL) throws -> Void) {
            self.maxBytes = maxBytes
            self.checkURL = checkURL
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), any Error>) {
            self.continuation = continuation
            task.resume()
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            do {
                if let url = request.url { try checkURL(url) }
                completionHandler(request)
            } catch {
                failure = error
                completionHandler(nil)
                task.cancel()
            }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            if failure == nil {
                if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                    failure = LoadError.unexpectedStatus(status)
                } else if response.expectedContentLength > Int64(maxBytes) {
                    failure = LoadError.documentTooLarge(limit: maxBytes)
                }
            }
            completionHandler(failure == nil ? .allow : .cancel)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            guard body.count + data.count <= maxBytes else {
                failure = LoadError.documentTooLarge(limit: maxBytes)
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error = failure ?? error {
                continuation?.resume(throwing: error)
            } else if let response = task.response {
                continuation?.resume(returning: (body, response))
            } else {
                continuation?.resume(throwing: URLError(.badServerResponse))
            }
            continuation = nil
        }
    }

    private actor Cache {
        let capacity: Int
        private var order: [URL] = []
        private var entries: [URL: JSONLD.RemoteDocument] = [:]

        init(capacity: Int) { self.capacity = capacity }

        func get(_ url: URL) -> JSONLD.RemoteDocument? {
            guard let doc = entries[url] else { return nil }
            // Touch — move to most-recent.
            order.removeAll { $0 == url }
            order.append(url)
            return doc
        }

        func put(_ url: URL, _ doc: JSONLD.RemoteDocument) {
            entries[url] = doc
            order.removeAll { $0 == url }
            order.append(url)
            while order.count > capacity {
                let evicted = order.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
    }
}

#endif // canImport(Darwin) || canImport(FoundationNetworking)
