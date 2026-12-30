import Foundation
import Testing
@testable import JSONLD

/// Compacting and expanding again must give the same data.
@Suite("Compaction keeps every value")
struct CompactionLossTests {
    private static let v = "https://example.com/v#"

    private static func expectRoundTrip(_ expanded: JSONLD.JSON, _ context: JSONLD.JSON) async throws {
        let compacted = try await JSONLD.compact(expanded, context: context)
        #expect(try await JSONLD.canonize(compacted) == JSONLD.canonize(expanded), "\(compacted)")
        let again = try await JSONLD.flatten(compacted)
        #expect(try await again == JSONLD.flatten(expanded), "\(compacted)")
    }

    private static func node(_ n: Int, _ extra: [String: JSONLD.JSON] = [:]) -> JSONLD.JSON {
        .object(["@id": .string("https://example.com/\(n)"), v + "p": [["@value": .int(Int64(n))]]].merging(extra) { $1 })
    }

    @Test("Reverse @index maps keep nodes that share a key or have none")
    func reverseIndex() async throws {
        let context: JSONLD.JSON = ["back": ["@reverse": .string(Self.v + "to"), "@container": "@index"]]
        try await Self.expectRoundTrip([[
            "@id": "https://example.com/0",
            "@reverse": [Self.v + "to": [
                Self.node(1, ["@index": "a"]), Self.node(2, ["@index": "a"]), Self.node(3), Self.node(4),
            ]],
        ]], context)
    }

    @Test("Reverse maps keyed by a property keep nodes that share a key or have none")
    func reversePropertyIndex() async throws {
        let context: JSONLD.JSON = [
            "key": .string(Self.v + "key"),
            "back": ["@reverse": .string(Self.v + "to"), "@container": "@index", "@index": "key"],
        ]
        let key: [String: JSONLD.JSON] = [Self.v + "key": [["@value": "a"]]]
        try await Self.expectRoundTrip([[
            "@id": "https://example.com/0",
            "@reverse": [Self.v + "to": [Self.node(1, key), Self.node(2, key), Self.node(3), Self.node(4)]],
        ]], context)
    }

    @Test("A bare string stands for a value only when language and direction both match")
    func languageAndDirection() async throws {
        let context: JSONLD.JSON = ["p": ["@id": .string(Self.v + "p"), "@language": "en", "@direction": "ltr"]]
        for value: JSONLD.JSON in [
            ["@value": "x", "@language": "en"], ["@value": "x", "@direction": "ltr"], ["@value": "x"],
            ["@value": "x", "@language": "en", "@direction": "rtl"], ["@value": "x", "@language": "en", "@direction": "ltr"],
        ] {
            let expanded: JSONLD.JSON = [[Self.v + "p": [value]]]
            let compacted = try await JSONLD.compact(expanded, context: context)
            #expect(try await JSONLD.expand(compacted) == expanded, "\(compacted)")
        }
    }
}
