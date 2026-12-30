import Foundation

extension JSONLD {
    /// Deserialize JSON-LD to RDF — [JSON-LD 1.1 API §10](https://www.w3.org/TR/json-ld11-api/#deserialize-json-ld-to-rdf-algorithm).
    ///
    /// Walks an expanded JSON-LD document, producing one quad per
    /// (subject, predicate, object) triple. Subjects come from
    /// `@id` (or generated blank-node ids); predicates from property
    /// IRIs; objects from value objects, references, or nested nodes.
    ///
    /// Lists generate the standard `rdf:first`/`rdf:rest`/`rdf:nil` chain.
    ///
    /// RDF has no place for some of what an expanded document can hold.
    /// With `options.safeMode`, the first such piece throws instead of
    /// being dropped, so the dataset covers everything the input says.
    static func toRDF(expanded: JSON, options: Options) async throws(JSONLD.Error) -> Dataset {
        var emitter = QuadEmitter(allowRelativeTypes: options.allowRelativeTypes)
        await emitter.walkTopLevel(expanded)
        if let dropped = emitter.firstDropped {
            try options.dropped(dropped, code: "invalid term")
        }
        return emitter.dataset
    }
}

/// The functions that recurse are `async` so that their frames live on the
/// heap: a nested document would soon fill the small stack of a task.
private struct QuadEmitter {
    let allowRelativeTypes: Bool
    var dataset = JSONLD.Dataset()
    /// What the first dropped piece of content was, if any.
    private(set) var firstDropped: String?
    private var bnCounter = 0
    /// Rename map for explicit `_:` labels from the input. Each
    /// distinct input label gets its own fresh `_:b<n>` so an input
    /// `"_:b0"` reference doesn't collide with the `_:b0` we'd hand
    /// out as the implicit id for an anonymous outer node
    /// ([§10.3 Blank Node Identifier Generation](https://www.w3.org/TR/json-ld11-api/#dfn-blank-node-identifier-generation),
    /// `t0119`).
    private var blankRenames: [[UInt8]: String] = [:]

    private static let rdfFirst = "http://www.w3.org/1999/02/22-rdf-syntax-ns#first"
    private static let rdfRest = "http://www.w3.org/1999/02/22-rdf-syntax-ns#rest"
    private static let rdfNil = "http://www.w3.org/1999/02/22-rdf-syntax-ns#nil"
    private static let rdfType = "http://www.w3.org/1999/02/22-rdf-syntax-ns#type"

    init(allowRelativeTypes: Bool) {
        self.allowRelativeTypes = allowRelativeTypes
    }

    /// Records that `what` does not reach the dataset.
    private mutating func drop(_ what: @autoclosure () -> String) {
        if firstDropped == nil { firstDropped = what() }
    }

    mutating func nextBN() -> String {
        defer { bnCounter += 1 }
        return "_:b\(bnCounter)"
    }

    /// Resolve an input `_:` label to its fresh, collision-free form.
    mutating func renameBlank(_ id: String) -> String {
        let key = Array(id.utf8)
        if let r = blankRenames[key] { return r }
        let fresh = nextBN()
        blankRenames[key] = fresh
        return fresh
    }

    mutating func walkTopLevel(_ element: JSONLD.JSON) async {
        switch element {
        case .array(let items):
            for item in items { await walkTopLevel(item) }
        case .object(let map):
            await emitUnreferenced(map, graphName: nil)
        default:
            drop("a value that belongs to no property")
        }
    }

    /// Emits a node that no property points to. Only its own statements
    /// can bring it into the dataset.
    mutating func emitUnreferenced(_ map: [String: JSONLD.JSON], graphName: JSONLD.Term?) async {
        if await !emitNode(map, graphName: graphName).hasStatements {
            drop("a node without statements")
        }
    }

