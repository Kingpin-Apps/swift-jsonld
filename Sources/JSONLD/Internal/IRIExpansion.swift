import Foundation

extension JSONLD {
    /// Expand a value into an absolute IRI, blank-node identifier, or
    /// keyword, per [JSON-LD 1.1 API §5.3 "IRI Expansion"](https://www.w3.org/TR/json-ld11-api/#iri-expansion).
    ///
    /// Parameters mirror the spec algorithm:
    /// - `value`: the value to expand (typically a term, compact IRI,
    ///   absolute IRI, blank-node id, or keyword).
    /// - `documentRelative`: resolve relative IRIs against the active
    ///   context's base IRI.
    /// - `vocab`: resolve against the active context's vocabulary
    ///   mapping (i.e. for property positions, not value positions).
    /// - `localContext`/`defined`: passed in when called during context
    ///   processing so we can recursively create term definitions for
    ///   forward-referenced terms. `protectedDefault` and
    ///   `overrideProtected` then apply to those terms too.
    ///
    /// Returns `nil` only when `value` is `nil` or a string that
    /// matches a keyword form but isn't an actual keyword (the spec
    /// requires us to silently drop such strings).
    static func expandIRI(
        value: String?,
        activeContext: inout ActiveContext,
        documentRelative: Bool = false,
        vocab: Bool = false,
        localContext: [String: JSON]? = nil,
        defined: inout [String: Bool],
        protectedDefault: Bool = false,
        overrideProtected: Bool = false,
        options: Options
    ) async throws(JSONLD.Error) -> String? {
        // §5.3 step 1: null → null
        guard let value else { return nil }

        // §5.3 step 2: actual keyword → return as-is
        if Keyword(rawValue: value) != nil {
            return value
        }

        // §5.3 step 3: matches keyword form but isn't a real keyword → drop
        if hasKeywordForm(value) {
            return nil
        }

        // §5.3 step 4: forward-reference — if value is in localContext
        // but its term definition hasn't been *started* yet
        // (defined[value] == nil), recursively create it. We skip the
        // recursion when defined[value] == false (in progress) to
        // avoid cyclic-IRI-mapping errors on self-referential @ids.
        if let localContext, localContext.exact(value) != nil, defined[value] == nil {
            try await createTermDefinition(
                term: value,
                activeContext: &activeContext,
                localContext: localContext,
                defined: &defined,
                protectedDefault: protectedDefault,
                overrideProtected: overrideProtected,
                options: options
            )
        }

        // §5.3 step 5: term defined → use its iri-mapping. A term
        // with `nullMapping = true` (set when @id was explicitly
        // null) takes precedence — return nil so the caller drops it.
        if let termDef = activeContext.termDefinitions.exact(value) {
            if termDef.nullMapping { return nil }
            if let mapping = termDef.iriMapping {
                if Keyword(rawValue: mapping) != nil {
                    return mapping
                }
                if vocab {
                    return mapping
                }
            }
        }

        // §5.3 step 6: compact IRI (`prefix:suffix`)
        if let colonIdx = value.firstIndex(of: ":") {
            let prefix = String(value[..<colonIdx])
            let suffix = String(value[value.index(after: colonIdx)...])

            // Blank node identifier passes through.
            if prefix == "_" { return value }

            // Already an absolute IRI (`scheme://...`) — pass through.
            if suffix.hasPrefix("//") { return value }

            // Forward reference: prefix is in the local context but
            // hasn't been *started* yet (defined[prefix] == nil).
            if let localContext, localContext.exact(prefix) != nil {
                if defined[prefix] == nil {
                    try await createTermDefinition(
                        term: prefix,
                        activeContext: &activeContext,
                        localContext: localContext,
                        defined: &defined,
                        protectedDefault: protectedDefault,
                        overrideProtected: overrideProtected,
                        options: options
                    )
                } else if defined[prefix] == false {
                    // The prefix IS being defined right now — its @id
                    // resolves back to itself via this same term. That
                    // is `cyclic IRI mapping` per §5.2.
                    throw .cyclicIRIMapping(prefix)
                }
            }

            // Compact IRI: prefix is a defined term with prefix flag set.
            if let prefixDef = activeContext.termDefinitions.exact(prefix),
               prefixDef.prefixFlag,
               let prefixIRI = prefixDef.iriMapping
            {
                return prefixIRI + suffix
            }

            // Absolute IRI with a scheme we don't recognize as a prefix.
            if isAbsoluteIRI(value) {
                return value
            }
        }

        // §5.3 step 7: vocab-relative
        if vocab, let vocabMapping = activeContext.vocabularyMapping {
            return vocabMapping + value
        }

        // §5.3 step 8: document-relative
        if documentRelative, let base = activeContext.baseIRIString {
            return resolveAgainstBase(value, base: base)
        }

        // Return as-is — caller is responsible for deciding if this is
        // an error in their context.
        return value
    }

