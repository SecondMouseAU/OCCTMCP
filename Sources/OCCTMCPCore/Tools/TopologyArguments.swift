// TopologyArguments: the `filter` and `limit` arguments of query_topology and select_topology,
// read by one piece of code so that a value of the wrong type is an error that names the argument
// and not an argument the tool answers as if it had not been sent (SecondMouseAU/OCCTMCP#313).

import MCP

enum TopologyArguments {

    /// The members of the `filter` argument, or nil when it is absent or JSON null.
    ///
    /// Anything else that is not an object is an error naming `filter`, so a filter written as a
    /// string is never read as no filter.
    static func filterFields(_ value: Value?) throws -> [String: Value]? {
        guard let value = DrawingReadTools.present(value) else { return nil }
        guard case .object(let fields) = value else {
            throw DrawingReadTools.ArgumentError(description: "`filter` must be an object.")
        }
        return fields
    }

    /// The `limit` argument, or nil when it is absent or JSON null.
    ///
    /// A value that is not a whole number of at least 1 is an error naming `limit`.
    static func limit(_ value: Value?) throws -> Int? {
        try DrawingReadTools.optionalInt(value, name: "limit", in: 1...Int.max)
    }
}
