import Foundation
@testable import JSONLD

/// Read + decode a `.jsonld` fixture file into a `JSONLD.JSON` value.
///
/// Uses the package's own parser: `JSONSerialization` reads some numbers,
/// such as `0.000000000000000000000000001`, as a neighbouring `Double`.
enum JSONFixture {
    static func load(_ url: URL) throws -> JSONLD.JSON {
        try JSONLD.JSON(parsing: Data(contentsOf: url))
    }
}

extension TestEntry {
    /// Resolve a fixture path (relative to the manifest's directory)
    /// to an absolute URL on disk.
    ///
    /// Defaults to the JSON-LD API submodule; pass `base: .frame` for
    /// fixtures that live in the JSON-LD Framing submodule.
    func fixtureURL(_ relativePath: String, base: SuiteLocator.SuiteBase = .api) -> URL {
        switch base {
        case .api:
            return SuiteLocator.testsDirectory.appendingPathComponent(relativePath)
        case .frame:
            return SuiteLocator.framingTestsDirectory.appendingPathComponent(relativePath)
        }
    }
}
