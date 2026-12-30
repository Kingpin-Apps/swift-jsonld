import Foundation
import Testing
@testable import JSONLD

/// Different input must not become equal on its way to the canonical form.
@Suite("Exact identifiers and literals")
struct ExactnessTests {
    private static let v = "https://example.com/v#"
    private static let composed = "\u{E9}"
    private static let decomposed = "e\u{301}"

    private static func canonize(_ document: JSONLD.JSON, base: String? = nil) async throws -> String {
        var options = JSONLD.Options()
        options.base = base.flatMap(URL.init(string:))
        return try await JSONLD.canonize(document, options: options)
    }

    private static func differ(_ a: String, _ b: String) -> Bool { !a.utf8.elementsEqual(b.utf8) }

    @Test("Strings that differ only in Unicode normalization stay different")
    func normalization() async throws {
        let a = try await Self.canonize([Self.v + "p": .string(Self.composed)])
        let b = try await Self.canonize([Self.v + "p": .string(Self.decomposed)])
        #expect(Self.differ(a, b))
        #expect(a.unicodeScalars.contains("\u{E9}") && !b.unicodeScalars.contains("\u{E9}"))
        // Both at once are two values.
        let both = try await Self.canonize([Self.v + "p": [.string(Self.composed), .string(Self.decomposed)]])
        #expect(both.split(separator: "\n").count == 2)
    }

    @Test("A term matches only the spelling the context defines")
    func termSpelling() async throws {
        let context: JSONLD.JSON = [Self.composed: .string(Self.v + "p")]
        var options = JSONLD.Options()
        options.safeMode = true
        _ = try await JSONLD.canonize(["@context": context, Self.composed: "x"], options: options)
        await #expect(throws: JSONLD.Error.self) {
            _ = try await JSONLD.canonize(["@context": context, Self.decomposed: "x"], options: options)
        }
        await #expect(throws: JSONLD.Error.self) {
            _ = try await JSONLD.canonize(
                ["@context": [context, [Self.decomposed: .string(Self.v + "q")]], Self.composed: "x"], options: options)
        }
    }

    @Test("Nodes whose @id differs only in Unicode normalization are not merged")
    func nodeIdentifiers() async throws {
        let nodes: JSONLD.JSON = [
            ["@id": .string("https://example.com/" + Self.composed), Self.v + "p": "a"],
            ["@id": .string("https://example.com/" + Self.decomposed), Self.v + "p": "b"],
        ]
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.flatten(nodes) }
    }

    @Test("Doubles print sixteen correct digits", arguments: [
        (0.1, "1.0E-1"), (5.3, "5.3E0"), (123.456, "1.23456E2"), (-2.5e-10, "-2.5E-10"), (1e21, "1.0E21"),
        (9.999999999999999e22, "9.999999999999999E22"), (1.7976931348623157e308, "1.797693134862316E308"),
        (5e-324, "4.940656458412465E-324"), (1234567890.1234567, "1.234567890123457E9"), (0, "0.0E0"),
    ])
    func canonicalDoubles(value: Double, expected: String) {
        #expect(XSDNumber.canonicalDouble(value) == expected)
    }

    @Test("JSON numbers print the shortest text that reads back as the same number")
    func shortestDoubles() {
        for value in [1e-27, 1e-27.nextUp, 0.1, 0.1.nextUp, 0.1.nextDown, 1e21, 1e23, 333333333.33333329] {
            #expect(Double(ECMADouble.toString(value)) == value)
        }
        #expect(ECMADouble.toString(1e-27) == "1e-27")
        #expect(ECMADouble.toString(0.1) != ECMADouble.toString(0.1.nextUp))
    }

    @Test("An explicit datatype is kept for native numbers")
    func explicitDatatypes() async throws {
        let xsd = "http://www.w3.org/2001/XMLSchema#"
        func form(_ value: JSONLD.JSON, _ type: String) async throws -> String {
            try await Self.canonize([Self.v + "p": ["@value": value, "@type": .string(type)]])
        }
        #expect(try await form(5, xsd + "string") == "_:c14n0 <\(Self.v)p> \"5\" .\n")
        #expect(try await form(true, xsd + "string") == "_:c14n0 <\(Self.v)p> \"true\" .\n")
        #expect(try await form(.double(5), Self.v + "T") == "_:c14n0 <\(Self.v)p> \"5\"^^<\(Self.v)T> .\n")
        #expect(try await form(5, xsd + "double") == "_:c14n0 <\(Self.v)p> \"5.0E0\"^^<\(xsd)double> .\n")
    }

    @Test("Relative references keep the characters they are written with", arguments: [
        ("a b", "https://example.com/dir/a b"),
        ("caf\u{E9}", "https://example.com/dir/caf\u{E9}"),
        ("caf%C3%A9", "https://example.com/dir/caf%C3%A9"),
        ("../x/./y", "https://example.com/x/y"),
        ("?q=1", "https://example.com/dir/doc?q=1"),
        ("#f", "https://example.com/dir/doc#f"),
        ("//other/p", "https://other/p"),
        ("", "https://example.com/dir/doc"),
    ])
    func relativeReferences(reference: String, expected: String) {
        let resolved = JSONLD.resolveAgainstBase(reference, base: "https://example.com/dir/doc")
        #expect(resolved.utf8.elementsEqual(expected.utf8), "\(resolved)")
    }

    @Test("Different @base values give different identifiers")
    func baseSpelling() async throws {
        func form(_ base: String) async throws -> String {
            try await Self.canonize(["@context": ["@base": .string(base)], "@id": "x", Self.v + "p": "v"])
        }
        #expect(Self.differ(try await form("https://example.com/\u{E9}/"), try await form("https://example.com/%C3%A9/")))
    }

    @Test("Removing dot segments takes linear time")
    func dotSegments() {
        let start = ContinuousClock.now
        #expect(JSONLD.removeDotSegments(String(repeating: "/a/..", count: 50_000)) == "/")
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test("Only ASCII letters form a scheme or a language tag")
    func asciiOnly() {
        #expect(!RDFTerm.isWellFormedIRI("h\u{E9}llo:x"))
        #expect(!JSONLD.isAbsoluteIRI("h\u{E9}llo:x"))
        #expect(!RDFTerm.isWellFormedLanguageTag("fran\u{E7}ais"))
        #expect(!RDFTerm.isWellFormedLanguageTag("en-\u{661}"))
        #expect(RDFTerm.isWellFormedLanguageTag("de-DE-1996"))
    }

    @Test("N-Quads escapes what would break a line")
    func escaping() throws {
        let quad = JSONLD.Quad(
            subject: .iri("https://example.com/a>b"), predicate: .iri(Self.v + "p"),
            object: .literal(JSONLD.Literal(value: "a\r\nb\"\u{301}\u{7F}\u{8}")), graph: nil)
        let line = JSONLD.NQuads.serialize(quad: quad)
        #expect(line == #"<https://example.com/a\u003Eb> <https://example.com/v#p> "a\r\nb\"\#u{301}\u007F\b" ."#)
        #expect(try JSONLD.NQuads.parse(line) == [quad])
    }
}
