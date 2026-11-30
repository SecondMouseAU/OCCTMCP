// TopologyIndexSelection: the `index` / `indices` arguments of query_topology
// (SecondMouseAU/OCCTMCP#298). Reading them from the tool call, and checking them against the
// entity count of the body they name.

import MCP

enum TopologyIndexSelection {

    typealias ArgumentError = DrawingReadTools.ArgumentError

    /// Why `index` / `indices` cannot be combined with `filter` or `limit`.
    static let conflictDescription =
        "`index` / `indices` read the entities they name, so they cannot be combined with"
        + " `filter` or `limit`."

    /// Reads `index` and `indices` into one ordered list, or nil when neither is given.
    ///
    /// A JSON null counts as not given. An empty `indices` is a list of nothing and stays a list:
    /// reading it as not given would answer with every entity on the body. A value that is not an
    /// integer is an error, never skipped, and so is a list given with a non-empty `filter` or a
    /// `limit`, read from the arguments as sent so a filter value the filter parser would drop
    /// still counts.
    static func read(
        index: Value?, indices: Value?, filter: Value?, limit: Value?
    ) -> Result<[Int]?, ArgumentError> {
        list(index: index, indices: indices).flatMap { values in
            guard values != nil, filterGiven(filter) || DrawingReadTools.present(limit) != nil
            else { return .success(values) }
            return .failure(ArgumentError(description: conflictDescription))
        }
    }

    /// The error for the first entry of `indices` that is not a position among `count` entities.
    ///
    /// Valid positions are `0 ..< count` in the same enumeration order the query's own rows
    /// number by, so a negative value and one past the last entity are both out of range.
    static func rangeError(_ indices: [Int], entity: String, count: Int) -> ArgumentError? {
        guard let bad = indices.first(where: { $0 < 0 || $0 >= count }) else { return nil }
        let plural = entity == "vertex" ? "vertices" : "\(entity)s"
        let range =
            count == 0
            ? "so there is no valid index" : "so valid indices are 0 to \(count - 1)"
        return ArgumentError(
            description:
                "\(entity) index \(bad) is out of range: this body has \(count) \(plural), \(range)."
        )
    }

    private static func list(index: Value?, indices: Value?) -> Result<[Int]?, ArgumentError> {
        switch (DrawingReadTools.present(index), DrawingReadTools.present(indices)) {
        case (nil, nil):
            return .success(nil)
        case (.some, .some):
            return .failure(ArgumentError(description: "pass `index` or `indices`, not both."))
        case (let one?, nil):
            guard let value = one.intValue else {
                return .failure(
                    ArgumentError(
                        description: "`index` must be an integer, got \(describe(one))."))
            }
            return .success([value])
        case (nil, let many?):
            guard let items = many.arrayValue else {
                return .failure(
                    ArgumentError(
                        description:
                            "`indices` must be an array of integers, got \(describe(many))."))
            }
            var values: [Int] = []
            for (position, item) in items.enumerated() {
                guard let value = item.intValue else {
                    return .failure(
                        ArgumentError(
                            description:
                                "`indices[\(position)]` must be an integer, got \(describe(item))."
                        ))
                }
                values.append(value)
            }
            return .success(values)
        }
    }

    /// True when `filter` is anything but absent, `null` or an empty object.
    private static func filterGiven(_ filter: Value?) -> Bool {
        guard let filter = DrawingReadTools.present(filter) else { return false }
        if case .object(let fields) = filter { return !fields.isEmpty }
        return true
    }

    private static func describe(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .string(let text): return "\"\(text)\""
        default: return "\(value)"
        }
    }
}