    /// True if `s` looks like an absolute IRI per RFC 3987 — has a
    /// scheme and matches the broad shape. Foundation's URL is too
    /// permissive for our needs, so this is a deliberately strict
    /// check.
    static func isAbsoluteIRI(_ s: String) -> Bool {
        guard let colonIdx = s.firstIndex(of: ":") else { return false }
        let scheme = s[..<colonIdx]
        guard !scheme.isEmpty else { return false }
        guard let first = scheme.first, first.isASCII, first.isLetter else { return false }
        return scheme.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "+" || ch == "-" || ch == ".")
        }
    }

    /// Resolve `ref` against `base` per RFC 3986 §5.2 and §5.3.
    ///
    /// Both are handled as text, never as `URL`, because an IRI keeps the
    /// characters it was written with: `URL` percent-encodes spaces and
    /// non-ASCII letters, which would make different identifiers equal.
    ///
    /// Dot segments that `base` carries are kept when `ref` supplies no
    /// path of its own, as the W3C IRI-resolution tests expect.
    static func resolveAgainstBase(_ ref: String, base: String) -> String {
        // An absolute IRI passes through unchanged, dot segments included
        // (e.g. `http://a/bb/ccc/./d;p?q` stored as `@base`).
        if isAbsoluteIRI(ref) { return ref }

        let b = IRIParts(base), r = IRIParts(ref, isReference: true)
        var out = b.scheme.map { $0 + ":" } ?? ""
        if let authority = r.authority {
            out += "//" + authority + removeDotSegments(r.path)
        } else {
            if let authority = b.authority { out += "//" + authority }
            if r.path.isEmpty {
                out += b.path
                if r.query == nil, let query = b.query { out += "?" + query }
            } else if r.path.unicodeScalars.first == "/" {
                out += removeDotSegments(r.path)
            } else if b.authority != nil, b.path.isEmpty {
                out += removeDotSegments("/" + r.path)
            } else {
                // Replace the last segment of the base path.
                let scalars = b.path.unicodeScalars
                let directory = scalars.lastIndex(of: "/").map { String(scalars[...$0]) } ?? ""
                out += removeDotSegments(directory + r.path)
            }
        }
        if let query = r.query { out += "?" + query }
        if let fragment = r.fragment { out += "#" + fragment }
        return out
    }

    /// The five components of an IRI (RFC 3986 appendix B), split on
    /// scalars so that a combining mark cannot hide a delimiter.
    private struct IRIParts {
        var scheme: String?
        var authority: String?
        var path: String
        var query: String?
        var fragment: String?

        /// With `isReference`, text before a colon is part of the path.
        init(_ iri: String, isReference: Bool = false) {
            var rest = Substring(iri).unicodeScalars
            if let hash = rest.firstIndex(of: "#") {
                fragment = String(rest[rest.index(after: hash)...])
                rest = rest[..<hash]
            }
            if let mark = rest.firstIndex(of: "?") {
                query = String(rest[rest.index(after: mark)...])
                rest = rest[..<mark]
            }
            if !isReference, let colon = rest.firstIndex(of: ":") {
                scheme = String(rest[..<colon])
                rest = rest[rest.index(after: colon)...]
            }
            if rest.starts(with: "//".unicodeScalars) {
                rest = rest.dropFirst(2)
                let end = rest.firstIndex(of: "/") ?? rest.endIndex
                authority = String(rest[..<end])
                rest = rest[end...]
            }
            path = String(rest)
        }
    }

    /// Compute the relative form of `iri` against `base` — the inverse
    /// of `resolveAgainstBase`. Ported from jsonld.js `url.removeBase`.
    static func removeBase(iri: String, base: URL) -> String {
        let baseStr = base.absoluteString
        guard let baseSchemeEnd = baseStr.range(of: "://") else { return iri }
        let baseAfterScheme = baseStr[baseSchemeEnd.upperBound...]
        // Authority = up to next `/`
        let baseAuthEnd = baseAfterScheme.firstIndex(of: "/") ?? baseAfterScheme.endIndex
        let baseRoot = String(baseStr[..<baseSchemeEnd.upperBound]) + baseAfterScheme[..<baseAuthEnd]

        guard iri.hasPrefix(baseRoot) else { return iri }

        let basePathRaw: String = {
            if baseAuthEnd != baseAfterScheme.endIndex {
                return String(baseAfterScheme[baseAuthEnd...])
            }
            return ""
        }()
        // Strip query/fragment from base path before normalization.
        let basePath: String = {
            var s = basePathRaw
            if let qIdx = s.firstIndex(of: "?") { s = String(s[..<qIdx]) }
            if let hIdx = s.firstIndex(of: "#") { s = String(s[..<hIdx]) }
            return s
        }()

        let rel = String(iri.dropFirst(baseRoot.count))
        // Split out query/fragment from rel.
        var relPath = rel
        var relQuery = ""
        var relFrag = ""
        if let hIdx = relPath.firstIndex(of: "#") {
            relFrag = String(relPath[hIdx...])
            relPath = String(relPath[..<hIdx])
        }
        if let qIdx = relPath.firstIndex(of: "?") {
            relQuery = String(relPath[qIdx...])
            relPath = String(relPath[..<qIdx])
        }
        let normBasePath = removeDotSegments(basePath)
        let normRelPath = removeDotSegments(relPath)

        var baseSegments = normBasePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var iriSegments = normRelPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)

        let last = (relFrag.isEmpty && relQuery.isEmpty) ? 1 : 0
        while !baseSegments.isEmpty, iriSegments.count > last {
            if baseSegments[0] != iriSegments[0] { break }
            baseSegments.removeFirst()
            iriSegments.removeFirst()
        }

        var rval = ""
        if !baseSegments.isEmpty {
            baseSegments.removeLast()
            for _ in baseSegments { rval += "../" }
        }
        rval += iriSegments.joined(separator: "/")
        rval += relQuery
        rval += relFrag
        if rval.isEmpty { rval = "./" }
        // Disambiguate keyword-look-alike + compact-IRI-look-alike
        // relative IRIs by prefixing `./` (RFC 3986 §4.2 + JSON-LD
        // §4.1.4 close: t0111). Only when the result has no leading
        // path component that already disambiguates it.
        if rval.first == "@" {
            rval = "./" + rval
        } else if let colonIdx = rval.firstIndex(of: ":"),
                  !rval[..<colonIdx].contains("/"),
                  !rval.hasPrefix("./"), !rval.hasPrefix("../")
        {
            rval = "./" + rval
        }
        return rval
    }

    /// RFC 3986 §5.2.4 `remove_dot_segments` algorithm. Takes time
    /// proportional to the length of `path`.
    static func removeDotSegments(_ path: String) -> String {
        let input = Array(path.unicodeScalars)
        var output: [Unicode.Scalar] = []
        output.reserveCapacity(input.count)
        var position = 0

        func rest(is text: String) -> Bool {
            input[position...].elementsEqual(text.unicodeScalars)
        }
        func rest(startsWith text: String) -> Bool {
            input[position...].starts(with: text.unicodeScalars)
        }
        func removeLastSegment() {
            while let last = output.popLast(), last != "/" {}
        }

        while position < input.count {
            if rest(startsWith: "../") {
                position += 3
            } else if rest(startsWith: "./") || rest(startsWith: "/./") {
                position += 2 // "/./" keeps its last "/"
            } else if rest(is: "/.") {
                output.append("/")
                break
            } else if rest(startsWith: "/../") {
                position += 3 // keep the last "/"
                removeLastSegment()
            } else if rest(is: "/..") {
                removeLastSegment()
                output.append("/")
                break
            } else if rest(is: ".") || rest(is: "..") {
                break
            } else {
                // Move the first segment to the output.
                repeat {
                    output.append(input[position])
                    position += 1
                } while position < input.count && input[position] != "/"
            }
        }
        var text = String.UnicodeScalarView()
        text.append(contentsOf: output)
        return String(text)
    }
}
