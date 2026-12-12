// Every property of every tool's input schema, sent with a value of the wrong type
// (SecondMouseAU/OCCTMCP#346). The cases are read from the live catalog, so an argument added
// later is covered without a row being written for it. Members the schema does not list are in
// ArgumentTypeTests+Members.swift.

import Foundation
import MCP
@testable import OCCTMCPCore
import Testing

extension ArgumentTypeTests {

    // MARK: - The catalog, as a list of arguments

    /// What a property's schema says it takes.
    enum Kind: String, Sendable {
        case string, boolean, number, integer, object, array
        /// `oneOf` a string or an array, such as the ends of `measure_drawing`.
        case stringOrArray
    }

    /// One argument of one tool, or one item of an array argument.
    struct CatalogArgument: Sendable, CustomTestStringConvertible {
        let tool: String
        /// The name an error gives it, such as `options.width`; for an item, the array's name.
        let name: String
        let kind: Kind
        let isItem: Bool
        /// The call's arguments with this one set to a value, or left out for nil.
        let call: @Sendable (Value?) -> [String: Value]

        var testDescription: String { "\(tool) \(name)\(isItem ? "[item]" : "")" }
    }

    /// Walks the input schemas of the built-in tools.
    struct CatalogWalk {
        var arguments: [CatalogArgument] = []
        /// Properties whose schema the walk does not understand, which would go untested.
        var unread: [String] = []

        /// A value no tool can act on: no body or file has this name, and nothing can be
        /// written under it.
        static let nobody = "/nonexistent/nobody"

        init() {
            let catalog = catalogTools()
            // The render options are listed in full on `render_preview` only.
            let renderOptions = catalog.first { $0.name == "render_preview" }?.inputSchema
                .objectValue?["properties"]?.objectValue?["options"]
            for tool in catalog {
                guard let schema = tool.inputSchema.objectValue,
                    let properties = schema["properties"]?.objectValue
                else { continue }
                var base = Self.required(schema)
                // Never give `execute_script` a script: a call that got past the argument under
                // test would compile it.
                if tool.name == "execute_script" { base["code"] = nil }
                for (name, property) in properties.sorted(by: { $0.key < $1.key }) {
                    var property = property
                    if name == "options", property.objectValue?["properties"] == nil,
                        let renderOptions
                    {
                        property = renderOptions
                    }
                    let fixed = base
                    walk(property, tool: tool.name, name: name, isItem: false) { value in
                        var arguments = fixed
                        arguments[name] = value
                        return arguments
                    }
                }
            }
        }

        mutating func walk(
            _ schema: Value, tool: String, name: String, isItem: Bool,
            call: @escaping @Sendable (Value?) -> [String: Value]
        ) {
            guard let fields = schema.objectValue, let kind = Self.kind(fields) else {
                unread.append("\(tool) \(name)")
                return
            }
            arguments.append(
                CatalogArgument(tool: tool, name: name, kind: kind, isItem: isItem, call: call))
            // The name of what is inside this one: an item of `points` is `points[0]`.
            let own = isItem ? "\(name)[0]" : name

            if let members = fields["properties"]?.objectValue {
                let required = Self.required(fields)
                for (key, member) in members.sorted(by: { $0.key < $1.key }) {
                    walk(member, tool: tool, name: "\(own).\(key)", isItem: false) { value in
                        var object = required
                        object[key] = value
                        return call(.object(object))
                    }
                }
            }
            if let member = fields["additionalProperties"], member.objectValue != nil {
                walk(member, tool: tool, name: "\(own).k", isItem: false) { value in
                    var object: [String: Value] = [:]
                    object["k"] = value
                    return call(.object(object))
                }
            }
            let branches = fields["oneOf"]?.arrayValue?.compactMap(\.objectValue) ?? [fields]
            for branch in branches {
                guard let items = branch["items"] else { continue }
                // At least three, the length of a point or a vector, so a reader that checks the
                // length first reports the item and not the count.
                let count = max(branch["minItems"]?.intValue ?? 0, 3)
                let others = Array(repeating: Self.dummy(items), count: count)
                walk(items, tool: tool, name: own, isItem: true) { value in
                    var array = others
                    array[0] = value ?? others[0]
                    return call(.array(array))
                }
            }
        }

        static func kind(_ schema: [String: Value]) -> Kind? {
            if let type = schema["type"]?.stringValue { return Kind(rawValue: type) }
            let types = schema["oneOf"]?.arrayValue?.compactMap { $0.objectValue?["type"] }
            return types == [.string("string"), .string("array")] ? .stringOrArray : nil
        }

        static func required(_ schema: [String: Value]) -> [String: Value] {
            let properties = schema["properties"]?.objectValue ?? [:]
            var values: [String: Value] = [:]
            for name in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                values[name] = properties[name].map(dummy) ?? .object([:])
            }
            return values
        }

