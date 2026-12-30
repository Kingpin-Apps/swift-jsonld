import Foundation
import Testing
@testable import JSONLD

/// What safe mode rejects, and what it accepts.
@Suite("Safe mode")
struct SafeModeTests {
    private static let v = "https://example.com/v#"

    private static func canonize(
        _ json: String, safe: Bool = true, _ configure: (inout JSONLD.Options) -> Void = { _ in }
    ) async throws -> String {
        var options = JSONLD.Options()
        options.safeMode = safe
        configure(&options)
        return try await JSONLD.canonize(JSONLD.JSON(parsing: Data(json.utf8)), options: options)
    }

    @Test("Content without an RDF form throws", arguments: [
        #""@language": "I REJECT""#,
        #""@direction": "ltr""#,
        #""@index": "I REJECT""#,
        #""@none": "I REJECT""#,
        #""@included": []"#,
        #""@reverse": {}"#,
        #""@nest": {}"#,
        #""unmapped": []"#,
        #""unmapped": null"#,
        #""p": {"@value": null}"#,
        #""p": {"@value": null, "@type": "https://example.com/i-reject"}"#,
        #""p": {"@list": ["x", null]}"#,
        #""p": {"@list": null}"#,
        #""l": ["x", null]"#,
        #""l": [null]"#,
        #""m": {"I REJECT": []}"#,
        #""m": {"I REJECT": null}"#,
        #""@reverse": {"unmapped": []}"#,
        #""@id": [], "p": "x""#,
        #""@graph": [{"@id": "https://example.com/i-reject", "p": []}]"#,
        #""@graph": [{"@id": "_:I-REJECT"}]"#,
        #""_:I-REJECT": "x""#,
        #""_:I-REJECT": null"#,
        #""https://example.com/I REJECT": []"#,
        #""@reverse": {"https://example.com/I REJECT": null}"#,
        #""p": {"@value": "x", "@index": "I REJECT"}"#,
        #""p": {"@value": "x", "@direction": "rtl"}"#,
        #""p": {"@list": ["x"], "@index": "I REJECT"}"#,
        #""p": {"@set": ["x"], "@index": "I REJECT"}"#,
        #""p": {"@id": "I REJECT"}"#,
        #""p": 0.30000000000000004"#,
        #""p": -0.0"#,
        #""@graph": ["I REJECT"]"#,
        #""@graph": [{"@id": "https://example.com/i-reject"}]"#,
        #""@reverse": {"unmapped": {"p": "I REJECT"}}"#,
        #""@id": null"#,
        #""@id": "@reject""#,
        #""@type": []"#,
        #""@type": "@reject""#,
    ])
    func uncoveredContent(entry: String) async throws {
        let context = #"""
        "@context": {"p": "\#(Self.v)p", "q": "\#(Self.v)q", "l": {"@id": "\#(Self.v)l", "@container": "@list"},
          "m": {"@id": "\#(Self.v)m", "@container": "@index"}}, "q": "I APPROVE"
        """#
        _ = try await Self.canonize("{\(context)}")
        await #expect(throws: JSONLD.Error.self) { _ = try await Self.canonize("{\(context), \(entry)}") }
    }

    @Test("Content that means nothing is accepted and leaves the form as it is", arguments: [
        (#""p": "x", "q": null"#, #""p": "x""#),
        (#""p": "x", "q": []"#, #""p": "x""#),
        (#""p": "x", "q": [null, null]"#, #""p": "x""#),
        (#""p": "x", "l": null"#, #""p": "x""#),
        (#""p": "x", "back": []"#, #""p": "x""#),
        (#""p": "x", "@reverse": {"q": []}"#, #""p": "x""#),
        (#""p": ["x", null]"#, #""p": "x""#),
        (#""p": ["x", "x"]"#, #""p": "x""#),
        (#""@type": ["\#(v)T", "\#(v)T"], "p": "x""#, #""@type": "\#(v)T", "p": "x""#),
        (#""@id": "_:a", "p": {"@id": "_:b", "q": "x"}"#, #""p": {"q": "x"}"#),
        (#""p": {"@id": "_:a"}, "q": {"@id": "_:a"}"#, #""p": {"@id": "_:z"}, "q": {"@id": "_:z"}"#),
    ])
    func equivalentContent(entries: String, simpler: String) async throws {
        let context = #"""
        "@context": {"p": "\#(Self.v)p", "q": "\#(Self.v)q", "l": {"@id": "\#(Self.v)l", "@container": "@list"},
          "back": {"@reverse": "\#(Self.v)back"}}
        """#
        #expect(try await Self.canonize("{\(context), \(entries)}") == Self.canonize("{\(context), \(simpler)}"))
    }

    @Test("Empty lists and shared blank node labels change the form")
    func meaningfulContent() async throws {
        let context = #""@context": {"p": "\#(Self.v)p", "q": "\#(Self.v)q", "l": {"@id": "\#(Self.v)l", "@container": "@list"}}"#
        func form(_ entries: String) async throws -> String { try await Self.canonize("{\(context), \(entries)}") }
        let plain = try await form(#""p": "x""#)
        #expect(try await form(#""p": "x", "l": []"#) != plain)
        #expect(try await form(#""p": "x", "q": {"@list": []}"#) != plain)
        #expect(try await form(#""l": [[]]"#) != form(#""l": []"#))
        #expect(try await form(#""p": {"@id": "_:a"}, "q": {"@id": "_:a"}"#) != form(#""p": {"@id": "_:a"}, "q": {"@id": "_:b"}"#))
    }

    @Test("A relative @type throws unless it is allowed")
    func relativeType() async throws {
        let context = #""@context": {"p": "\#(Self.v)p", "kind": "@type", "typed": {"@id": "\#(Self.v)t", "@container": "@type"}}"#
        let document = #"{\#(context), "@type": "Other", "p": "x"}"#
        await #expect(throws: JSONLD.Error.self) { _ = try await Self.canonize(document) }

        let allowed = try await Self.canonize(document) { $0.allowRelativeTypes = true }
        #expect(allowed == "_:c14n0 <\(Self.v)p> \"x\" .\n")
        #expect(try await Self.canonize(document, safe: false) == allowed)

        // The option is about a key spelled `@type`, and nothing else.
        for other in [
            #"{\#(context), "kind": "Other", "p": "x"}"#,
            #"{\#(context), "typed": {"Other": {"p": "x"}}}"#,
            #"{\#(context), "@type": "@Other", "p": "x"}"#,
            #"{\#(context), "@type": "bad iri:x", "p": "x"}"#,
            #"{\#(context), "@id": "https://example.com/hidden", "@type": "Other"}"#,
            #"{\#(context), "http://www.w3.org/1999/02/22-rdf-syntax-ns#type": {"@id": "Other"}, "p": "x"}"#,
        ] {
            await #expect(throws: JSONLD.Error.self) {
                _ = try await Self.canonize(other) { $0.allowRelativeTypes = true }
            }
        }
    }

    @Test("@language beside other entries does not erase the node")
    func languageOnNode() async throws {
        let json = #"{"@context": {"p": "\#(Self.v)p"}, "p": {"@language": "en", "p": "kept"}}"#
        #expect(try await Self.canonize(json, safe: false).contains("\"kept\""))
        await #expect(throws: JSONLD.Error.self) { _ = try await Self.canonize(json) }
    }

    @Test("Two entries for one keyword throw in every mode", arguments: [
        #""@id": "https://example.com/a", "id": "https://example.com/b""#,
        #""p": {"@value": "a", "value": "b"}"#,
        #""p": {"@list": ["a"], "list": ["b"]}"#,
        #""@nest": [{"@id": "https://example.com/a"}, {"id": "https://example.com/b"}], "p": "x""#,
    ])
    func collidingKeywords(entries: String) async {
        let json = #"{"@context": {"p": "\#(Self.v)p", "id": "@id", "value": "@value", "list": "@list"}, \#(entries)}"#
        let error = await #expect(throws: JSONLD.Error.self) { _ = try await Self.canonize(json, safe: false) }
        #expect(error?.code == "colliding keywords")
    }

    @Test("Two terms for one JSON property keep both values")
    func jsonTermsAccumulate() async throws {
        let json = #"""
        {"@context": {"a": {"@id": "\#(Self.v)j", "@type": "@json"}, "b": {"@id": "\#(Self.v)j", "@type": "@json"}},
         "a": {"k": 1}, "b": {"k": 2}}
        """#
        let form = try await Self.canonize(json)
        #expect(form.contains(#"{\"k\":1}"#) && form.contains(#"{\"k\":2}"#))
    }

    @Test("A document may leave context definitions unused")
    func unusedDefinitions() async throws {
        let json = #"{"@context": {"p": "\#(Self.v)p", "unused": "\#(Self.v)u"}, "p": "x"}"#
        _ = try await Self.canonize(json)
    }

    @Test("Flattening reports content that no node holds")
    func flatten() async throws {
        var options = JSONLD.Options()
        options.safeMode = true
        let node: JSONLD.JSON = ["@id": "https://example.com/a", "https://example.com/v#p": "x"]
        #expect(try await JSONLD.flatten([node, node], options: options) == JSONLD.flatten([node], options: options))
        await #expect(throws: JSONLD.Error.self) { _ = try await JSONLD.flatten([node, ["@value": "lost"]], options: options) }
    }
}
