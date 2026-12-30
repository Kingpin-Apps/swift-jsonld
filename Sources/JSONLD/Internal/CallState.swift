import Foundation

extension JSONLD {
    /// Bookkeeping shared by every step of one public call.
    ///
    /// The steps of a call run one after another, so the state needs no
    /// lock. Each public entry point creates its own.
    final class CallState: @unchecked Sendable {
        /// Remote contexts this call has fetched.
        var remoteContexts: [URL: RemoteDocument] = [:]
        /// Remote references followed since the outermost context
        /// processing step began.
        private var references = 0
        private var contextDepth = 0

        func enterContext() {
            if contextDepth == 0 { references = 0 }
            contextDepth += 1
        }

        func leaveContext() { contextDepth -= 1 }

        /// Counts one followed reference. False once `limit` is passed.
        func countReference(limit: Int) -> Bool {
            references += 1
            return references <= limit
        }
    }
}

extension JSONLD.Options {
    /// The options for one public call on `documents`: checks their
    /// nesting depth and adds the state of the call. A call made from
    /// inside another one shares its state.
    func starting(with documents: JSONLD.JSON?...) throws(JSONLD.Error) -> Self {
        for document in documents {
            if let document { try checkNestingDepth(document) }
        }
        if let expandContext { try checkNestingDepth(expandContext) }
        guard callState == nil else { return self }
        var options = self
        options.callState = JSONLD.CallState()
        return options
    }

    /// Reports content that the result will not contain: an error in
    /// safe mode, nothing otherwise.
    func dropped(_ what: @autoclosure () -> String, code: String = "dropped content") throws(JSONLD.Error) {
        guard safeMode else { return }
        throw .other(code: code, message: "safe mode: \(what()) would be dropped")
    }

    /// Throws when `input` nests arrays or objects deeper than
    /// ``maxNestingDepth``. Iterative, so the check itself cannot
    /// overflow the stack.
    func checkNestingDepth(_ input: JSONLD.JSON) throws(JSONLD.Error) {
        guard let limit = maxNestingDepth else { return }
        var stack: [(JSONLD.JSON, Int)] = [(input, 1)]
        while let (value, depth) = stack.popLast() {
            switch value {
            case .array(let items):
                guard depth <= limit else { throw .nestingTooDeep(limit) }
                for item in items { stack.append((item, depth + 1)) }
            case .object(let map):
                guard depth <= limit else { throw .nestingTooDeep(limit) }
                for item in map.values { stack.append((item, depth + 1)) }
            default:
                break
            }
        }
    }
}

extension JSONLD.Error {
    static func nestingTooDeep(_ limit: Int) -> Self {
        .other(code: "nesting too deep", message: "input nests arrays or objects deeper than \(limit) levels")
    }
}
