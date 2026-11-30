// TopologyIndexSelection: the `index` / `indices` arguments of query_topology
// (SecondMouseAU/OCCTMCP#298). Reading them from the tool call, and checking them against the
// entity count of the body they name.

import MCP

enum TopologyIndexSelection {

    /// A bad `index` / `indices` argument, worded for the caller.
    struct ArgumentError: Error, CustomStringConvertible {
        let description: String
    }

    /// Reads `index` and `indices` into one ordered list, or nil when neither is given.
    ///
    /// A JSON null counts as not given. An empty `indices` is a list of nothing and stays a list:
    /// reading it as not given would answer with every entity on the body. A value that is not an
    /// integer is an error, never skipped.
    static func read(index: Value?, indices: Value?) -> Result<[Int]?, ArgumentError> {
        let index = given(index)
        let indices = given(indices)
        switch (index, indices) {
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

    private static func given(_ value: Value?) -> Value? {
        guard let value, value != .null else { return nil }
        return value
    }

    private static func describe(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .string(let text): return "\"\(text)\""
        default: return "\(value)"
        }
    }
}
