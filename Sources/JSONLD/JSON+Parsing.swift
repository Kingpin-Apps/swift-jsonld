import Foundation

extension JSONLD.JSON {
    /// Parses a JSON text ([RFC 8259](https://www.rfc-editor.org/rfc/rfc8259))
    /// without losing any of it.
    ///
    /// General-purpose parsers keep one of two equal keys and round large
    /// integers. Both would let two different texts give the same value,
    /// so this one throws instead:
    ///
    /// - an object with two equal keys, or with two keys that Unicode treats
    ///   as equivalent, such as a precomposed and a decomposed "é";
    /// - an integer that neither `Int64` nor `Double` holds exactly;
    /// - a number too large for `Double`.
    ///
    /// Whole numbers written without a fraction or exponent become
    /// ``int(_:)`` when `Int64` holds them. All other numbers become
    /// ``double(_:)``.
    ///
    /// - Parameters:
    ///   - data: UTF-8 text. A leading byte order mark is ignored.
    ///   - maxNestingDepth: The deepest nesting of arrays and objects to accept.
    /// - Throws: ``JSONLD/Error/loadingDocumentFailed(_:)`` when the text is
    ///   not valid JSON or cannot be held exactly.
    public init(parsing data: Data, maxNestingDepth: Int = 64) throws(JSONLD.Error) {
        var parser = StrictJSONParser(bytes: Array(data), maxNestingDepth: maxNestingDepth)
        self = try parser.parseDocument()
    }
}

private struct StrictJSONParser {
    let bytes: [UInt8]
    let maxNestingDepth: Int
    var position = 0

    init(bytes: [UInt8], maxNestingDepth: Int) {
        self.bytes = bytes
        self.maxNestingDepth = maxNestingDepth
    }

    func failure(_ reason: String) -> JSONLD.Error {
        .loadingDocumentFailed("invalid JSON at byte \(position): \(reason)")
    }

    var next: UInt8? { position < bytes.count ? bytes[position] : nil }

    mutating func skipWhitespace() {
        while let byte = next, byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 { position += 1 }
    }

    /// Consumes `character` if it comes next.
    mutating func take(_ character: Unicode.Scalar) -> Bool {
        guard next == UInt8(ascii: character) else { return false }
        position += 1
        return true
    }

    mutating func parseDocument() throws(JSONLD.Error) -> JSONLD.JSON {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }
        let value = try parseValue(depth: 1)
        skipWhitespace()
        guard position == bytes.count else { throw failure("text after the value") }
        return value
    }

    mutating func parseValue(depth: Int) throws(JSONLD.Error) -> JSONLD.JSON {
        skipWhitespace()
        guard let byte = next else { throw failure("unexpected end") }
        switch byte {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): return try parseWord("true", as: .bool(true))
        case UInt8(ascii: "f"): return try parseWord("false", as: .bool(false))
        case UInt8(ascii: "n"): return try parseWord("null", as: .null)
        default: return try parseNumber()
        }
    }

    mutating func parseWord(_ word: String, as value: JSONLD.JSON) throws(JSONLD.Error) -> JSONLD.JSON {
        guard bytes[position...].starts(with: word.utf8) else { throw failure("unexpected character") }
        position += word.utf8.count
        return value
    }

    mutating func parseObject(depth: Int) throws(JSONLD.Error) -> JSONLD.JSON {
        guard depth <= maxNestingDepth else { throw .nestingTooDeep(maxNestingDepth) }
        position += 1
        var object: [String: JSONLD.JSON] = [:]
        skipWhitespace()
        if take("}") { return .object(object) }
        repeat {
            skipWhitespace()
            guard next == UInt8(ascii: "\"") else { throw failure("expected a key") }
            let key = try parseString()
            guard object[key] == nil else { throw failure("duplicate key '\(key.prefix(80))'") }
            skipWhitespace()
            guard take(":") else { throw failure("expected ':'") }
            object[key] = try parseValue(depth: depth + 1)
            skipWhitespace()
        } while take(",")
        guard take("}") else { throw failure("expected ',' or '}'") }
        return .object(object)
    }

    mutating func parseArray(depth: Int) throws(JSONLD.Error) -> JSONLD.JSON {
        guard depth <= maxNestingDepth else { throw .nestingTooDeep(maxNestingDepth) }
        position += 1
        var array: [JSONLD.JSON] = []
        skipWhitespace()
        if take("]") { return .array(array) }
        repeat {
            array.append(try parseValue(depth: depth + 1))
            skipWhitespace()
        } while take(",")
        guard take("]") else { throw failure("expected ',' or ']'") }
        return .array(array)
    }

    mutating func parseString() throws(JSONLD.Error) -> String {
        position += 1
        var text: [UInt8] = []
        while let byte = next {
            position += 1
            switch byte {
            case UInt8(ascii: "\""):
                // Decoding replaces invalid UTF-8 instead of failing.
                let string = String(decoding: text, as: UTF8.self)
                guard string.utf8.elementsEqual(text) else { throw failure("invalid UTF-8") }
                return string
            case UInt8(ascii: "\\"):
                text.append(contentsOf: String(try parseEscape()).utf8)
            case 0..<0x20:
                throw failure("control character in a string")
            default:
                text.append(byte)
            }
        }
        throw failure("unterminated string")
    }

    mutating func parseEscape() throws(JSONLD.Error) -> Character {
        guard let byte = next else { throw failure("unterminated string") }
        position += 1
        switch byte {
        case UInt8(ascii: "\""): return "\""
        case UInt8(ascii: "\\"): return "\\"
        case UInt8(ascii: "/"): return "/"
        case UInt8(ascii: "b"): return "\u{08}"
        case UInt8(ascii: "f"): return "\u{0C}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"):
            var code = try parseHex4()
            if (0xD800..<0xDC00).contains(code) {
                guard take("\\"), take("u") else { throw failure("unpaired surrogate") }
                let low = try parseHex4()
                guard (0xDC00..<0xE000).contains(low) else { throw failure("unpaired surrogate") }
                code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
            }
            guard let scalar = Unicode.Scalar(code) else { throw failure("unpaired surrogate") }
            return Character(scalar)
        default:
            throw failure("invalid escape")
        }
    }

    mutating func parseHex4() throws(JSONLD.Error) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = next, let digit = Character(Unicode.Scalar(byte)).hexDigitValue else {
                throw failure("invalid \\u escape")
            }
            value = value << 4 | UInt32(digit)
            position += 1
        }
        return value
    }

    mutating func skipDigits() throws(JSONLD.Error) {
        let start = position
        while let byte = next, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) { position += 1 }
        guard position > start else { throw failure("expected a digit") }
    }

    mutating func parseNumber() throws(JSONLD.Error) -> JSONLD.JSON {
        let start = position
        _ = take("-")
        if !take("0") { try skipDigits() }
        var isInteger = true
        if take(".") {
            isInteger = false
            try skipDigits()
        }
        if take("e") || take("E") {
            isInteger = false
            if !take("+") { _ = take("-") }
            try skipDigits()
        }
        let text = String(decoding: bytes[start..<position], as: UTF8.self)
        if isInteger, let integer = Int64(text) { return .int(integer) }
        guard let double = Double(text), double.isFinite else { throw failure("number out of range") }
        if isInteger, String(format: "%.0f", double) != text { throw failure("integer cannot be held exactly") }
        return .double(double)
    }
}
