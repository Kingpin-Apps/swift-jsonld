import Foundation

extension JSONLD {
    /// Expansion Algorithm — [JSON-LD 1.1 API §7.1](https://www.w3.org/TR/json-ld11-api/#expansion-algorithm).
    ///
    /// With `options.safeMode`, every place that leaves a piece of the
    /// input out of the result throws instead of dropping it.
    static func expand(
        activeContext: ActiveContext,
        activeProperty: String?,
        element: JSON,
        baseURL: URL?,
        frameExpansion: Bool = false,
        ordered: Bool = false,
        fromMap: Bool = false,
        options: Options
    ) async throws(JSONLD.Error) -> JSON {
        var ctx = activeContext

        // Step 1: null → null
        if case .null = element {
            try options.dropped("a null value for \(activeProperty ?? "the document")")
            return .null
        }

        let isFreeFloating = activeProperty == nil || activeProperty == "@graph"

        // Step 2: scalar → value expansion if active property is set.
        // A scalar with no property (top level or `@graph`) is dropped.
        switch element {
        case .bool, .int, .double, .string:
            if isFreeFloating {
                try options.dropped("a value that belongs to no property")
                return .null
            }
        default: break
        }
        if case .bool = element { return try await expandValue(element, activeProperty: activeProperty, activeContext: ctx, options: options) }
        if case .int = element { return try await expandValue(element, activeProperty: activeProperty, activeContext: ctx, options: options) }
        if case .double = element { return try await expandValue(element, activeProperty: activeProperty, activeContext: ctx, options: options) }
        if case .string = element { return try await expandValue(element, activeProperty: activeProperty, activeContext: ctx, options: options) }

        // Step 3: arrays
        if case .array(let items) = element {
            // §7.1 step 5.2.2: inside a `@container: @list` term, a nested
            // array is a nested list.
            let nestsLists = activeProperty
                .flatMap { ctx.termDefinitions.exact($0) }?.containerMapping.contains(.list) == true
            var out: [JSON] = []
            for item in items {
                // A null among the values of a property says nothing. In a
                // list it does, because it has a position.
                if case .null = item, !isFreeFloating, !nestsLists { continue }
                let expanded = try await expand(
                    activeContext: ctx,
                    activeProperty: activeProperty,
                    element: item,
                    baseURL: baseURL,
                    frameExpansion: frameExpansion,
                    ordered: ordered,
                    fromMap: false,
                    options: options
                )
                switch expanded {
                case .null:
                    continue
                case .array(let inner) where nestsLists:
                    out.append(.object(["@list": .array(inner)]))
                case .array(let inner):
                    if inner.isEmpty {
                        try options.dropped("an empty array inside the values of \(activeProperty ?? "the document")")
                    }
                    out.append(contentsOf: inner)
                default:
                    out.append(expanded)
                }
            }
            return .array(out)
        }

        // Step 4: object
        guard case .object(var map) = element else {
            return .null
        }

        // Step 4.0: Type-scoped revert. If the incoming ctx carries a
        // `previousContext` from a parent's type-scoped activation,
        // capture the property-scoped @context for `activeProperty`
        // FIRST (using the pre-revert ctx so type-scoped defs are
        // visible), then revert, then layer property-scoped on top
        // of the reverted ctx. Skip the revert for:
        //  - value-objects (any key expanding to @value via the
        //    type-scoped ctx — jsonld.js's "mustRevert" carve-out)
        //  - bare @id references
        //  - fromMap (index/id/language/etc. container expansions
        //    that pre-pull a key into the ctx)
        if let prev = ctx.previousContext, !fromMap {
            // §7.1 "expansion algorithm" mustRevert check (jsonld.js
            // lines 169-194): if the element has ≤2 keys, none being
            // @context, and any key expands to @value via the
            // type-scoped (current) context, do not revert. If the
            // single key expands to @id, also do not revert.
            var skipRevert = false
            let sortedKeys = map.keys.sorted()
            if sortedKeys.count <= 2, !sortedKeys.contains("@context") {
                var typeCtxCopy = ctx
                for k in sortedKeys {
                    var defs: [String: Bool] = [:]
                    let expanded = try await expandIRI(
                        value: k, activeContext: &typeCtxCopy,
                        vocab: true, defined: &defs, options: options
                    )
                    if expanded == "@value" { skipRevert = true; break }
                    if expanded == "@id", sortedKeys.count == 1 {
                        skipRevert = true; break
                    }
                }
            }
            if !skipRevert {
                let propertyScopedCtx: JSON? = activeProperty
                    .flatMap { ctx.termDefinitions.exact($0)?.localContext }
                ctx = prev.context
                if let scoped = propertyScopedCtx {
                    ctx = try await processContext(
                        activeContext: ctx,
                        localContext: scoped,
                        baseURL: baseURL,
                        overrideProtected: true,
                        options: options
                    )
                }
            }
        }

        // Step 4.1: process @context if present
        if let local = map["@context"] {
            ctx = try await processContext(
                activeContext: ctx,
                localContext: local,
                baseURL: baseURL,
                options: options
            )
            map.removeValue(forKey: "@context")
        }


        // Type-scoped contexts: §7.1 step 11–12.
        // Snapshot the context AFTER inline @context but BEFORE any
        // type-scoped activations — `@type` value IRI expansion must
        // use this snapshot (jsonld.js calls it `typeScopedContext`)
        // so type names resolve against the @vocab / term definitions
        // that were in effect at the START of this object's
        // processing, not whatever the type-scoped contexts redefine.
        let typeScopedContext = ctx
        // Scan the object for keys that expand to @type. For each
        // @type value whose term has a localContext, activate that
        // context with `propagate: false` so that — unless the local
        // context explicitly sets `@propagate: true` — the
        // pre-activation context is restored on nested object descent.
        // `processContext` writes `previousContext` itself based on
        // the effective propagate flag, so we don't need to set it
        // here.
        for key in map.keys.sorted() {
            var defs: [String: Bool] = [:]
            let expanded = try await expandIRI(
                value: key, activeContext: &ctx, vocab: true,
                defined: &defs, options: options
            )
            guard expanded == "@type" else { continue }
            let typeValue = map[key]!
            var types: [String] = []
            if case .string(let s) = typeValue { types = [s] }
            if case .array(let arr) = typeValue {
                types = arr.compactMap {
                    if case .string(let s) = $0 { return s } else { return nil }
                }
            }
            for typeName in types.sorted() {
                // Look up the type's term def in the typeScopedContext
                // snapshot — a previous type-scoped activation's
                // `[null]` reset would have wiped the def from the
                // current `ctx` if we looked there.
                if let typeDef = typeScopedContext.termDefinitions.exact(typeName),
                   let typeCtx = typeDef.localContext
                {
                    ctx = try await processContext(
                        activeContext: ctx,
                        localContext: typeCtx,
                        baseURL: baseURL,
                        propagate: false,
                        options: options
                    )
                }
            }
        }

        var result: [String: JSON] = [:]
        try await expandEntries(
            of: map,
            into: &result,
            activeContext: ctx,
            typeScopedContext: typeScopedContext,
            activeProperty: activeProperty,
            baseURL: baseURL,
            frameExpansion: frameExpansion,
            ordered: ordered,
            options: options
        )

        // Free-floating empty result (top-level or under @graph) drops.
        if result.isEmpty, isFreeFloating {
            try options.dropped("an empty object")
            return .null
        }

        // §7.1 step 20: a map that holds only @language says nothing.
        if result.count == 1, result["@language"] != nil {
            try options.dropped("an object with only @language")
            return .null
        }

        // §7.1 step 15.4: a value-object with @value: null is dropped.
        // Exception: @type: @json allows null as a JSON literal.
        if case .null = result["@value"] ?? .object([:]) {
            if result["@value"] != nil {
                var isJSON = false
                if case .string("@json") = result["@type"] ?? .null { isJSON = true }
                if case .array(let arr) = result["@type"] ?? .null,
                   arr.contains(.string("@json"))
                { isJSON = true }
                if !isJSON {
                    try options.dropped("a null @value for \(activeProperty ?? "the document")")
                    return .null
                }
            }
        }

        // §7.1 step 18.4: if result contains @set, the value of @set
        // takes over (and @index, if also present, comes along).
        if let setValue = result["@set"] {
            let allowed: Set<String> = ["@set", "@index"]
            if result.keys.allSatisfy({ allowed.contains($0) }) {
                if result["@index"] != nil { try options.dropped("@index next to @set") }
                return setValue
            }
            // @set with disallowed siblings (e.g. `@set` + `@id`) →
            // `invalid set or list object` per §4.3.
            throw .other(code: "invalid set or list object",
                         message: "@set object has disallowed sibling key")
        }
        // §4.3: a `@list` object may only carry `@list` + `@index`.
        if result["@list"] != nil {
            let allowed: Set<String> = ["@list", "@index"]
            if !result.keys.allSatisfy({ allowed.contains($0) }) {
                throw .other(code: "invalid set or list object",
                             message: "@list object has disallowed sibling key")
            }
        }

        // §7.1 step 18: free-floating value / node-with-only-@id drop.
        // The top-level guard preserves node references like
        // `{"prop": {"@id": "…"}}`. The `@id: null` carve-out fires
        // only at the top level (or under `@graph`) — at non-top-level
        // depths the spec keeps `{@id: null}` so the property slot
        // survives (t0122: `vocab/ignoreme: [{@id: null}]`).
        if isFreeFloating {
            if result.keys.count == 1 && result["@id"] != nil {
                try options.dropped("an object with only @id")
                return .null
            }
            // Value-object that's free-floating → dropped.
            if result["@value"] != nil, result.count == 1 {
                try options.dropped("a value that belongs to no property")
                return .null
            }
        }

        // Post-process: value-object normalization + strict validation
        // per [§4.6.6 Value Objects](https://www.w3.org/TR/json-ld11/#value-objects).
        //
        // If the result has @value, it's a value object. The spec
        // restricts what keys may appear alongside @value, and the
        // types of the values themselves.
        if result["@value"] != nil {
            // Disallowed siblings: only @type / @language / @direction
            // / @index / @value may appear together. @id, @set, @list,
            // @graph etc. alongside @value → `invalid value object`.
            let allowedKeys: Set<String> = ["@value", "@type", "@language", "@direction", "@index"]
            if !result.keys.allSatisfy({ allowedKeys.contains($0) }) {
                throw .other(code: "invalid value object",
                             message: "value object has disallowed sibling key")
            }
            // @type and @language are mutually exclusive on a value
            // object.
            if result["@type"] != nil, result["@language"] != nil {
                throw .other(code: "invalid value object",
                             message: "value object cannot have both @type and @language")
            }
            // @type and @direction are mutually exclusive on a value
            // object — @direction is a language-tagged-string concept.
            if result["@type"] != nil, result["@direction"] != nil {
                throw .other(code: "invalid value object",
                             message: "value object cannot have both @type and @direction")
            }
            // @value must be scalar (string / number / bool / null).
            // Arrays and objects are rejected EXCEPT when @type: @json,
            // which allows any JSON.
            let isJSON: Bool = {
                if case .string("@json") = result["@type"] ?? .null { return true }
                if case .array(let arr) = result["@type"] ?? .null,
                   arr.contains(.string("@json")) { return true }
                return false
            }()
            if !isJSON {
                switch result["@value"]! {
                case .object, .array:
                    throw .other(code: "invalid value object value",
                                 message: "@value must be a scalar")
                default: break
                }
            }
            // @type on a value object must be a string (or array of
            // strings) and each entry must resolve to a keyword or be
            // shaped like an absolute IRI — blank-node identifiers and
            // strings containing whitespace are rejected.
            if let typeVal = result["@type"] {
                let typeItems: [JSON]
                if case .array(let arr) = typeVal { typeItems = arr }
                else { typeItems = [typeVal] }
                // §4.6.6: a value object's @type accepts at most one
                // value — multi-element arrays throw `invalid typed
                // value` (er54).
                if typeItems.count > 1 {
                    throw .other(code: "invalid typed value",
                                 message: "value object @type cannot have multiple values")
                }
                let allowedTypeKeywords: Set<String> = ["@id", "@vocab", "@json", "@none"]
                for t in typeItems {
                    guard case .string(let s) = t else {
                        throw .other(code: "invalid typed value",
                                     message: "@type on value object must be a string")
                    }
                    if allowedTypeKeywords.contains(s) { continue }
                    if s.hasPrefix("_:") {
                        throw .other(code: "invalid typed value",
                                     message: "@type on value object must not be a blank-node identifier")
                    }
                    if s.contains(" ") || !s.contains(":") {
                        throw .other(code: "invalid typed value",
                                     message: "@type on value object must be an absolute IRI: \(s)")
                    }
                }
            }
            // @language value must be a string. The @value must also
            // be a string when @language is present.
            if let langVal = result["@language"] {
                if case .string = langVal {} else {
                    throw .other(code: "invalid language-tagged string",
                                 message: "@language on value object must be a string")
                }
                switch result["@value"]! {
                case .string, .null: break
                default:
                    throw .other(code: "invalid language-tagged value",
                                 message: "@value must be a string when @language is present")
                }
            }
            // Existing collapse: single-element @type / @language
            // arrays become scalars for downstream compaction.
            if case .array(let arr) = result["@type"] ?? .null {
                if arr.count == 1 { result["@type"] = arr[0] }
            }
            if case .array(let arr) = result["@language"] ?? .null {
                if arr.count == 1 { result["@language"] = arr[0] }
            }
        }

        // Free-floating values and lists belong to no node.
        if isFreeFloating, result["@value"] != nil || result["@list"] != nil {
            try options.dropped("a value or list that belongs to no property")
            return .null
        }

        return .object(result)
    }
    /// §7.1 steps 13 and 14: expand every entry of `map` into `result`.
    ///
    /// `@nest` calls this again with the same `result`, so nested entries
    /// follow the same rules as the entries around them.
    private static func expandEntries(
        of map: [String: JSON],
        into result: inout [String: JSON],
        activeContext: ActiveContext,
        typeScopedContext: ActiveContext,
        activeProperty: String?,
        baseURL: URL?,
        frameExpansion: Bool,
        ordered: Bool,
        options: Options
    ) async throws(JSONLD.Error) {
        var ctx = activeContext
        var defined: [String: Bool] = [:]

        // Iteration order: process @nest LAST so its inner properties
        // accumulate after the outer node's own properties. Source
        // order would be the strict-spec answer but Swift's
        // `[String: JSON]` doesn't preserve it.
        let sortedKeys = map.keys.sorted { a, b in
            let aNest = a == "@nest" || (ctx.termDefinitions.exact(a)?.iriMapping == "@nest")
            let bNest = b == "@nest" || (ctx.termDefinitions.exact(b)?.iriMapping == "@nest")
            if aNest != bNest { return !aNest }
            return a < b
        }
        for key in sortedKeys {
            let rawValue = map[key]!

            let expandedKey = try await expandIRI(
                value: key,
                activeContext: &ctx,
                vocab: true,
                localContext: nil,
                defined: &defined,
                options: options
            )

            guard let expandedKey, expandedKey.contains(":") || Keyword(rawValue: expandedKey) != nil else {
                // Drop terms that don't resolve to a keyword or
                // absolute IRI — or, in safe mode, refuse to, so the
                // caller never hashes a document with uncovered keys.
                try options.dropped("key '\(key)', which does not expand to a keyword or absolute IRI,", code: "invalid property")
                continue
            }

            // §7.1 step 13.4.2: two entries that expand to the same
            // keyword collide. `@type`, `@included` and `@reverse`
            // accumulate instead.
            if Keyword(rawValue: expandedKey) != nil, result[expandedKey] != nil,
               !["@type", "@included", "@reverse"].contains(expandedKey)
            {
                throw .other(code: "colliding keywords",
                             message: "more than one entry expands to \(expandedKey)")
            }

            // Handle @id, @type, @value as special positions; otherwise
            // recurse on the value with the term's active property.
            if expandedKey == "@id" {
                // §7.1 step 13.4.3: @id value must be a string. Non-
                // strings are `invalid @id value`. A null has no effect.
                switch rawValue {
                case .null:
                    try options.dropped("a null @id")
                case .string(let s):
                    var defs: [String: Bool] = [:]
                    let resolved = try await expandIRI(
                        value: s,
                        activeContext: &ctx,
                        documentRelative: true,
                        defined: &defs,
                        options: options
                    )
                    if let resolved {
                        result["@id"] = .string(resolved)
                    } else {
                        try options.dropped("the @id '\(s)'")
                        if hasKeywordForm(s) {
                            // §5.3 step 3: a keyword-form string that
                            // isn't a real keyword resolves to null but
                            // is still emitted as @id (jsonld.js does
                            // this — the @id slot persists as null).
                            result["@id"] = .null
                        }
                    }
                default:
                    throw .other(code: "invalid @id value",
                                 message: "@id value must be a string")
                }
            } else if expandedKey == "@type" {
                let typeValues: [JSON]
                switch rawValue {
                case .string: typeValues = [rawValue]
                case .array(let arr): typeValues = arr
                default:
                    // §7.1: bare @type values that aren't strings or
                    // arrays of strings are invalid.
                    throw .other(code: "invalid type value",
                                 message: "@type value must be a string or array of strings")
                }
                if typeValues.isEmpty { try options.dropped("an empty @type") }
                var expandedTypes: [JSON] = []
                for item in typeValues {
                    guard case .string(let t) = item else {
                        throw .other(code: "invalid type value",
                                     message: "@type array entry must be a string")
                    }
                    var defs: [String: Bool] = [:]
                    // §7.1 step 13.4.1.2: expand @type values against
                    // the type-scoped context (pre-activation), not
                    // the activated context — keeps type names like
                    // "B" resolving against the outer @vocab even
                    // when the type-scoped @context nullifies vocab.
                    var typeCtxCopy = typeScopedContext
                    if let r = try await expandIRI(
                        value: t,
                        activeContext: &typeCtxCopy,
                        documentRelative: true,
                        vocab: true,
                        defined: &defs,
                        options: options
                    ) {
                        try checkTypeSource(r, key: key, options: options)
                        expandedTypes.append(.string(r))
                    } else {
                        try options.dropped("the @type '\(t)'")
                    }
                }
                if !expandedTypes.isEmpty {
                    // Accumulate (so aliases like `type` and the literal
                    // `@type` both contribute to one merged array).
                    var merged: [JSON] = []
                    if case .array(let existing) = result["@type"] ?? .null { merged = existing }
                    result["@type"] = .array(merged + expandedTypes)
                }
            } else if expandedKey == "@value" {
                result["@value"] = rawValue
            } else if expandedKey == "@language" {
                if case .string(let s) = rawValue {
                    result["@language"] = .string(s.lowercased())
                } else {
                    result["@language"] = rawValue
                }
            } else if expandedKey == "@direction" || expandedKey == "@index" {
                // §7.1 step 13.4.x: @index value must be a string.
                if expandedKey == "@index" {
                    if case .string = rawValue {} else {
                        throw .other(code: "invalid @index value",
                                     message: "@index value must be a string")
                    }
                }
                result[expandedKey] = rawValue
            } else if expandedKey == "@nest" {
                // §7.1 step 14: @nest keys are unwrapped — their
                // inner keys merge into the surrounding node object.
                // When the original key was a `@nest`-aliased term,
                // any property-scoped @context on that term applies
                // to the inner properties.
                var nestCtx = ctx
                if let nestLocalCtx = ctx.termDefinitions.exact(key)?.localContext {
                    nestCtx = try await processContext(
                        activeContext: nestCtx,
                        localContext: nestLocalCtx,
                        baseURL: baseURL,
                        overrideProtected: true,
                        options: options
                    )
                }
                let items: [JSON]
                if case .array(let arr) = rawValue { items = arr }
                else { items = [rawValue] }
                if items.isEmpty { try options.dropped("an empty @nest") }
                for item in items {
                    // @nest is for nested NODE-shape structure:
                    // primitives and value objects are rejected.
                    guard case .object(let inner) = item else {
                        throw .other(code: "invalid @nest value",
                                     message: "@nest value must be a map or array of maps")
                    }
                    if inner.isEmpty { try options.dropped("an empty @nest") }
                    for innerKey in inner.keys {
                        var defs: [String: Bool] = [:]
                        let expandedInner = try await expandIRI(
                            value: innerKey, activeContext: &nestCtx,
                            vocab: true, defined: &defs, options: options
                        )
                        if expandedInner == "@value" {
                            throw .other(code: "invalid @nest value",
                                         message: "@nest value cannot be a value object")
                        }
                    }
                    try await expandEntries(
                        of: inner,
                        into: &result,
                        activeContext: nestCtx,
                        typeScopedContext: typeScopedContext,
                        activeProperty: activeProperty,
                        baseURL: baseURL,
                        frameExpansion: frameExpansion,
                        ordered: ordered,
                        options: options
                    )
                }
            } else if expandedKey == "@reverse" {
                // §7.1 step 13.10: @reverse key. Inner keys whose term
                // is itself a reverse property cancel out — their
                // values become FORWARD properties on the outer node.
                // Other inner keys accumulate under the @reverse map.
                guard case .object(let reverseMap) = rawValue else {
                    throw .other(code: "invalid @reverse value",
                                 message: "@reverse value must be a map")
                }
                if reverseMap.isEmpty { try options.dropped("an empty @reverse") }
                for rk in reverseMap.keys.sorted() {
                    var rdefs: [String: Bool] = [:]
                    let revExpanded = try await expandIRI(
                        value: rk,
                        activeContext: &ctx,
                        vocab: true,
                        defined: &rdefs,
                        options: options
                    )
                    // §7.1 step 13.10.1: @reverse map keys are property
                    // IRIs — keywords and their aliases are invalid
                    // (ter25's `@reverse: {@id: …}`).
                    if let revExpanded, Keyword(rawValue: revExpanded) != nil {
                        throw .other(code: "invalid reverse property map",
                                     message: "@reverse map cannot contain keyword \(revExpanded)")
                    }
                    guard let revExpanded, revExpanded.contains(":") else {
                        try options.dropped("key '\(rk)' inside @reverse", code: "invalid property")
                        continue
                    }
                    var options = options
                    if saysNothing(reverseMap[rk]!) {
                        try checkProperty(revExpanded, key: rk, options: options)
                        options.safeMode = false
                    }
                    let expandedValue = try await expand(
                        activeContext: ctx,
                        activeProperty: rk,
                        element: reverseMap[rk]!,
                        baseURL: baseURL,
                        frameExpansion: frameExpansion,
                        ordered: ordered,
                        fromMap: false,
                        options: options
                    )
                    if case .null = expandedValue { continue }
                    let items = arrayed(expandedValue)

                    // Detect double-reverse: if the term `rk` is itself
                    // a reverse-property term, its expanded IRI lands
                    // as a FORWARD property on the outer result.
                    if ctx.termDefinitions.exact(rk)?.reverseProperty == true {
                        try checkReverseValues(items)
                        try append(items, to: revExpanded, in: &result, key: rk, options: options)
                    } else {
                        try appendReverse(items, to: revExpanded, in: &result, key: rk, options: options)
                    }
                }
            } else if expandedKey == "@list" || expandedKey == "@set" {
                // An array directly inside `@list` is a nested list only
                // for a `@container: @list` term; anywhere else its
                // brackets have no meaning and its items are merged.
                if expandedKey == "@list", case .array(let items) = rawValue,
                   items.contains(where: { if case .array = $0 { return true } else { return false } }),
                   activeProperty.flatMap({ ctx.termDefinitions.exact($0) })?.containerMapping.contains(.list) != true
                {
                    try options.dropped("the grouping of an array inside @list")
                }
                if expandedKey == "@list", case .array(let items) = rawValue, items.contains(.null) {
                    try options.dropped("a null inside @list")
                }
                let expandedValue = try await expand(
                    activeContext: ctx,
                    activeProperty: activeProperty,
                    element: rawValue,
                    baseURL: baseURL,
                    frameExpansion: frameExpansion,
                    ordered: ordered,
                    fromMap: false,
                    options: options
                )
                // Note: the spec's "list of lists" rule is checked at
                // the `@container: @list` coercion site, not on raw
                // `@list: [...]` keyword forms — flatten/compact may
                // pass already-expanded input through this branch with
                // nested @lists that the original expand already
                // validated (tli01/li02 etc.).
                if case .null = expandedValue { result[expandedKey] = .array([]) }
                else { result[expandedKey] = .array(arrayed(expandedValue)) }
            } else if expandedKey == "@included" {
                let expandedValue = try await expand(
                    activeContext: ctx,
                    activeProperty: nil,
                    element: rawValue,
                    baseURL: baseURL,
                    frameExpansion: frameExpansion,
                    ordered: ordered,
                    fromMap: false,
                    options: options
                )
                if case .null = expandedValue {
                    // §7.1 step 13.7.3: @included that expands to null
                    // means the input wasn't a node-shaped value (e.g.
                    // a scalar `"string"`).
                    throw .other(code: "invalid @included value",
                                 message: "@included value must expand to one or more node objects")
                }
                let items = arrayed(expandedValue)
                // §7.1 step 13.7.3: each @included entry must be a
                // node object — not a value object, list, or set.
                for item in items {
                    guard case .object(let m) = item else {
                        throw .other(code: "invalid @included value",
                                     message: "@included entry must be a node object")
                    }
                    if m["@value"] != nil || m["@list"] != nil || m["@set"] != nil {
                        throw .other(code: "invalid @included value",
                                     message: "@included entry must be a node object, not a value/list/set object")
                    }
                }
                try append(items, to: "@included", in: &result, key: key, options: options)
            } else if expandedKey == "@graph" {
                let expandedValue = try await expand(
                    activeContext: ctx,
                    activeProperty: "@graph",
                    element: rawValue,
                    baseURL: baseURL,
                    frameExpansion: frameExpansion,
                    ordered: ordered,
                    fromMap: false,
                    options: options
                )
                if case .null = expandedValue { result["@graph"] = .array([]) }
                else { result["@graph"] = .array(arrayed(expandedValue)) }
            } else {
                // Any other keyword (`@none`, `@default`, `@vocab`, …) has
                // no meaning as an entry of a node or value object.
                if Keyword(rawValue: expandedKey) != nil {
                    try options.dropped("key '\(key)', the keyword \(expandedKey),", code: "invalid property")
                }

                // Property-scoped contexts: layer the term's local
                // @context on top of the current ctx. §7.1 step 13.5.
                let termDef = ctx.termDefinitions.exact(key)
                var valueCtx = ctx
                if let localCtx = termDef?.localContext {
                    valueCtx = try await processContext(
                        activeContext: valueCtx,
                        localContext: localCtx,
                        baseURL: baseURL,
                        // Property-scoped contexts override protected
                        // term defs ([§4.1.11](https://www.w3.org/TR/json-ld11/#protected-term-definitions)).
                        overrideProtected: true,
                        options: options
                    )
                }
                let containers = termDef?.containerMapping ?? []

                // A property without values means the same as no property,
                // so leaving it out loses nothing. An empty list is a value.
                var options = options
                if saysNothing(rawValue), !containers.contains(.list) || rawValue == .null {
                    try checkProperty(expandedKey, key: key, options: options)
                    options.safeMode = false
                }

                // §7.1 step 13.9: @graph container. Various
                // combinations are valid:
                //  - @graph alone → wrap as {"@graph": [...]}
                //  - @graph + @index → iterate map, keys become @index
                //  - @graph + @id → iterate map, keys become @id
                //  - @graph + @type → iterate map, keys become @type
                if containers.contains(.graph) {
                    var out: [JSON] = []
                    let graphIndexed = containers.contains(.index)
                    let graphIDed = containers.contains(.id)
                    let graphTyped = containers.contains(.type)

                    if (graphIndexed || graphIDed || graphTyped),
                       case .object(let outerMap) = rawValue
                    {
                        for innerKey in outerMap.keys.sorted() {
                            let isNone = try isNoneKey(innerKey, context: valueCtx, options: options)
                            for item in try mapItems(outerMap[innerKey]!, key: innerKey, options: options) {
                                let expanded = try await expand(
                                    activeContext: valueCtx, activeProperty: key,
                                    element: item, baseURL: baseURL,
                                    frameExpansion: frameExpansion, ordered: ordered,
                                    fromMap: true, options: options
                                )
                                // If the expanded item is already
                                // wrapped in @graph (input had an
                                // explicit @graph key), unwrap it
                                // rather than nesting again.
                                let graphContents: JSON
                                if case .object(let m) = expanded,
                                   m.count == 1,
                                   let inner = m["@graph"]
                                {
                                    graphContents = .array(arrayed(inner))
                                } else if case .null = expanded {
                                    continue
                                } else {
                                    graphContents = .array(arrayed(expanded))
                                }
                                var node: [String: JSON] = ["@graph": graphContents]
                                if graphIndexed, !isNone {
                                    // Property-valued index: the
                                    // key becomes a value of the
                                    // term's @index property.
                                    if let indexProp = termDef?.indexMapping {
                                        var d2: [String: Bool] = [:]
                                        let indexPropIRI = try await expandIRI(
                                            value: indexProp, activeContext: &valueCtx,
                                            vocab: true, defined: &d2, options: options
                                        ) ?? indexProp
                                        node[indexPropIRI] = .array([.object(["@value": .string(innerKey)])])
                                    } else {
                                        node["@index"] = .string(innerKey)
                                    }
                                }
                                if graphIDed, !isNone {
                                    node["@id"] = .string(try await expandMapID(innerKey, context: &valueCtx, options: options))
                                }
                                if graphTyped {
                                    var d2: [String: Bool] = [:]
                                    let expandedT = try await expandIRI(
                                        value: innerKey, activeContext: &valueCtx,
                                        documentRelative: true, vocab: true,
                                        defined: &d2, options: options
                                    ) ?? innerKey
                                    try checkTypeSource(expandedT, key: key, options: options)
                                    node["@type"] = .array([.string(expandedT)])
                                }
                                out.append(.object(node))
                            }
                        }
                    } else {
                        let items: [JSON]
                        if case .array(let arr) = rawValue { items = arr }
                        else { items = [rawValue] }
                        for item in items {
                            if case .null = item { continue }
                            let expanded = try await expand(
                                activeContext: valueCtx, activeProperty: key,
                                element: item, baseURL: baseURL,
                                frameExpansion: frameExpansion, ordered: ordered,
                                fromMap: false, options: options
                            )
                            if case .null = expanded { continue }
                            out.append(.object(["@graph": .array(arrayed(expanded))]))
                        }
                    }

                    try append(out, to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                // §7.4 step 8: @type: @json means the value is preserved
                // verbatim as a JSON literal. Wrap and short-circuit
                // without recursive expansion.
                if termDef?.typeMapping == "@json" {
                    let wrapped = JSON.object([
                        "@value": rawValue,
                        "@type": .string("@json"),
                    ])
                    try append([wrapped], to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                // §7.1 step 13.7: @index container expansion. Each key
                // of the input map becomes an @index annotation on the
                // recursively-expanded value. When the term has a
                // property-valued `@index: "propname"` (1.1), the keys
                // become VALUES of that property instead of @index.
                if containers.contains(.index),
                   case .object(let indexMap) = rawValue
                {
                    var out: [JSON] = []
                    var indexPropIRI: String? = nil
                    var indexPropType: String? = nil
                    if let indexProp = termDef?.indexMapping {
                        var d2: [String: Bool] = [:]
                        indexPropIRI = try await expandIRI(
                            value: indexProp, activeContext: &valueCtx,
                            vocab: true, defined: &d2, options: options
                        )
                        // Pick up the property's own type-mapping (e.g.
                        // @id or @vocab) so the index key gets the same
                        // coercion an inline value would.
                        indexPropType = valueCtx.termDefinitions.exact(indexProp)?.typeMapping
                    }
                    for indexKey in indexMap.keys.sorted() {
                        // `@none` (and aliases) skip the index attachment.
                        let isNone = try isNoneKey(indexKey, context: valueCtx, options: options)
                        for item in try mapItems(indexMap[indexKey]!, key: indexKey, options: options) {
                            let expanded = try await expand(
                                activeContext: valueCtx,
                                activeProperty: key,
                                element: item,
                                baseURL: baseURL,
                                frameExpansion: frameExpansion,
                                ordered: ordered,
                                fromMap: true,
                                options: options
                            )
                            if case .null = expanded { continue }
                            for element in arrayed(expanded) {
                                guard case .object(var m) = element, !isNone else {
                                    out.append(element)
                                    continue
                                }
                                if let indexPropIRI {
                                    // §4.6.6 — a value object can't carry
                                    // arbitrary sibling properties. tpi05:
                                    // a property-valued index would try to
                                    // attach the index property to a value
                                    // object, producing an invalid shape.
                                    if m["@value"] != nil {
                                        throw .other(code: "invalid value object",
                                                     message: "cannot attach property-valued index to a value object")
                                    }
                                    // Build the index value, applying
                                    // @id/@vocab coercion from the
                                    // property's type-mapping.
                                    let entry: JSON
                                    if indexPropType == "@id" || indexPropType == "@vocab" {
                                        var d2: [String: Bool] = [:]
                                        let resolved = try await expandIRI(
                                            value: indexKey, activeContext: &valueCtx,
                                            documentRelative: true, vocab: indexPropType == "@vocab",
                                            defined: &d2, options: options
                                        )
                                        entry = .object(["@id": .string(resolved ?? indexKey)])
                                    } else {
                                        entry = .object(["@value": .string(indexKey)])
                                    }
                                    let existing = m.removeValue(forKey: indexPropIRI).map(arrayed) ?? []
                                    m[indexPropIRI] = .array([entry] + existing)
                                } else if m["@index"] == nil {
                                    m["@index"] = .string(indexKey)
                                } else {
                                    try options.dropped("the map key '\(indexKey)' over a value with its own @index")
                                }
                                out.append(.object(m))
                            }
                        }
                    }
                    if termDef?.reverseProperty == true {
                        try appendReverse(out, to: expandedKey, in: &result, key: key, options: options)
                    } else {
                        try append(out, to: expandedKey, in: &result, key: key, options: options)
                    }
                    continue
                }

                // §7.1 step 13.7.5: @id container expansion. Each key
                // of the input map becomes the @id of its inner node
                // object. Keys that are IRIs/blank-nodes pass through;
                // others get IRI-expanded against the active context.
                if containers.contains(.id),
                   case .object(let idMap) = rawValue
                {
                    var out: [JSON] = []
                    for idKey in idMap.keys.sorted() {
                        // `@none` (and aliases for it) skip the @id attachment.
                        let isNone = try isNoneKey(idKey, context: valueCtx, options: options)
                        let resolvedKey = isNone
                            ? idKey
                            : try await expandMapID(idKey, context: &valueCtx, options: options)
                        for item in try mapItems(idMap[idKey]!, key: idKey, options: options) {
                            let expanded = try await expand(
                                activeContext: valueCtx, activeProperty: key,
                                element: item, baseURL: baseURL,
                                frameExpansion: frameExpansion, ordered: ordered,
                                fromMap: true, options: options
                            )
                            if case .null = expanded { continue }
                            for element in arrayed(expanded) {
                                guard case .object(var m) = element, !isNone else {
                                    out.append(element)
                                    continue
                                }
                                if case .string(let own) = m["@id"] ?? .null {
                                    if !own.isIdentical(to: resolvedKey) {
                                        try options.dropped("the map key '\(idKey)' over a node with its own @id")
                                    }
                                } else {
                                    m["@id"] = .string(resolvedKey)
                                }
                                out.append(.object(m))
                            }
                        }
                    }
                    // If the term is ALSO a reverse property, route
                    // the index-map output under @reverse instead of
                    // directly onto the result.
                    if termDef?.reverseProperty == true {
                        try appendReverse(out, to: expandedKey, in: &result, key: key, options: options)
                    } else {
                        try append(out, to: expandedKey, in: &result, key: key, options: options)
                    }
                    continue
                }

                // §7.1 step 13.7.6: @type container expansion. Each
                // key becomes a @type on its inner node.
                if containers.contains(.type),
                   case .object(let typeMap) = rawValue
                {
                    // jsonld.js expand.js line 896: revert the
                    // type-scoped context before iterating an @type
                    // container — the type-scoped def of the term we
                    // came in on (e.g. an Outer-scoped redefinition
                    // of `prop`) shouldn't bleed into the new node
                    // objects under each type-map key.
                    if let prev = valueCtx.previousContext {
                        valueCtx = prev.context
                    }
                    var out: [JSON] = []
                    for typeKey in typeMap.keys.sorted() {
                        // @none keys (and aliases) skip the @type attachment.
                        let isNone = try isNoneKey(typeKey, context: valueCtx, options: options)
                        var defs2: [String: Bool] = [:]
                        let expandedType = try await expandIRI(
                            value: typeKey, activeContext: &valueCtx,
                            documentRelative: true, vocab: true,
                            defined: &defs2, options: options
                        ) ?? typeKey
                        if !isNone { try checkTypeSource(expandedType, key: key, options: options) }

                        for item in try mapItems(typeMap[typeKey]!, key: typeKey, options: options) {
                            // Activate the type-scoped context for the
                            // type term, if it has one.
                            var typeCtx = valueCtx
                            if let typeLocalCtx = valueCtx.termDefinitions.exact(typeKey)?.localContext {
                                typeCtx = try await processContext(
                                    activeContext: typeCtx,
                                    localContext: typeLocalCtx,
                                    baseURL: baseURL,
                                    propagate: false,
                                    options: options
                                )
                            }

                            // String items in a @type map are treated
                            // as @id references (§7.1 step 13.7.6).
                            // When the term has @type: @vocab the
                            // string resolves vocab-relative; @id
                            // (default) uses document-relative.
                            let effectiveItem: JSON
                            if case .string(let s) = item {
                                let isVocab = termDef?.typeMapping == "@vocab"
                                var d2: [String: Bool] = [:]
                                var ctxM = typeCtx
                                let resolved = try await expandIRI(
                                    value: s, activeContext: &ctxM,
                                    documentRelative: !isVocab,
                                    vocab: isVocab,
                                    defined: &d2, options: options
                                ) ?? s
                                effectiveItem = .object(["@id": .string(resolved)])
                            } else {
                                effectiveItem = item
                            }
                            let expanded = try await expand(
                                activeContext: typeCtx, activeProperty: key,
                                element: effectiveItem, baseURL: baseURL,
                                frameExpansion: frameExpansion, ordered: ordered,
                                fromMap: true, options: options
                            )
                            if case .null = expanded { continue }
                            for element in arrayed(expanded) {
                                guard case .object(var m) = element else {
                                    try options.dropped("a value that is not a node under the type key '\(typeKey)'")
                                    continue
                                }
                                if !isNone {
                                    let existing = m["@type"].map(arrayed) ?? []
                                    m["@type"] = .array([.string(expandedType)] + existing)
                                }
                                out.append(.object(m))
                            }
                        }
                    }
                    try append(out, to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                // §7.1 step 13.8: @language container expansion. Each
                // key of the input map becomes the @language tag of
                // its (string) values.
                if containers.contains(.language),
                   case .object(let langMap) = rawValue
                {
                    var out: [JSON] = []
                    // Term direction overrides context default.
                    let effectiveDir = termDef?.directionMapping ?? valueCtx.defaultBaseDirection
                    for langKey in langMap.keys.sorted() {
                        // A term whose iri-mapping is `@none` means
                        // "no language" for the values under that key.
                        let isNone = try isNoneKey(langKey, context: valueCtx, options: options)
                        for item in try mapItems(langMap[langKey]!, key: langKey, options: options) {
                            // §7.1 step 13.8.6: @language container map
                            // values must be strings (or null, which
                            // is permitted and dropped — tl001).
                            // Booleans/numbers/objects throw "invalid
                            // language map value" (er35).
                            if case .null = item {
                                try options.dropped("a null value under the language key '\(langKey)'")
                                continue
                            }
                            guard case .string(let s) = item else {
                                throw .other(code: "invalid language map value",
                                             message: "@language map value must be a string or null")
                            }
                            var obj: [String: JSON] = ["@value": .string(s)]
                            if !isNone {
                                obj["@language"] = .string(langKey.lowercased())
                            }
                            switch effectiveDir {
                            case .ltr: obj["@direction"] = .string("ltr")
                            case .rtl: obj["@direction"] = .string("rtl")
                            case .null, nil: break
                            }
                            out.append(.object(obj))
                        }
                    }
                    try append(out, to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                let expandedValue = try await expand(
                    activeContext: valueCtx,
                    activeProperty: key,
                    element: rawValue,
                    baseURL: baseURL,
                    frameExpansion: frameExpansion,
                    ordered: ordered,
                    fromMap: false,
                    options: options
                )
                if case .null = expandedValue { continue }

                if containers.contains(.list) {
                    // Nested arrays are already nested lists here. The
                    // spec's "list of lists" rule fires only in 1.0
                    // processing mode (ter24/ter32).
                    let list: JSON
                    if case .object(let m) = expandedValue, m["@list"] != nil {
                        list = expandedValue
                    } else {
                        list = .object(["@list": .array(arrayed(expandedValue))])
                    }
                    try append([list], to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                // Reverse property: accumulate under @reverse instead of
                // result[expandedKey] directly. §7.1 step 13.13.
                if termDef?.reverseProperty == true {
                    try appendReverse(arrayed(expandedValue), to: expandedKey, in: &result, key: key, options: options)
                    continue
                }

                // Accumulate when multiple keys expand to the same IRI
                // (e.g. a defined term, the vocab fallback for a bare
                // suffix, and the absolute IRI all collide on one slot).
                try append(arrayed(expandedValue), to: expandedKey, in: &result, key: key, options: options)
            }
        }
    }

    /// `value` itself when it is an array, otherwise an array of it.
    private static func arrayed(_ value: JSON) -> [JSON] {
        if case .array(let items) = value { return items }
        return [value]
    }

    /// True for null, and for an array that is empty or holds only nulls.
    private static func saysNothing(_ value: JSON) -> Bool {
        arrayed(value).allSatisfy { $0 == .null }
    }

    /// A property with values is checked when they become quads. Without
    /// any, this is the last place that sees it.
    private static func checkProperty(_ iri: String, key: String, options: Options) throws(JSONLD.Error) {
        guard RDFTerm.isWellFormedIRI(iri) else {
            try options.dropped("key '\(key)', which does not expand to a well-formed IRI,", code: "invalid property")
            return
        }
    }

    /// The values under one key of a container map.
    private static func mapItems(_ value: JSON, key: String, options: Options) throws(JSONLD.Error) -> [JSON] {
        let items = arrayed(value)
        if items.isEmpty { try options.dropped("the map key '\(key)' over an empty array") }
        return items
    }

    /// True when a container-map key means "no key": `@none` or an alias.
    private static func isNoneKey(_ key: String, context: ActiveContext, options: Options) throws(JSONLD.Error) -> Bool {
        if key == "@none" { return true }
        guard context.termDefinitions.exact(key)?.iriMapping == "@none" else { return false }
        try options.dropped("the map key '\(key)', an alias of @none,")
        return true
    }

    /// Expands a key of an `@id` container map.
    private static func expandMapID(
        _ key: String, context: inout ActiveContext, options: Options
    ) async throws(JSONLD.Error) -> String {
        if key.hasPrefix("_:") { return key }
        var defs: [String: Bool] = [:]
        return try await expandIRI(
            value: key, activeContext: &context,
            documentRelative: true, defined: &defs, options: options
        ) ?? key
    }

    /// `allowRelativeTypes` covers values of a literal `@type` key only.
    /// Through an alias or a type map, any term of the document could
    /// carry text that the canonical form leaves out.
    private static func checkTypeSource(_ iri: String, key: String, options: Options) throws(JSONLD.Error) {
        if options.allowRelativeTypes, key != "@type", RDFTerm.isRelativeType(iri) {
            try options.dropped("the relative type '\(iri)' of key '\(key)'")
        }
    }

    /// Adds `items` after the values that `iri` already has in `result`.
    private static func append(
        _ items: [JSON], to iri: String, in result: inout [String: JSON],
        key: String, options: Options
    ) throws(JSONLD.Error) {
        if items.isEmpty { try options.dropped("key '\(key)', which has no values,") }
        guard let index = result.index(forKey: iri) else {
            result[iri] = .array(items)
            return
        }
        guard result.keys[index].isIdentical(to: iri) else {
            throw .other(code: "invalid property",
                         message: "two properties of one object differ only in Unicode normalization: \(iri)")
        }
        result[iri] = .array(arrayed(result.values[index]) + items)
    }

    /// As ``append(_:to:in:key:options:)``, under `@reverse`.
    private static func appendReverse(
        _ items: [JSON], to iri: String, in result: inout [String: JSON],
        key: String, options: Options
    ) throws(JSONLD.Error) {
        try checkReverseValues(items)
        var reverse: [String: JSON] = [:]
        if case .object(let existing) = result["@reverse"] ?? .null { reverse = existing }
        try append(items, to: iri, in: &reverse, key: key, options: options)
        result["@reverse"] = .object(reverse)
    }

    /// §7.1 step 13.13.4: the values of a reverse property are the
    /// subjects of its statements, so they must be node objects.
    private static func checkReverseValues(_ items: [JSON]) throws(JSONLD.Error) {
        for item in items {
            guard case .object(let m) = item, m["@value"] == nil, m["@list"] == nil else {
                throw .other(code: "invalid reverse property value",
                             message: "a reverse property value must be a node object")
            }
        }
    }

    /// Value Expansion — [JSON-LD 1.1 API §7.4](https://www.w3.org/TR/json-ld11-api/#value-expansion).
    ///
    /// Applies `@type`, `@language`, `@direction` from the active
    /// property's term definition (when present) per §7.4. Handles the
    /// `@id`/`@vocab` type-coercion shortcuts for IRI-valued strings.
    static func expandValue(
        _ value: JSON,
        activeProperty: String?,
        activeContext ctx: ActiveContext,
        options: Options
    ) async throws(JSONLD.Error) -> JSON {
        let termDef = activeProperty.flatMap { ctx.termDefinitions.exact($0) }
        let typeMapping = termDef?.typeMapping

        // @id-typed string → expand as IRI and emit {"@id": ...}
        if typeMapping == "@id", case .string(let s) = value {
            var ctxMutable = ctx
            var defs: [String: Bool] = [:]
            if let expanded = try await expandIRI(
                value: s,
                activeContext: &ctxMutable,
                documentRelative: true,
                defined: &defs,
                options: options
            ) {
                return .object(["@id": .string(expanded)])
            }
        }
        // @vocab-typed string → expand with vocab + base
        if typeMapping == "@vocab", case .string(let s) = value {
            var ctxMutable = ctx
            var defs: [String: Bool] = [:]
            if let expanded = try await expandIRI(
                value: s,
                activeContext: &ctxMutable,
                documentRelative: true,
                vocab: true,
                defined: &defs,
                options: options
            ) {
                return .object(["@id": .string(expanded)])
            }
        }

        var rval: [String: JSON] = ["@value": value]

        if let type = typeMapping,
           !["@id", "@vocab", "@none"].contains(type)
        {
            rval["@type"] = .string(type)
        } else if case .string = value {
            // Only string values get language / direction tagging.
            if case .tag(let lang) = termDef?.languageMapping {
                rval["@language"] = .string(lang)
            } else if termDef?.languageMapping == nil,
                      let defaultLang = ctx.defaultLanguage
            {
                rval["@language"] = .string(defaultLang)
            }
            if let dir = termDef?.directionMapping {
                switch dir {
                case .ltr: rval["@direction"] = .string("ltr")
                case .rtl: rval["@direction"] = .string("rtl")
                case .null: break
                }
            } else if let dir = ctx.defaultBaseDirection {
                switch dir {
                case .ltr: rval["@direction"] = .string("ltr")
                case .rtl: rval["@direction"] = .string("rtl")
                case .null: break
                }
            }
        }

        return .object(rval)
    }
}