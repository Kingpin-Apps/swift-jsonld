import Foundation
import Testing
@testable import JSONLD

/// Contexts come from the document, so they must not be able to weaken a
/// protected term, make the result depend on chance, or multiply the work.
@Suite("Context processing limits")
struct ContextLimitTests {
    private static let v = "https://example.com/v#"

    private static func redefine(_ contexts: [JSONLD.JSON]) async throws -> JSONLD.JSON {
        try await JSONLD.expand(["@context": .array(contexts), "p": "x"])
    }

    @Test("A protected term cannot be unprotected and then replaced")
    func protectedTerms() async throws {
        let protected: JSONLD.JSON = ["@protected": true, "p": .string(Self.v + "p")]
        _ = try await Self.redefine([protected, ["p": .string(Self.v + "p")]])
        for step: JSONLD.JSON in [
            ["p": ["@id": .string(Self.v + "p"), "@protected": false]],
            ["@protected": false, "p": .string(Self.v + "p")],
            ["@vocab": .string(Self.v), "p": ["@id": .string(Self.v + "p"), "@protected": false]],
        ] {
            await #expect(throws: JSONLD.Error.self) { _ = try await Self.redefine([protected, step, ["p": .string(Self.v + "other")]]) }
        }
        // Reached through another term, or through @vocab.
        await #expect(throws: JSONLD.Error.self) {
            _ = try await Self.redefine([protected, ["a": "p:x", "p": .string(Self.v + "other")]])
        }
        await #expect(throws: JSONLD.Error.self) {
            _ = try await Self.redefine([protected, ["@vocab": "p:x", "p": .string(Self.v + "other")]])
        }
    }

    @Test("Terms defined on the way to another term are protected too")
    func forwardReferences() async throws {
        let first: JSONLD.JSON = ["@protected": true, "a": "p:x", "p": .string(Self.v)]
        await #expect(throws: JSONLD.Error.self) { _ = try await Self.redefine([first, ["p": "https://example.com/other#"]]) }
    }

    @Test("Malformed definitions throw", arguments: [
        #"{"p": {"@id": "https://example.com/p", "@unknown": 1}}"#,
        #"{"p": {"@id": "https://example.com/p", "@protected": "yes"}}"#,
        #"{"@protected": "yes", "p": "https://example.com/p"}"#,
        #"{"p": {"@id": "https://example.com/p", "@direction": "up"}}"#,
        #"{"p": "@context"}"#,
    ])
    func malformedDefinitions(context: String) async throws {
        let context = try JSONLD.JSON(parsing: Data(context.utf8))
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.expand(["@context": context]) }
    }

    @Test("Type-scoped contexts apply in the same order every time")
    func deterministicTypeScopes() async throws {
        let document: JSONLD.JSON = [
            "@context": [
                "t1": "@type", "t2": "@type",
                "A": ["@id": .string(Self.v + "A"), "@context": ["p": .string(Self.v + "fromA")]],
                "B": ["@id": .string(Self.v + "B"), "@context": ["p": .string(Self.v + "fromB")]],
            ],
            "t1": "A", "t2": "B", "p": "x",
        ]
        let first = try await JSONLD.canonize(document)
        for index in 0..<30 {
            // Dictionaries of a different capacity iterate in another order.
            guard case .object(var map) = document else { return }
            map.reserveCapacity(4 << (index % 8))
            #expect(try await JSONLD.canonize(.object(map)) == first)
        }
    }

    @Test("Nested arrays in a list expand in linear time")
    func nestedLists() async throws {
        var value: JSONLD.JSON = "x"
        for _ in 0..<40 { value = [value] }
        let document: JSONLD.JSON = [
            "@context": ["l": ["@id": .string(Self.v + "l"), "@container": "@list"]], "l": value,
        ]
        let start = ContinuousClock.now
        _ = try await JSONLD.expand(document)
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("Terms that refer to later terms are each defined once")
    func forwardReferenceChain() async throws {
        var context: [String: JSONLD.JSON] = ["t40": .string(Self.v)]
        for n in 0..<40 {
            context["t\(n)"] = ["@id": .string("t\(n + 1):x"), "@type": .string("t\(n + 1):y")]
        }
        let start = ContinuousClock.now
        _ = try await JSONLD.expand(["@context": .object(context), "t0": "x"])
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    /// Counts requests. Every context refers to the next one twice.
    private final class FanOutLoader: JSONLDDocumentLoader, @unchecked Sendable {
        var loads = 0
        func load(url: URL) async throws -> JSONLD.RemoteDocument {
            loads += 1
            let n = Int(url.lastPathComponent)!
            let next = JSONLD.JSON.string("https://example.com/\(n - 1)")
            let context: JSONLD.JSON = n == 0 ? ["p": "https://example.com/v#p"] : [next, next]
            return JSONLD.RemoteDocument(contentType: "application/ld+json", documentURL: url, document: ["@context": context])
        }
    }

    @Test("Remote contexts are fetched once, and repeated references are limited")
    func remoteContexts() async throws {
        let loader = FanOutLoader()
        var options = JSONLD.Options()
        options.documentLoader = loader
        _ = try await JSONLD.expand(["@context": "https://example.com/2", "p": "x"], options: options)
        #expect(loader.loads == 3)
        await #expect(throws: JSONLD.Error.self) {
            _ = try await JSONLD.expand(["@context": "https://example.com/9", "p": "x"], options: options)
        }
        #expect(loader.loads < 20)
        // The same context on many nodes is no reason to stop.
        let nodes = (0..<50).map { _ -> JSONLD.JSON in ["@context": "https://example.com/1", "p": "x"] }
        _ = try await JSONLD.expand(.array(nodes), options: options)
    }

    @Test("Every operation limits nesting by default")
    func defaultNestingLimit() async throws {
        var deep: JSONLD.JSON = "x"
        for _ in 0..<500 { deep = [Self.v + "p": deep] }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.expand(deep) }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.compact([:], context: deep) }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.flatten(deep) }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.frame([:], frame: deep) }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.toRDF(deep) }
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.canonize(deep) }
    }

    @Test("Input at the nesting limit is processed")
    func atNestingLimit() async throws {
        var deep: JSONLD.JSON = "x"
        for _ in 0..<63 { deep = [Self.v + "p": deep] }
        _ = try await JSONLD.canonize(deep)
        _ = try await JSONLD.compact(deep, context: [:])
        _ = try await JSONLD.flatten(deep, context: [:])
        _ = try await JSONLD.frame(deep, frame: [:])
    }

    @Test("Framing a long chain of nodes throws instead of recursing without limit")
    func framingChain() async throws {
        func chain(_ count: Int) -> JSONLD.JSON {
            .array((0..<count).map { n in
                ["@id": .string("https://example.com/\(n)"), Self.v + "next": ["@id": .string("https://example.com/\(n + 1)")]]
            })
        }
        let frame: JSONLD.JSON = ["@id": "https://example.com/0"]
        _ = try await JSONLD.frame(chain(50), frame: frame)
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.frame(chain(2_000), frame: frame) }
    }
}
