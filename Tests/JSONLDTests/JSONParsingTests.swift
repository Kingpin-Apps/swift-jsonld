import Foundation
import Testing
@testable import JSONLD

@Suite("Strict JSON parsing")
struct JSONParsingTests {
    private static func parse(_ text: String, depth: Int = 100) throws -> JSONLD.JSON {
        try JSONLD.JSON(parsing: Data(text.utf8), maxNestingDepth: depth)
    }

    @Test("Values keep their exact content")
    func values() throws {
        #expect(try Self.parse(#" {"a": [1, -2, 1.5, 1e2, true, false, null, "x"], "b": {}, "c": []} "#) == [
            "a": [1, -2, .double(1.5), .double(100), true, false, .null, "x"], "b": [:], "c": [],
        ])
        #expect(try Self.parse(#""\"\\\/\b\f\n\r\t\u00e9\ud83d\ude00\u0000""#)
            == .string("\"\\/\u{8}\u{C}\n\r\t\u{E9}\u{1F600}\u{0}"))
        #expect(try Self.parse("9223372036854775807") == .int(.max))
        #expect(try Self.parse("-9223372036854775808") == .int(.min))
        #expect(try Self.parse("9223372036854775808") == .double(9223372036854775808))
        #expect(try JSONLD.JSON(parsing: Data([0xEF, 0xBB, 0xBF, 0x31])) == .int(1))
    }

    @Test("Text that cannot be held exactly throws", arguments: [
        #"{"a": 1, "a": 2}"#,
        #"{"a": 1, "\u0061": 2}"#,
        #"{"\u00e9": 1, "e\u0301": 2}"#,
        #"{"x": [{"a": 1, "a": 1}]}"#,
        "9223372036854775809",
        "123456789012345678901234567890",
        "1e999",
    ])
    func inexact(text: String) {
        #expect(throws: JSONLD.Error.self) { _ = try Self.parse(text) }
    }

    @Test("Malformed text throws", arguments: [
        "", "{", "[1,]", "[1 2]", "{\"a\"}", "{\"a\":1,}", "{a:1}", "01", "1.", ".5", "+1", "1e", "-", "tru", "nul",
        "\"a", "\"\\x\"", "\"\\u12\"", "\"\\ud800\"", "\"\\ud800\\u0041\"", "\"\n\"", "1 1", "NaN",
    ])
    func malformed(text: String) {
        #expect(throws: JSONLD.Error.self) { _ = try Self.parse(text) }
    }

    @Test("Invalid UTF-8 throws")
    func invalidUTF8() {
        #expect(throws: JSONLD.Error.self) { _ = try JSONLD.JSON(parsing: Data([0x22, 0xFF, 0x22])) }
    }

    @Test("Nesting is limited")
    func nesting() throws {
        let text = String(repeating: "[", count: 10) + String(repeating: "]", count: 10)
        _ = try Self.parse(text, depth: 10)
        #expect(throws: JSONLD.Error.self) { _ = try Self.parse(text, depth: 9) }
        #expect(throws: JSONLD.Error.self) { _ = try Self.parse(String(repeating: "[", count: 200_000)) }
    }

    @Test("An rdf:JSON literal at the edge of Int64 does not trap")
    func rdfJSONLiteral() async throws {
        let line = #"<https://example.com/a> <https://example.com/p> "9223372036854775808"^^<http://www.w3.org/1999/02/22-rdf-syntax-ns#JSON> ."#
        let json = try await JSONLD.fromRDF(JSONLD.NQuads.parseDataset(line))
        #expect(json == [["@id": "https://example.com/a", "https://example.com/p": [["@type": "@json", "@value": .double(9223372036854775808)]]]])
    }
}
