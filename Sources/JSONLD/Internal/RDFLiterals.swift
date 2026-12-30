import Foundation

/// Internal helpers shared between `ToRDF` and `FromRDF` for the lexical
/// forms of RDF literals — XSD canonical numbers and JSON-canonicalized
/// `rdf:JSON` values.

/// Lexical-form well-formedness checks for RDF terms.
///
/// JSON-LD's [Deserialize JSON-LD to RDF Algorithm §10](https://www.w3.org/TR/json-ld11-api/#deserialize-json-ld-to-rdf-algorithm)
/// requires the processor to drop quads whose IRIs would not survive
/// N-Quads serialization and quads with non-BCP-47 language tags. The
/// checks are intentionally lenient — only "definitely bad" inputs are
/// rejected; ambiguous edge cases pass through.
enum RDFTerm {
    /// True when `s` is a plausible IRI: no whitespace, no control
    /// characters, no characters reserved by the N-Triples / N-Quads
    /// grammar (`<`, `>`, `"`, `{`, `}`, `|`, `\\`, `^`, backtick),
    /// and an `irelative-part` must look absolute (start with a
    /// scheme).
    static func isWellFormedIRI(_ s: String) -> Bool {
        if s.isEmpty { return false }
        var hashCount = 0
        for scalar in s.unicodeScalars {
            if scalar.value < 0x20 { return false }
            switch scalar {
            case " ", "\"", "<", ">", "{", "}", "|", "\\", "^", "`":
                return false
            case "#":
                hashCount += 1
                // RFC 3986: at most one `#` (the fragment delimiter).
                if hashCount > 1 { return false }
            default:
                break
            }
        }
        // Must contain a scheme separator (`:`) before any path char.
        // RFC 3986 allows only ASCII in a scheme.
        let scalars = s.unicodeScalars
        guard let colon = scalars.firstIndex(of: ":"),
              let first = scalars.first, isASCIILetter(first)
        else { return false }
        return scalars[..<colon].allSatisfy {
            isASCIILetter($0) || isASCIIDigit($0) || $0 == "+" || $0 == "-" || $0 == "."
        }
    }

    /// True for a `@type` value that the context left relative, such as
    /// `Other`. Keyword-like values are errors rather than relative IRIs.
    static func isRelativeType(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("@") && !s.unicodeScalars.contains(":")
    }

    private static func isASCIILetter(_ c: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(c) || ("A"..."Z").contains(c)
    }

    private static func isASCIIDigit(_ c: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(c)
    }

    /// True when `tag` is a syntactically valid BCP 47 language tag.
    ///
    /// Recognizes the common shape `primary-subtag (-subtag)*` where
    /// `primary-subtag` is 1–8 letters and each subsequent subtag is
    /// 1–8 alphanumerics. Doesn't enforce IANA registry.
    static func isWellFormedLanguageTag(_ tag: String) -> Bool {
        let parts = tag.unicodeScalars.split(separator: "-", omittingEmptySubsequences: false)
        return parts.enumerated().allSatisfy { index, part in
            (1...8).contains(part.count) && part.allSatisfy {
                isASCIILetter($0) || (index > 0 && isASCIIDigit($0))
            }
        }
    }
}

enum XSDNumber {
    /// XSD canonical integer for a whole-number double below 10^21.
    /// Values beyond Int64 are printed digit by digit rather than
    /// converted, so the conversion cannot trap.
    static func integerLexical(_ d: Double) -> String {
        if let i = Int64(exactly: d) { return String(i) }
        return String(format: "%.0f", d)
    }

    /// XSD canonical double — [XSD §3.2.5 lexical mapping](https://www.w3.org/TR/xmlschema11-2/#double).
    ///
    /// The lexical form is `m E n` where `m` is a decimal in the range
    /// `[1, 10)` (or `0`), with at least one digit after the `.`, and
    /// `n` is an integer exponent with no `+` prefix.
    /// Examples: `1.0E21`, `5.3E0`, `9.9E0`, `1.2345E2`.
    static func canonicalDouble(_ d: Double) -> String {
        if d == 0 { return "0.0E0" }
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d > 0 ? "INF" : "-INF" }

        // Sixteen significant digits, as jsonld.js prints them. Dividing
        // by a power of ten instead would add rounding errors.
        let text = String(format: "%.15e", d)
        guard let e = text.firstIndex(of: "e"), let exponent = Int(text[text.index(after: e)...]) else { return text }
        var mantissa = text[..<e]
        while mantissa.hasSuffix("0") { mantissa.removeLast() }
        if mantissa.hasSuffix(".") { mantissa += "0" }
        return "\(mantissa)E\(exponent)"
    }
}

/// JSON Canonicalization Scheme — [RFC 8785](https://www.rfc-editor.org/rfc/rfc8785).
///
/// Used for `@type: @json` value-object emission to N-Quads: the lexical
/// form of an `rdf:JSON` literal is the JCS-canonical serialization of
/// the underlying JSON value.
enum JCS {
    /// False when `value` holds a number that ``canonicalize(_:)`` cannot
    /// write as it is: an infinity, a NaN or a negative zero.
    static func isExact(_ value: JSONLD.JSON) -> Bool {
        switch value {
        case .double(let d): return d.isFinite && !(d == 0 && d.sign == .minus)
        case .array(let items): return items.allSatisfy(isExact)
        case .object(let map): return map.values.allSatisfy(isExact)
        default: return true
        }
    }

    static func canonicalize(_ value: JSONLD.JSON) -> String {
        switch value {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d): return canonicalNumber(d)
        case .string(let s): return encodeString(s)
        case .array(let arr):
            let parts = arr.map { canonicalize($0) }
            return "[\(parts.joined(separator: ","))]"
        case .object(let map):
            let keys = map.keys.sorted { lhs, rhs in
                // RFC 8785 §3.2.3 — sort by UTF-16 code units.
                let l = Array(lhs.utf16)
                let r = Array(rhs.utf16)
                for i in 0..<min(l.count, r.count) {
                    if l[i] != r[i] { return l[i] < r[i] }
                }
                return l.count < r.count
            }
            let parts = keys.map { k -> String in
                "\(encodeString(k)):\(canonicalize(map[k]!))"
            }
            return "{\(parts.joined(separator: ","))}"
        }
    }

    /// RFC 8785 §3.2.2.3 — ECMA-262 §7.1.12.1 ToString for numbers.
    static func canonicalNumber(_ d: Double) -> String {
        if d.isNaN || d.isInfinite { return "null" } // JSON has no NaN/Inf
        // Delegate to the ECMA-262 §7.1.12.1 implementation.
        return ECMADouble.toString(d)
    }

    /// RFC 8785 §3.2.2.2 — JSON string serialization with minimal escapes.
    static func encodeString(_ s: String) -> String {
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\u{0A}": out += "\\n"
            case "\u{0D}": out += "\\r"
            case "\u{09}": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.append(Character(scalar))
                }
            }
        }
        out += "\""
        return out
    }
}