    /// Emit quads for one node object. Returns the subject term so
    /// callers nesting this node as an object can reference it, and
    /// whether any quad uses it already.
    @discardableResult
    mutating func emitNode(
        _ map: [String: JSONLD.JSON], graphName: JSONLD.Term?
    ) async -> (term: JSONLD.Term, hasStatements: Bool) {
        // Skip value / list objects — they're objects of triples, not subjects.
        if map["@value"] != nil { return (objectFromValue(map), false) }
        if map["@list"] != nil { return (await objectFromList(map, graphName: graphName), false) }

        let subject: JSONLD.Term
        if case .string(let id) = map["@id"] ?? .null {
            if id.hasPrefix("_:") { subject = .blankNode(renameBlank(id)) }
            else { subject = .iri(id) }
        } else {
            subject = .blankNode(nextBN())
        }
        var hasStatements = false

        // Sorted, so that the same input always gets the same labels.
        for key in map.keys.sorted() {
            let value = map[key]!
            switch key {
            case "@id":
                continue

            case "@type":
                for t in expandToStringArray(value) {
                    let object: JSONLD.Term = t.hasPrefix("_:") ? .blankNode(renameBlank(t)) : .iri(t)
                    if RDFTerm.isRelativeType(t) {
                        if !allowRelativeTypes { drop("the relative type '\(t)'") }
                        continue
                    }
                    if emitQuad(
                        subject: subject,
                        predicate: .iri(Self.rdfType),
                        object: object,
                        graph: graphName
                    ) { hasStatements = true }
                }

            case "@graph":
                let inner = items(of: value)
                if inner.isEmpty { drop("an empty @graph") }
                for item in inner {
                    guard case .object(let inMap) = item else {
                        drop("a value inside @graph")
                        continue
                    }
                    await emitUnreferenced(inMap, graphName: subject)
                    hasStatements = true
                }

            // @included — emit each item as a node in the current graph
            // ([JSON-LD 1.1 API §10.1 step 5](https://www.w3.org/TR/json-ld11-api/#deserialize-json-ld-to-rdf-algorithm)).
            case "@included":
                let inner = items(of: value)
                if inner.isEmpty { drop("an empty @included") }
                for item in inner {
                    guard case .object(let inMap) = item else {
                        drop("a value inside @included")
                        continue
                    }
                    await emitUnreferenced(inMap, graphName: graphName)
                }

            // @reverse — for each predicate within, emit each child as
            // a subject with an edge pointing back to the outer subject.
            case "@reverse":
                guard case .object(let rmap) = value, !rmap.isEmpty else {
                    drop("an empty @reverse")
                    continue
                }
                for predIRI in rmap.keys.sorted() {
                    if predIRI.hasPrefix("@") {
                        drop("\(predIRI) inside @reverse")
                        continue
                    }
                    let children = items(of: rmap[predIRI]!)
                    for item in children {
                        guard case .object(let inner) = item, inner["@value"] == nil, inner["@list"] == nil else {
                            drop("a value that is not a node for the reverse property \(predIRI)")
                            continue
                        }
                        let child = await emitNode(inner, graphName: graphName).term
                        if emitQuad(
                            subject: child,
                            predicate: .iri(predIRI),
                            object: subject,
                            graph: graphName
                        ) { hasStatements = true }
                    }
                }

            case _ where key.hasPrefix("@"):
                // `@index`, or a keyword that means nothing on a node.
                drop("\(key) on a node")

            default:
                // No values say as much as no property.
                for item in items(of: value) {
                    guard let object = await object(from: item, graphName: graphName) else {
                        drop("a value of \(key) that names no node")
                        continue
                    }
                    if emitQuad(subject: subject, predicate: .iri(key), object: object, graph: graphName) {
                        hasStatements = true
                    }
                }
            }
        }

        return (subject, hasStatements)
    }

    private func items(of value: JSONLD.JSON) -> [JSONLD.JSON] {
        if case .array(let items) = value { return items }
        return [value]
    }

    /// The term for one value of a property or list, after emitting the
    /// quads it consists of. Nil when the value has no RDF form.
    private mutating func object(from item: JSONLD.JSON, graphName: JSONLD.Term?) async -> JSONLD.Term? {
        switch item {
        case .object(let inner):
            // `{"@id": null}` — explicit null id from a keyword-form
            // string that resolved to nothing (te122). The slot
            // survives expansion to keep the property visible, but
            // it represents no RDF identity, so no triple emits.
            if inner.count == 1, case .some(.null) = inner["@id"] { return nil }
            return await emitNode(inner, graphName: graphName).term
        case .string(let s):
            // Bare string (shouldn't happen after expansion, but tolerate).
            return .literal(JSONLD.Literal(value: s))
        default:
            return nil
        }
    }

