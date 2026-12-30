import Foundation
import Testing
@testable import JSONLD

/// Safe mode promises that every piece of a document either affects the
/// canonical form or makes the call throw. This suite takes documents
/// shaped like real ones, inserts something at every position, and checks
/// exactly that.
///
/// Each insertion is made twice with a different marker inside it. The two
/// canonical forms must differ from the original and from each other, so
/// that text which is only partly covered is noticed as well.
///
/// The content of an `@context` is not varied: JSON-LD gives a definition
/// that nothing uses no meaning. Other insertions without meaning are listed
/// in `expectation(for:_:at:)`, and must leave the form exactly as it is.
@Suite("Safe mode covers the whole document")
struct SafeModeCoverageTests {
    static let documents: [String: String] = [
        "CIP-100": #"""
        {
          "@context": {
            "@language": "en-us",
            "CIP100": "https://github.com/cardano-foundation/CIPs/blob/master/CIP-0100/README.md#",
            "hashAlgorithm": "CIP100:hashAlgorithm",
            "body": {"@id": "CIP100:body", "@context": {
              "references": {"@id": "CIP100:references", "@container": "@set", "@context": {
                "Other": "CIP100:OtherReference",
                "label": "CIP100:reference-label",
                "uri": "CIP100:reference-uri"}},
              "comment": "CIP100:comment",
              "externalUpdates": {"@id": "CIP100:externalUpdates", "@context": {
                "title": "CIP100:update-title", "uri": "CIP100:update-uri"}}}},
            "authors": {"@id": "CIP100:authors", "@container": "@set", "@context": {
              "did": "@id",
              "name": "http://xmlns.com/foaf/0.1/name",
              "witness": {"@id": "CIP100:witness", "@context": {
                "witnessAlgorithm": "CIP100:witnessAlgorithm",
                "publicKey": "CIP100:publicKey",
                "signature": "CIP100:signature"}}}}
          },
          "hashAlgorithm": "blake2b-256",
          "authors": [{"name": "Ada", "witness": {
            "witnessAlgorithm": "ed25519", "publicKey": "00ff", "signature": "ff00"}}],
          "body": {
            "references": [{"@type": "Other", "label": "CIP-100", "uri": "https://example.com/100"}],
            "comment": "A comment",
            "externalUpdates": [{"title": "Blog", "uri": "https://example.com/blog"}]
          }
        }
        """#,
        "CIP-108": #"""
        {
          "@context": {
            "CIP100": "https://github.com/cardano-foundation/CIPs/blob/master/CIP-0100/README.md#",
            "CIP108": "https://github.com/cardano-foundation/CIPs/blob/master/CIP-0108/README.md#",
            "hashAlgorithm": "CIP100:hashAlgorithm",
            "body": {"@id": "CIP108:body", "@context": {
              "references": {"@id": "CIP108:references", "@container": "@set", "@context": {
                "GovernanceMetadata": "CIP100:GovernanceMetadataReference",
                "label": "CIP100:reference-label",
                "uri": "CIP100:reference-uri",
                "referenceHash": {"@id": "CIP108:referenceHash", "@context": {
                  "hashDigest": "CIP108:hashDigest", "hashAlgorithm": "CIP100:hashAlgorithm"}}}},
              "title": "CIP108:title", "abstract": "CIP108:abstract",
              "motivation": "CIP108:motivation", "rationale": "CIP108:rationale"}}
          },
          "hashAlgorithm": "blake2b-256",
          "body": {
            "title": "Withdraw", "abstract": "Short", "motivation": "Because", "rationale": "Reasons",
            "references": [
              {"@type": "GovernanceMetadata", "label": "One", "uri": "ipfs://one",
               "referenceHash": {"hashDigest": "aa", "hashAlgorithm": "blake2b-256"}},
              {"@type": "GovernanceMetadata", "label": "Two", "uri": "ipfs://two"}]
          }
        }
        """#,
        "CIP-119": #"""
        {
          "@context": {
            "CIP100": "https://github.com/cardano-foundation/CIPs/blob/master/CIP-0100/README.md#",
            "CIP119": "https://github.com/cardano-foundation/CIPs/blob/master/CIP-0119/README.md#",
            "hashAlgorithm": "CIP100:hashAlgorithm",
            "body": {"@id": "CIP119:body", "@context": {
              "references": {"@id": "CIP119:references", "@container": "@set", "@context": {
                "Link": "CIP100:LinkReference",
                "label": "CIP100:reference-label",
                "uri": "CIP100:reference-uri"}},
              "paymentAddress": "CIP119:paymentAddress",
              "givenName": "CIP119:givenName",
              "image": {"@id": "CIP119:image", "@context": {
                "ImageObject": "https://schema.org/ImageObject",
                "contentUrl": "CIP119:contentUrl", "sha256": "CIP119:sha256"}},
              "doNotList": "CIP119:doNotList",
              "objectives": "CIP119:objectives"}}
          },
          "hashAlgorithm": "blake2b-256",
          "body": {
            "paymentAddress": "addr1", "givenName": "Ryan", "doNotList": false,
            "image": {"@type": "ImageObject", "contentUrl": "https://example.com/a.png", "sha256": "2a21"},
            "objectives": "Buy an island.",
            "references": [{"@type": "Link", "label": "Site", "uri": "https://example.com/"}]
          }
        }
        """#,
    ]

    /// Terms of every kind that an attacker could add to a context.
    static let extraTerms: JSONLD.JSON = {
        let v = "https://example.com/v#"
        var terms: [String: JSONLD.JSON] = [
            "plain": .string(v + "plain"),
            "hidden": .null,
            "reserved": ["@id": .string(v + "reserved"), "@language": .null],
            "relative": ["@id": .string(v + "relative"), "@type": "@id"],
            "vocabTyped": ["@id": .string(v + "vocabTyped"), "@type": "@vocab"],
            "dated": ["@id": .string(v + "dated"), "@type": "http://www.w3.org/2001/XMLSchema#date"],
            "json": ["@id": .string(v + "json"), "@type": "@json"],
            "untyped": ["@id": .string(v + "untyped"), "@type": "@none"],
            "directed": ["@id": .string(v + "directed"), "@direction": "rtl"],
            "back": ["@reverse": .string(v + "back")],
            "backIndex": ["@reverse": .string(v + "backIndex"), "@container": "@index"],
            "byProperty": ["@id": .string(v + "byProperty"), "@container": "@index", "@index": "plain"],
            "nested": ["@id": .string(v + "nested"), "@nest": "aliasNest"],
        ]
        for container in ["list", "set", "language", "index", "id", "type", "graph"] {
            terms["c_" + container] = ["@id": .string(v + container), "@container": .string("@" + container)]
        }
        for container in ["index", "id"] {
            terms["g_" + container] = ["@id": .string(v + "g" + container), "@container": ["@graph", .string("@" + container)]]
        }
        for keyword in ["Id", "Type", "Value", "Language", "Direction", "Index", "List", "Set", "Graph",
                        "Included", "Nest", "Reverse", "None"] {
            terms["alias" + keyword] = .string("@" + keyword.lowercased())
        }
        return .object(terms)
    }()

    static let keys: [String] = {
        var keys = ["@id", "@type", "@value", "@language", "@direction", "@index", "@list", "@set", "@graph",
                    "@included", "@nest", "@reverse", "@none", "@json", "@default", "@vocab", "@base",
                    "@container", "@prefix", "@protected", "@version", "@import", "@propagate",
                    "@embed", "@explicit", "@null", "@unknown", "unmapped", "rel/ative",
                    "https://example.com/v#plain", "https://example.com/bad iri",
                    "http://www.w3.org/1999/02/22-rdf-syntax-ns#type"]
        if case .object(let terms) = extraTerms { keys += terms.keys.sorted() }
        return keys
    }()

    static func values(_ m: String) -> [JSONLD.JSON] {
        let text = JSONLD.JSON.string(m)
        let iri = JSONLD.JSON.string("https://example.com/" + m)
        let number = JSONLD.JSON.int(m == "markera" ? 5 : 6)
        let node: JSONLD.JSON = ["https://example.com/v#p": text]
        return [
            text, iri, .string("_:" + m), .string("@" + m), number, .double(m == "markera" ? 0.5 : 0.25),
            [text], [text, text], [.null, text], [[text], text], [[text, [text]]],
            ["@value": text], ["@value": text, "@language": "de"], ["@value": "x", "@language": text],
            ["@value": text, "@index": "i"], ["@value": "x", "@index": text], ["@value": .null, "@type": iri],
            ["@value": "x", "@type": iri], ["@value": "x", "@type": text], ["@value": "x", "@direction": "ltr", "@language": text],
            ["@list": [text]], ["@list": ["x"], "@index": text], ["@list": [[text]]], ["@set": [text]],
            ["@set": ["x"], "@index": text], ["@set": [], "@index": text],
            ["@id": iri], ["@id": text], ["@id": .string("_:" + m)], ["@id": iri, "@type": "https://example.com/T"],
            node, [node, node], ["@id": "https://example.com/n", "https://example.com/v#p": text],
            ["@graph": [node]], ["@graph": [text]], ["@graph": [], "@id": iri], ["@included": [node]],
            ["@reverse": ["https://example.com/v#p": node]], ["@reverse": [m: node]],
            [m: "x"], [m: node], [m: []], [m: .null], ["@none": text], ["aliasNone": text], ["en": text],
            ["https://example.com/k": node], [m: ["@index": "own", "https://example.com/v#p": "x"]],
            [m: ["@id": "https://example.com/own", "https://example.com/v#p": "x"]],
            ["unmapped": text], ["@type": iri], ["@type": text], ["@language": text],
        ]
    }

    /// Values with nothing to vary: they can only throw or change the form.
    static let constants: [JSONLD.JSON] = [
        "", .null, true, 0, .double(-0.0), .double(0.1 + 0.2), .double(.infinity), .int(.max),
        [], [[]], [.null], [[], "x"], [:], [[:]], ["@id": .null], ["@value": .null], ["@list": []], ["@set": []],
        ["@graph": []], ["@included": []], ["@reverse": [:]], ["@nest": [:]], ["@nest": []], ["@type": []],
        ["@context": [:]],
    ]

    /// A place in a document. `insert(key, value)` returns a copy with the
    /// entry added there, or nil when it does not fit.
    struct Position {
        let path: String
        let insert: (String, JSONLD.JSON) -> JSONLD.JSON?
    }

    /// Every place in `json` outside its context.
    static func positions(in json: JSONLD.JSON) -> [Position] {
        switch json {
        case .object(let map):
            var out = [Position(path: "object") { key, value in
                map[key] == nil ? .object(map.merging([key: value]) { $1 }) : nil
            }]
            for (name, child) in map where name != "@context" {
                out += positions(in: child).map { inner in
                    Position(path: name + "/" + inner.path) { key, value in
                        inner.insert(key, value).map { .object(map.merging([name: $0]) { $1 }) }
                    }
                }
            }
            return out
        case .array(let items):
            // An array takes a value without a key, so once is enough.
            var out = [Position(path: "array") { key, value in key == keys[0] ? .array(items + [value]) : nil }]
            for (index, child) in items.enumerated() {
                out += positions(in: child).map { inner in
                    Position(path: "\(index)/" + inner.path) { key, value in
                        inner.insert(key, value).map { var copy = items; copy[index] = $0; return .array(copy) }
                    }
                }
            }
            return out
        default:
            // A scalar, spelled out so that it can carry more entries. The
            // empty key adds none.
            return ["@value", "@list", "@set"].map { wrapper in
                Position(path: "scalar " + wrapper) { key, value in 
                    key == wrapper ? nil : key.isEmpty ? [wrapper: json] : [wrapper: json, key: value]
                }
            }
        }
    }

    enum Expectation {
        /// The form changes, and depends on the marker, or the call throws.
        case covered
        /// The form stays the same.
        case unchanged
        /// The form is that of the spelled out scalar, or the call throws.
        case unchangedOrInvalid
        /// Only the label of a blank node varies, so the marker has no effect.
        case label
    }

    static func expectation(for key: String, _ value: JSONLD.JSON, at path: String) -> Expectation {
        // A null among other values.
        if path.hasSuffix("array") { return value == .null ? .unchanged : isLabel(value) ? .label : .covered }
        // A mapped key without a value.
        let isMapped = key.hasPrefix("http") && !key.contains(" ")
            || ["plain", "reserved", "relative", "vocabTyped", "dated", "untyped", "directed", "back", "backIndex",
                "byProperty", "nested"].contains(key)
            || key.hasPrefix("c_") || key.hasPrefix("g_")
        if isMapped, value == .null || (key != "c_list" && (value == [] || value == [.null])) {
            // Beside `@value`, `@list` or `@set` no property is valid.
            return path.hasSuffix("object") ? .unchanged : .unchangedOrInvalid
        }
        guard path.hasSuffix("object"), key != "json" else { return .covered }

        let takesIRI = ["@id", "@type", "aliasId", "aliasType", "did", "relative", "vocabTyped"].contains(key)
        if isLabel(value) || (takesIRI && [.string("_:markera"), .string("_:markerb")].contains(value)) { return .label }
        return .covered
    }

    private static func isLabel(_ value: JSONLD.JSON) -> Bool {
        value == ["@id": "_:markera"] || value == ["@id": "_:markerb"]
    }

    static func document(_ name: String) throws -> JSONLD.JSON {
        guard case .object(var map) = try JSONLD.JSON(parsing: Data(documents[name]!.utf8)) else { return .null }
        map["@context"] = [extraTerms, map["@context"]!]
        return .object(map)
    }

    static func options(allowRelativeTypes: Bool = false) -> JSONLD.Options {
        var options = JSONLD.Options()
        options.safeMode = true
        options.allowRelativeTypes = allowRelativeTypes
        options.canonicalizationWorkFactor = 3
        return options
    }

    private struct Case: Sendable {
        let label: String
        let first: JSONLD.JSON
        let second: JSONLD.JSON?
        let expectation: Expectation
        /// The document with the scalar at this position spelled out.
        var spelledOut: JSONLD.JSON? = nil
        /// Whether the value names the node around it.
        var isIdentifier = false
    }

    private static func form(_ document: JSONLD.JSON, _ options: JSONLD.Options) async -> String? {
        try? await JSONLD.canonize(document, options: options)
    }

    @Test("Anything inserted anywhere changes the canonical form or throws",
          arguments: ["CIP-100", "CIP-108", "CIP-119"], [false, true])
    func insertedContent(name: String, allowsRelativeTypes: Bool) async throws {
        let options = Self.options(allowRelativeTypes: allowsRelativeTypes)
        let document = try Self.document(name)
        let original = try await JSONLD.canonize(document, options: options)

        var cases: [Case] = []
        let pairs = zip(Self.values("markera"), Self.values("markerb")).map { ($0, Optional($1)) }
            + Self.constants.map { ($0, nil) }
        for position in Self.positions(in: document) {
            for key in Self.keys {
                for (a, b) in pairs {
                    guard let first = position.insert(key, a) else { continue }
                    // The option exempts a relative value of `@type`.
                    if allowsRelativeTypes, Self.hasRelativeType(first, unlike: document) { continue }
                    cases.append(Case(label: "\(position.path) + \(key): \(a)", first: first, second: b.flatMap { position.insert(key, $0) },
                                      expectation: Self.expectation(for: key, a, at: position.path),
                                      spelledOut: position.path.hasSuffix("object") || position.path.hasSuffix("array")
                                          ? nil : position.insert("", .null),
                                      isIdentifier: ["@id", "aliasId", "did", "@nest", "aliasNest"].contains(key)))
                }
            }
        }
        // Everything at one position, and a sample of the rest: all of it
        // takes minutes. Set JSONLD_FULL_COVERAGE to run every case.
        let full = ProcessInfo.processInfo.environment["JSONLD_FULL_COVERAGE"] != nil
        let selected = cases.enumerated().filter { index, item in
            full || index % 101 == 0 || (name == "CIP-108" && !allowsRelativeTypes && item.label.hasPrefix("body/object "))
        }.map(\.element)
        let chunk = max(1, selected.count / 8)
        let results = await withTaskGroup(of: (Int, [String]).self) { group in
            for start in stride(from: 0, to: selected.count, by: chunk) {
                let part: [Case] = Array(selected[start..<min(start + chunk, selected.count)])
                group.addTask {
                    var covered = 0
                    var failures: [String] = []
                    for item in part {
                        let first = await Self.form(item.first, options)
                        if first != nil { covered += 1 }
                        switch item.expectation {
                        case .covered: break
                        case .unchanged:
                            if first?.utf8.elementsEqual(original.utf8) != true { failures.append("not equivalent: " + item.label) }
                            continue
                        case .unchangedOrInvalid:
                            if let first, let plain = item.spelledOut, await Self.form(plain, options) != first {
                                failures.append("not equivalent: " + item.label)
                            }
                            continue
                        case .label:
                            if let second = item.second, await Self.form(second, options) != first {
                                failures.append("label covered: " + item.label)
                            }
                            // Naming an unnamed node adds nothing. Any other value does.
                            if first == original, !item.isIdentifier { failures.append("unchanged: " + item.label) }
                            continue
                        }
                        if let first, first.utf8.elementsEqual(original.utf8) {
                            failures.append("unchanged: " + item.label)
                        } else if let first, let second = item.second, await Self.form(second, options) == first {
                            failures.append("marker not covered: " + item.label)
                        }
                    }
                    return (covered, failures)
                }
            }
            return await group.reduce(into: (0, [String]())) { $0.0 += $1.0; $0.1 += $1.1 }
        }
        #expect(results.1.isEmpty, "\(results.1.count) of \(selected.count), such as \(results.1.sorted().prefix(20).joined(separator: "\n"))")
        // Throwing on everything would pass too, and prove nothing.
        #expect(results.0 > selected.count / 200)
    }

    private static func hasRelativeType(_ json: JSONLD.JSON, unlike original: JSONLD.JSON) -> Bool {
        func count(_ json: JSONLD.JSON) -> Int {
            switch json {
            case .array(let items): return items.map(count).reduce(0, +)
            case .object(let map):
                return map.map { key, value in
                    guard key == "@type" else { return count(value) }
                    if case .array(let types) = value { return types.count }
                    return 1
                }.reduce(0, +)
            default: return 0
            }
        }
        return count(json) != count(original)
    }

    @Test("Removing or changing any value changes the canonical form", arguments: ["CIP-100", "CIP-108", "CIP-119"])
    func changedValues(name: String) async throws {
        let document = try Self.document(name)
        let original = try await JSONLD.canonize(document, options: Self.options())
        func variants(_ json: JSONLD.JSON) -> [JSONLD.JSON] {
            switch json {
            case .object(let map):
                return map.filter { $0.key != "@context" }.flatMap { key, value -> [JSONLD.JSON] in
                    var removed = map
                    removed[key] = nil
                    return [.object(removed)] + variants(value).map { .object(map.merging([key: $0]) { $1 }) }
                }
            case .array(let items):
                return items.indices.flatMap { index -> [JSONLD.JSON] in
                    var removed = items
                    removed.remove(at: index)
                    return [.array(removed)] + variants(items[index]).map { var copy = items; copy[index] = $0; return .array(copy) }
                }
            default: return ["changed"]
            }
        }
        for variant in variants(document) {
            #expect(await Self.form(variant, Self.options()) != original)
        }
    }
}