        /// A value of the schema's type.
        static func dummy(_ schema: Value) -> Value {
            guard let fields = schema.objectValue else { return .string(nobody) }
            if let first = fields["enum"]?.arrayValue?.first { return first }
            if let branch = fields["oneOf"]?.arrayValue?.first { return dummy(branch) }
            switch fields["type"]?.stringValue {
            case "boolean": return .bool(false)
            case "number": return .int(1)
            case "integer": return .int(max(fields["minimum"]?.intValue ?? 1, 1))
            case "object": return .object(required(fields))
            case "array":
                let item = fields["items"] ?? .object([:])
                let count = max(fields["minItems"]?.intValue ?? 0, 1)
                return .array(Array(repeating: dummy(item), count: count))
            default: return .string(nobody)
            }
        }
    }

    static let catalog = CatalogWalk()

    /// A value of each JSON type that `kind` does not take, and what an error calls it.
    static func wrongValues(_ kind: Kind) -> [(value: Value, got: String)] {
        let string: (Value, String) = (.string("1"), "a string")
        let number: (Value, String) = (.int(5), "a number")
        let fraction: (Value, String) = (.double(2.5), "a number")
        let boolean: (Value, String) = (.bool(true), "a boolean")
        let array: (Value, String) = (.array([.int(1)]), "an array")
        let object: (Value, String) = (.object(["a": .int(1)]), "an object")
        switch kind {
        case .string: return [number, fraction, boolean, array, object]
        case .boolean: return [string, number, fraction, array, object]
        case .number: return [string, boolean, array, object]
        case .integer: return [string, (.double(2.5), "a fraction"), boolean, array, object]
        case .object: return [string, number, boolean, array]
        case .array: return [string, number, boolean, object]
        case .stringOrArray: return [number, boolean, object]
        }
    }

    /// Calls `tool` in an empty scene directory, and gives the reply with the directory's path
    /// and generated ids taken out, so two calls can be compared.
    static func callInEmptyScene(
        _ tool: String, _ arguments: [String: Value]
    ) async throws -> TopologyToolHarness.Reply {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-argument-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = await TopologyToolHarness.call(tool, arguments, in: dir)
        let text = reply.text
            .replacingOccurrences(of: dir.path, with: "<dir>")
            .replacing(#/[0-9a-fA-F]{8}/#, with: "<id>")
        return TopologyToolHarness.Reply(text: text, isError: reply.isError)
    }

    // MARK: - Every argument

    @Test("every argument of every tool refuses a wrong type", arguments: catalog.arguments)
    func catalogArgumentOfTheWrongType(_ argument: CatalogArgument) async throws {
        // `index` and `indices` say the value they got, not its type (#298).
        let saysTheValue =
            argument.tool == "query_topology" && ["index", "indices"].contains(argument.name)
        for wrong in Self.wrongValues(argument.kind) {
            let reply = try await Self.callInEmptyScene(argument.tool, argument.call(wrong.value))
            let label = "\(wrong.value): \(reply.text)"
            #expect(reply.isError, "\(label)")
            if argument.isItem {
                let names = ["`\(argument.name)` must be", "`\(argument.name)[0]` must be"]
                #expect(names.contains { reply.text.contains($0) }, "\(label)")
                #expect(reply.text.contains(", got "), "\(label)")
                if !saysTheValue {
                    #expect(reply.text.contains(wrong.got), "\(label)")
                }
            } else {
                #expect(reply.text.contains("`\(argument.name)` must be"), "\(label)")
                #expect(
                    reply.text.contains(saysTheValue ? ", got " : ", got \(wrong.got)."), "\(label)"
                )
            }
        }
    }

    @Test(
        "every argument of every tool reads JSON null as not sent",
        arguments: catalog.arguments.filter { !$0.isItem })
    func catalogArgumentThatIsNull(_ argument: CatalogArgument) async throws {
        let null = try await Self.callInEmptyScene(argument.tool, argument.call(.null))
        let absent = try await Self.callInEmptyScene(argument.tool, argument.call(nil))
        #expect(null.isError == absent.isError, "\(null.text)\n\(absent.text)")
        #expect(null.text == absent.text)
    }

    /// The walk is what the two tests above run on, so a walk that found little would pass them.
    @Test("the walk of the catalog reaches nested arguments and reads every schema")
    func catalogWalkIsComplete() {
        #expect(Self.catalog.unread.isEmpty, "\(Self.catalog.unread)")
        let names = Set(Self.catalog.arguments.map(\.testDescription))
        for name in [
            "execute_script code", "execute_script description",
            "render_preview options.renderAnnotations", "render_preview options.camera",
            "pick_surface_point options.width", "overlay_render options.background",
            "set_assembly_metadata metadata.customAttrs.k", "add_dimension anchors.k",
            "find_correspondences transform.offset", "find_correspondences transform.steps[item]",
            "fit_edge_chain points[item]", "analyze_clearance bodyIds[item]",
            "measure_drawing a[item]", "get_api_reference tool[item]",
            "read_drawing expandBlocks",
        ] {
            #expect(names.contains(name), "\(name) was not walked")
        }
        // Every property of every tool is an argument of the walk.
        for tool in catalogTools() {
            let properties = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
            for property in properties.keys {
                #expect(names.contains("\(tool.name) \(property)"), "\(tool.name) \(property)")
            }
        }
    }
}
