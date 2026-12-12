// ToolArguments: the arguments of one tool call, each read as one type, so an argument of the
// wrong type is an error that names it and not one the tool answers as if it had not been sent
// (SecondMouseAU/OCCTMCP#322, SecondMouseAU/OCCTMCP#346). The readers and their messages are
// those of DrawingReadTools; this holds the name once, for the lookup and the message.

import MCP
import simd

/// The arguments of one tool call, or the members of one of its object arguments, read by type.
///
/// Every reader gives nil for an argument that is absent or JSON `null`, and throws a
/// `DrawingReadTools.ArgumentError` for one of another type.
struct ToolArguments {
    let values: [String: Value]
    /// What goes before a member's name in an error, such as `options.`.
    private let prefix: String

    /// The call's own arguments.
    init(_ values: [String: Value]) {
        self.values = values
        self.prefix = ""
    }

    /// The members of the object argument named `object`.
    init(_ members: [String: Value], in object: String) {
        self.values = members
        self.prefix = object + "."
    }

    /// The name an error gives `key`.
    func name(_ key: String) -> String { prefix + key }

    func string(_ key: String) throws -> String? {
        try DrawingReadTools.optionalString(values[key], name: name(key))
    }

    func bool(_ key: String) throws -> Bool? {
        try DrawingReadTools.optionalBool(values[key], name: name(key))
    }

    func number(_ key: String) throws -> Double? {
        try DrawingReadTools.optionalNumber(values[key], name: name(key))
    }

    func int(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
        try DrawingReadTools.optionalInt(values[key], name: name(key), in: range)
    }

    func strings(_ key: String) throws -> [String]? {
        try DrawingReadTools.stringList(values[key], name: name(key))
    }

    /// An array of numbers of any length; the tool says what lengths it takes.
    func numbers(_ key: String) throws -> [Double]? {
        try DrawingReadTools.numberList(
            values[key], name: name(key), expected: "an array of numbers")
    }

    func vector3(_ key: String) throws -> SIMD3<Double>? {
        try DrawingReadTools.optionalVector3(values[key], name: name(key))
    }

    func vector4(_ key: String) throws -> SIMD4<Double>? {
        try DrawingReadTools.optionalNumbers(
            values[key], name: name(key), counts: 4...4, expected: "an array of four numbers"
        ).map { SIMD4($0[0], $0[1], $0[2], $0[3]) }
    }

    /// The members of an object argument, which name themselves `key.member` in an error.
    func object(_ key: String) throws -> ToolArguments? {
        try DrawingReadTools.optionalObject(values[key], name: name(key)).map {
            ToolArguments($0, in: name(key))
        }
    }

    /// An object whose members are all strings; a `null` member is left out.
    func stringMap(_ key: String) throws -> [String: String]? {
        guard let members = try object(key) else { return nil }
        var map: [String: String] = [:]
        for member in members.values.keys.sorted() {
            map[member] = try members.string(member)
        }
        return map
    }

    /// A string that names one of `choices`, such as a camera preset.
    func choice<Choice: RawRepresentable>(
        _ key: String, of choices: [Choice]
    ) throws -> Choice? where Choice.RawValue == String {
        guard let given = try string(key) else { return nil }
        guard let choice = Choice(rawValue: given) else {
            let names = choices.map { "\"\($0.rawValue)\"" }.joined(separator: ", ")
            throw DrawingReadTools.mismatch(name(key), "one of \(names)", got: "\"\(given)\"")
        }
        return choice
    }

    /// An array of `[x, y, z]` points; an item that is not one is named by its position.
    func points(_ key: String) throws -> [SIMD3<Double>]? {
        try items(key, expected: "an array of [x, y, z] points") { item, position in
            guard let point = try DrawingReadTools.optionalVector3(item, name: position) else {
                throw DrawingReadTools.mismatch(position, "an array of three numbers", got: "null")
            }
            return point
        }
    }

    /// An array read item by item; `read` gets each item and the name an error gives it.
    func items<Item>(
        _ key: String, expected: String, read: (Value, String) throws -> Item
    ) throws -> [Item]? {
        guard let value = DrawingReadTools.present(values[key]) else { return nil }
        guard let array = value.arrayValue else {
            throw DrawingReadTools.mismatch(
                name(key), expected, got: DrawingReadTools.typeName(value))
        }
        return try array.enumerated().map { position, item in
            try read(item, "\(name(key))[\(position)]")
        }
    }
}