    mutating func objectFromValue(_ map: [String: JSONLD.JSON]) -> JSONLD.Term {
        guard let raw = map["@value"] else { return .literal(JSONLD.Literal(value: "")) }
        // `@direction` counts as dropped: N-Quads cannot express it, and
        // this package does not support `rdfDirection`.
        for key in map.keys.sorted() where key != "@value" && key != "@type" && key != "@language" {
            drop("\(key) of a value")
        }
        var datatype: String? = nil
        var lang: String? = nil
        var direction: String? = nil
        switch map["@type"] {
        case nil: break
        case .string(let t): datatype = t
        default: drop("the @type of a value")
        }
        if case .string(let l) = map["@language"] ?? .null {
            lang = l
            if datatype == nil { datatype = JSONLD.Literal.rdfLangString }
        }
        if case .string(let d) = map["@direction"] ?? .null { direction = d }

        // @type: @json — JSON-canonicalize the raw value (RFC 8785-ish)
        // and emit as rdf:JSON.
        if datatype == "@json" {
            if !JCS.isExact(raw) { drop("a number that JSON canonicalization changes") }
            let canonical = JCS.canonicalize(raw)
            return .literal(JSONLD.Literal(value: canonical, datatype: JSONLD.Literal.rdfJSON))
        }

        let value: String
        let native: String
        switch raw {
        case .string(let s):
            value = s
            native = JSONLD.Literal.xsdString
        case .int(let i):
            native = JSONLD.Literal.xsdInteger
            // Integers coerced to xsd:double get canonical double form.
            if datatype == JSONLD.Literal.xsdDouble {
                value = XSDNumber.canonicalDouble(Double(i))
                if Int64(exactly: Double(i)) != i || Double(value) != Double(i) {
                    drop("a digit of the number \(i)")
                }
            } else {
                value = String(i)
            }
        case .double(let d):
            // [§8.6 Object to RDF](https://www.w3.org/TR/json-ld11-api/#object-to-rdf):
            // a number with no fractional part and an absolute value
            // below 10^21 is written as an integer unless the datatype
            // says xsd:double — so `1.0` and `1` give the same literal,
            // as in jsonld.js. Fractional or huge values use the
            // canonical double form.
            let integral = d.isFinite && d.truncatingRemainder(dividingBy: 1) == 0 && abs(d) < 1e21
            if integral, datatype != JSONLD.Literal.xsdDouble {
                native = JSONLD.Literal.xsdInteger
                value = XSDNumber.integerLexical(d)
            } else {
                native = JSONLD.Literal.xsdDouble
                value = XSDNumber.canonicalDouble(d)
            }
            if Double(value) != d || (d == 0 && d.sign == .minus) { drop("a digit of the number \(d)") }
        case .bool(let b):
            value = b ? "true" : "false"
            native = JSONLD.Literal.xsdBoolean
        default:
            drop("a value that is not a scalar")
            value = ""
            native = JSONLD.Literal.xsdString
        }
        return .literal(JSONLD.Literal(value: value, datatype: datatype ?? native, language: lang, direction: direction))
    }

    mutating func objectFromList(_ map: [String: JSONLD.JSON], graphName: JSONLD.Term?) async -> JSONLD.Term {
        for key in map.keys.sorted() where key != "@list" { drop("\(key) of a list") }
        let items = items(of: map["@list"]!)
        if items.isEmpty { return .iri(Self.rdfNil) }

        // Generate fresh blank nodes for each cell, link them.
        let cells = (0..<items.count).map { _ in nextBN() }
        for (idx, item) in items.enumerated() {
            let cell = JSONLD.Term.blankNode(cells[idx])
            if let first = await object(from: item, graphName: graphName) {
                emitQuad(subject: cell, predicate: .iri(Self.rdfFirst), object: first, graph: graphName)
            } else {
                drop("a list item that names no node")
            }
            let rest: JSONLD.Term = idx == items.count - 1 ? .iri(Self.rdfNil) : .blankNode(cells[idx + 1])
            emitQuad(subject: cell, predicate: .iri(Self.rdfRest), object: rest, graph: graphName)
        }
        return .blankNode(cells[0])
    }

    /// True when this term, lexically, would survive serialization to
    /// N-Quads as a well-formed RDF term per [RFC 3987 IRI](https://www.rfc-editor.org/rfc/rfc3987)
    /// + [BCP 47 language tag](https://www.rfc-editor.org/rfc/bcp47).
    func isWellFormed(term: JSONLD.Term) -> Bool {
        switch term {
        case .iri(let s): return RDFTerm.isWellFormedIRI(s)
        case .blankNode: return true
        case .literal(let lit):
            if !RDFTerm.isWellFormedIRI(lit.datatype) { return false }
            if let lang = lit.language, !RDFTerm.isWellFormedLanguageTag(lang) { return false }
            return true
        }
    }

    func expandToStringArray(_ value: JSONLD.JSON) -> [String] {
        switch value {
        case .string(let s): return [s]
        case .array(let arr):
            return arr.compactMap { if case .string(let s) = $0 { return s } else { return nil } }
        default: return []
        }
    }

    /// Adds a quad. False when it is dropped as ill-formed.
    @discardableResult
    mutating func emitQuad(subject: JSONLD.Term, predicate: JSONLD.Term, object: JSONLD.Term, graph: JSONLD.Term?) -> Bool {
        // Well-formed RDF check ([JSON-LD 1.1 API §10](https://www.w3.org/TR/json-ld11-api/#deserialize-json-ld-to-rdf-algorithm)).
        // Drop quads with malformed IRIs (in any slot), invalid
        // language tags, or invalid graph names.
        guard isWellFormed(term: subject),
              isWellFormed(term: predicate),
              isWellFormed(term: object),
              graph.map(isWellFormed(term:)) ?? true
        else {
            drop("an ill-formed term for predicate \(predicate)")
            return false
        }

        let quad = JSONLD.Quad(subject: subject, predicate: predicate, object: object, graph: graph)
        if let graph {
            let key: String
            switch graph {
            case .iri(let iri): key = iri
            case .blankNode(let id): key = id
            case .literal: key = "_:literal-graph"
            }
            dataset.namedGraphs[key, default: []].append(quad)
        } else {
            dataset.defaultGraph.append(quad)
        }
        return true
    }
}
