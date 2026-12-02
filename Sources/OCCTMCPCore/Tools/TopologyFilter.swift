// TopologyFilter: the `filter` of query_topology and select_topology, as one type that both tools
// read from the tool call and apply to a face or an edge, so the two cannot accept different keys
// or keep different entities (SecondMouseAU/OCCTMCP#312).

import MCP
import simd

extension SelectionTools {

    /// The criteria query_topology and select_topology share.
    ///
    /// The face keys are `surfaceType`, `minArea`, `maxArea`, `normalDirection` and
    /// `normalTolerance`, the edge keys are `curveType`, `minLength` and `maxLength`, and every
    /// key that is given must hold. A key for the other kind of entity is not applied, and no key
    /// applies to a vertex.
    public struct Filter: Equatable {
        public var surfaceType: String?
        public var curveType: String?
        public var minArea: Double?
        public var maxArea: Double?
        public var minLength: Double?
        public var maxLength: Double?
        public var normalDirection: SIMD3<Double>?
        public var normalTolerance: Double?

        /// The `|cos - 1|` that `normalDirection` allows when `normalTolerance` is left out.
        public static let defaultNormalTolerance = 0.01

        public init(
            surfaceType: String? = nil,
            curveType: String? = nil,
            minArea: Double? = nil,
            maxArea: Double? = nil,
            minLength: Double? = nil,
            maxLength: Double? = nil,
            normalDirection: SIMD3<Double>? = nil,
            normalTolerance: Double? = nil
        ) {
            self.surfaceType = surfaceType
            self.curveType = curveType
            self.minArea = minArea
            self.maxArea = maxArea
            self.minLength = minLength
            self.maxLength = maxLength
            self.normalDirection = normalDirection
            self.normalTolerance = normalTolerance
        }
    }
}

extension SelectionTools.Filter {

    typealias ArgumentError = DrawingReadTools.ArgumentError

    /// The sentence both tool descriptions use to say what `matched` counts.
    static let matchedSentence =
        "`matched` is the number of entities that passed the filter, counted before `limit`"
        + " applies, so with no filter it equals `total`, and when `truncated` is true it is the"
        + " size of the whole match."

    /// The sentence both tool descriptions use to say which keys apply to which entity.
    static let keysByEntity =
        "`filter` keys by entity: face takes surfaceType, minArea, maxArea, normalDirection and"
        + " normalTolerance; edge takes curveType, minLength and maxLength; vertex takes none."
        + " A key for another entity is not applied, and a key that is none of these is an error."
        + " normalTolerance is a tolerance on |cos - 1| between the face normal and"
        + " normalDirection, \(defaultNormalTolerance) when omitted, not an angle."

    /// The keys a filter takes, which are the keys `read` reads.
    static let keys = [
        "surfaceType", "curveType", "minArea", "maxArea", "minLength", "maxLength",
        "normalDirection", "normalTolerance",
    ]

    /// Reads the `filter` argument of a topology tool call.
    ///
    /// Absent and JSON null are no filter. A `filter` that is not an object, a key that is not
    /// one of `keys`, a key of the wrong type, a negative `normalTolerance` and a
    /// `normalTolerance` with no `normalDirection` to apply to throw an `ArgumentError` naming
    /// the argument, never a key that is dropped.
    static func read(_ value: Value?) throws -> Self {
        guard let fields = try TopologyArguments.filterFields(value) else { return Self() }
        try DrawingReadTools.rejectUnknownArguments(fields, allowed: keys, tool: "`filter`")
        let filter = Self(
            surfaceType: try DrawingReadTools.optionalString(
                fields["surfaceType"], name: "filter.surfaceType"),
            curveType: try DrawingReadTools.optionalString(
                fields["curveType"], name: "filter.curveType"),
            minArea: try DrawingReadTools.optionalNumber(
                fields["minArea"], name: "filter.minArea"),
            maxArea: try DrawingReadTools.optionalNumber(
                fields["maxArea"], name: "filter.maxArea"),
            minLength: try DrawingReadTools.optionalNumber(
                fields["minLength"], name: "filter.minLength"),
            maxLength: try DrawingReadTools.optionalNumber(
                fields["maxLength"], name: "filter.maxLength"),
            normalDirection: try direction(fields["normalDirection"]),
            normalTolerance: try DrawingReadTools.optionalNumber(
                fields["normalTolerance"], name: "filter.normalTolerance"))
        if let tolerance = filter.normalTolerance {
            guard tolerance >= 0 else {
                throw ArgumentError(description: "`filter.normalTolerance` must not be negative.")
            }
            guard filter.normalDirection != nil else {
                throw ArgumentError(
                    description:
                        "`filter.normalTolerance` is a tolerance on `filter.normalDirection`,"
                        + " which was not given.")
            }
        }
        return filter
    }

    /// The `normalDirection` member: three finite numbers that are not all zero, or nil when absent.
    ///
    /// The vector is divided by its largest component, so a direction too small or too large to
    /// normalise as written (`[0, 0, 1e-200]`) still reads as the direction it points in.
    private static func direction(_ value: Value?) throws -> SIMD3<Double>? {
        guard let value = DrawingReadTools.present(value) else { return nil }
        guard let items = value.arrayValue, items.count == 3,
            let x = items[0].numberValue, let y = items[1].numberValue,
            let z = items[2].numberValue, x.isFinite, y.isFinite, z.isFinite
        else {
            throw ArgumentError(
                description: "`filter.normalDirection` must be an array of three numbers.")
        }
        let scale = max(abs(x), abs(y), abs(z))
        guard scale > 0 else {
            throw ArgumentError(
                description: "`filter.normalDirection` must not be the zero vector.")
        }
        return SIMD3(x, y, z) / scale
    }

    /// Whether a face passes the face keys.
    ///
    /// `surfaceType` is tested first, then the area bounds (inclusive), then `normalDirection`
    /// against `normalTolerance` on `|cos - 1|`. The area and the normal are read only when a key
    /// needs them, and a face whose normal cannot be evaluated, or is zero or not finite, does
    /// not match a direction.
    func matchesFace(
        surfaceType: String, area: @autoclosure () -> Double,
        normal: @autoclosure () -> SIMD3<Double>?
    ) -> Bool {
        if let want = self.surfaceType, want != surfaceType { return false }
        if minArea != nil || maxArea != nil {
            let value = area()
            if let lo = minArea, value < lo { return false }
            if let hi = maxArea, value > hi { return false }
        }
        if let direction = normalDirection {
            guard let n = normal() else { return false }
            let cos = simd_dot(simd_normalize(direction), simd_normalize(n))
            // Written so that a NaN cosine, from a zero normal, fails the test and is not kept.
            guard abs(cos - 1.0) <= (normalTolerance ?? Self.defaultNormalTolerance) else {
                return false
            }
        }
        return true
    }

    /// Whether an edge passes the edge keys.
    ///
    /// `curveType` is tested first, then the length bounds (inclusive). The length is read only
    /// when a bound needs it.
    func matchesEdge(curveType: String, length: @autoclosure () -> Double) -> Bool {
        if let want = self.curveType, want != curveType { return false }
        if minLength != nil || maxLength != nil {
            let value = length()
            if let lo = minLength, value < lo { return false }
            if let hi = maxLength, value > hi { return false }
        }
        return true
    }
}
