// Swift compares strings by canonical equivalence: "é" equals "e" followed
// by a combining accent. JSON and RDF compare them by code point, so the two
// are different keys, IRIs and literals.

extension String {
    /// True when both strings hold the same code points.
    func isIdentical(to other: String) -> Bool {
        utf8.elementsEqual(other.utf8)
    }
}

extension Dictionary where Key == String {
    /// The value whose key holds the same code points as `key`.
    func exact(_ key: String) -> Value? {
        guard let index = index(forKey: key), keys[index].isIdentical(to: key) else { return nil }
        return values[index]
    }
}

extension JSONLD.JSON {
    /// As `==`, but compares strings and keys by code point.
    func isIdentical(to other: JSONLD.JSON) -> Bool {
        switch (self, other) {
        case (.string(let a), .string(let b)):
            return a.isIdentical(to: b)
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.isIdentical(to: $1) }
        case (.object(let a), .object(let b)):
            return a.count == b.count && a.allSatisfy { key, value in
                b.exact(key)?.isIdentical(to: value) == true
            }
        default:
            return self == other
        }
    }
}
