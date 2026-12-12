// DrawingReadTools+Arguments: what the shared argument readers say about a value of the wrong
// type, and the readers for an object and a vector (SecondMouseAU/OCCTMCP#322).

import MCP
import simd

extension DrawingReadTools {

    /// The most buckets, stations, bands or pattern copies one call can ask for.
    ///
    /// Each sizes an allocation, and a huge one hung the server or ended its process.
    static let maxCount = 10_000

    /// The JSON type of `value`, as an error message names it.
    static func typeName(_ value: Value) -> String {
        switch value {
        case .null: return "null"
        case .bool: return "a boolean"
        case .int: return "a number"
        case .double(let number):
            if number.isFinite { return "a number" }
            return number.isNaN ? "NaN" : "infinity"
        case .string: return "a string"
        case .data: return "binary data"
        case .array: return "an array"
        case .object: return "an object"
        @unknown default: return "a value of another type"
        }
    }

    /// The error for an argument that is not what it must be, naming what was sent instead.
    static func mismatch(_ name: String, _ expected: String, got: String) -> ArgumentError {
        ArgumentError(description: "`\(name)` must be \(expected), got \(got).")
    }

    /// An optional object; absent and JSON `null` are nil, anything else that is not one is an error.
    static func optionalObject(_ value: Value?, name: String) throws -> [String: Value]? {
        guard let value = present(value) else { return nil }
        guard case .object(let fields) = value else {
            throw mismatch(name, "an object", got: typeName(value))
        }
        return fields
    }

    /// An optional array of three finite numbers, with the same absent and `null` rule.
    static func optionalVector3(_ value: Value?, name: String) throws -> SIMD3<Double>? {
        try optionalNumbers(
            value, name: name, counts: 3...3, expected: "an array of three numbers"
        ).map { SIMD3($0[0], $0[1], $0[2]) }
    }

    /// An optional array of finite numbers whose length is in `counts`.
    static func optionalNumbers(
        _ value: Value?, name: String, counts: ClosedRange<Int>, expected: String
    ) throws -> [Double]? {
        guard let value = present(value) else { return nil }
        guard let items = value.arrayValue else {
            throw mismatch(name, expected, got: typeName(value))
        }
        guard counts.contains(items.count) else {
            let values = items.count == 1 ? "1 value" : "\(items.count) values"
            throw mismatch(name, expected, got: "an array of \(values)")
        }
        return try items.map { item in
            guard let number = item.numberValue, number.isFinite else {
                throw mismatch(name, expected, got: "an array holding \(typeName(item))")
            }
            return number
        }
    }

    /// Check the type of one end of a `measure_drawing` measurement: an entity id or a point.
    static func checkEnd(_ value: Value?, name: String) throws {
        guard let value = present(value), value.stringValue == nil else { return }
        _ = try optionalNumbers(
            value, name: name, counts: 2...3,
            expected: "an entity id or a point [x, y] or [x, y, z]")
    }
}
