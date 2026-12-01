// get_api_reference(category: "mcp_tools") takes `tool` (a name or a list of names) or `family`
// (SecondMouseAU/OCCTMCP#317), so a caller that wants one schema is not handed all 83. Absent, the
// answer is the whole catalog as before. These tests hold what each filter answers, what a name the
// catalog lacks answers, and the family table to the catalog and to docs/reference/ in both
// directions, so a tool added to one of them without the others fails here.

import Foundation
import MCP
@testable import OCCTMCPCore
import Testing

@Suite("get_api_reference tool and family filters (SecondMouseAU/OCCTMCP#317)", .serialized)
struct GetApiReferenceSelectionTests {

    /// The most bytes the answer for `query_topology` alone may take.
    ///
    /// It is the figure SecondMouseAU/OCCTMCP#317 gives for a schema read of one tool, where the
    /// whole catalog is about 100,000.
    static let oneToolLimitBytes = 8_000

    static func ask(
        _ arguments: [String: Value], extraTools: [ExtraTool] = []
    ) async -> CallTool.Result {
        await dispatch(callName: "get_api_reference", arguments: arguments, extraTools: extraTools)
    }

    static func text(_ result: CallTool.Result) throws -> String {
        guard case .text(let text, _, _) = try #require(result.content.first) else {
            Issue.record("expected a text content block")
            return ""
        }
        return text
    }

    /// The catalog answer, decoded: its `tools` and its `count`.
    static func answer(
        _ result: CallTool.Result
    ) throws -> (tools: [NSDictionary], count: Int?, bytes: Int) {
        let body = try Self.text(result)
        #expect(result.isError != true, "\(body.prefix(300))")
        let object = try #require(
            try JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary)
        let tools = try #require(object["tools"] as? [NSDictionary])
        return (tools, object["count"] as? Int, body.utf8.count)
    }

    static func names(_ tools: [NSDictionary]) -> [String] {
        tools.compactMap { $0["name"] as? String }
    }

    /// The error text of a call that has to fail, with the failure asserted.
    static func failure(
        _ arguments: [String: Value], extraTools: [ExtraTool] = []
    ) async throws -> String {
        let result = await ask(arguments, extraTools: extraTools)
        #expect(result.isError == true, "\(arguments) did not fail")
        return try text(result)
    }

    /// The names an error message lists at its end, after its `Expected one of: `.
    static func listed(in message: String) throws -> [String] {
        let tail = try #require(message.components(separatedBy: "Expected one of: ").last)
        #expect(tail.hasSuffix("."), "the list does not end the message: \(message.suffix(60))")
        return tail.dropLast().components(separatedBy: ", ")
    }

    static func extra(_ name: String) -> ExtraTool {
        ExtraTool(
            tool: Tool(
                name: name, description: "extra \(name)",
                inputSchema: .object(["type": .string("object")])),
            handler: { _ in
                .init(content: [.text(text: "hi", annotations: nil, _meta: nil)], isError: false)
            })
    }

    // MARK: - tool

    @Test("tool answers that one tool, its description and schema, in under 8,000 bytes")
    func oneTool() async throws {
        let result = try Self.answer(await Self.ask(["tool": .string("query_topology")]))
        #expect(Self.names(result.tools) == ["query_topology"])
        #expect(result.count == 1)
        #expect(result.bytes < Self.oneToolLimitBytes, "query_topology is \(result.bytes) bytes")
        // The control for the bound: it is the tool's own schema, not a stub under the limit.
        #expect(result.bytes > 1_000, "an answer this short is not a schema (\(result.bytes))")

        // The row is the catalog's own entry for the tool.
        let entry = try #require(catalogTools().first { $0.name == "query_topology" })
        let reference = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(entry)) as? NSDictionary
        )
        #expect(result.tools.first == reference)
        let schema = try #require(result.tools.first?["inputSchema"] as? NSDictionary)
        #expect(schema["properties"] != nil)
    }

    @Test("tool is the default category: it needs no category beside it")
    func toolWithTheCategorySpelledOut() async throws {
        let bare = try Self.answer(await Self.ask(["tool": .string("get_scene")]))
        let spelled = try Self.answer(
            await Self.ask(["category": .string("mcp_tools"), "tool": .string("get_scene")]))
        #expect(Self.names(bare.tools) == ["get_scene"])
        #expect(bare.tools == spelled.tools)
    }

    @Test("a list of names answers those tools once each, in catalog order")
    func listOfNames() async throws {
        let asked: [Value] = [
            .string("measure_distance"), .string("get_scene"), .string("get_scene"),
        ]
        let result = try Self.answer(await Self.ask(["tool": .array(asked)]))
        // The control: the order asked for is not the catalog's, so this tells them apart.
        let inCatalog = catalogTools().map(\.name).filter {
            ["measure_distance", "get_scene"].contains($0)
        }
        #expect(inCatalog == ["get_scene", "measure_distance"])
        #expect(Self.names(result.tools) == inCatalog)
        #expect(result.count == 2)
    }

    @Test("a name the catalog lacks is an error that names it and lists the valid names")
    func unknownTool() async throws {
        let message = try await Self.failure(["tool": .string("query_topolgy")])
        #expect(message.contains("'query_topolgy'"), "\(message)")
        #expect(message.contains("unknown tool"), "\(message)")
        // The list is every catalog name once, in alphabetical order.
        let listed = try Self.listed(in: message)
        #expect(listed == catalogTools().map(\.name).sorted())
        #expect(listed.count == 83)
        // The control for the listing: it is names, not the catalog.
        #expect(message.utf8.count < 4_000, "\(message.utf8.count) bytes")
    }

    @Test("every unknown name in a list is named, a known one beside them is not an answer")
    func unknownNamesInAList() async throws {
        let asked: [Value] = [
            .string("get_scene"), .string("nope"), .string("Ping"), .string("nope"),
        ]
        let message = try await Self.failure(["tool": .array(asked)])
        // Each once, in the order asked: `nope` is listed twice in the request and named once.
        #expect(
            message.hasPrefix("get_api_reference: unknown tools 'nope', 'Ping'. Expected one of: "),
            "\(message.prefix(120))")
        // Names are exact: `Ping` is not `ping`.
        #expect(catalogTools().map(\.name).contains("ping"))
        let empty = try await Self.failure(["tool": .string("")])
        #expect(empty.contains("unknown tool ''"), "\(empty)")
    }

    @Test("a tool or family of the wrong type is an error that names the argument")
    func wrongTypes() async throws {
        let rows: [(String, Value)] = [
            ("tool", .int(5)), ("tool", .bool(true)), ("tool", .double(1.5)),
            ("tool", .object([:])), ("tool", .array([.int(1)])),
            ("tool", .array([.string("get_scene"), .null])),
            ("tool", .array([.string("get_scene"), .int(1)])),
            ("family", .int(5)), ("family", .bool(false)), ("family", .array([.string("core")])),
            ("family", .object([:])),
        ]
        #expect(rows.count == 11)
        for (name, value) in rows {
            let message = try await Self.failure([name: value])
            #expect(message.contains("`\(name)` must be"), "\(name) \(value): \(message)")
        }
    }

    @Test("an empty list is an error, never the whole catalog")
    func emptyList() async throws {
        let message = try await Self.failure(["tool": .array([])])
        #expect(message.contains("`tool` is an empty array"), "\(message)")
        // The control: with `tool` left out, the same call is the whole catalog.
        let whole = try Self.answer(await Self.ask([:]))
        #expect(whole.tools.count == catalogTools().count)
    }

    @Test("a JSON null is not given: the whole catalog, or the other filter alone")
    func nullIsNotGiven() async throws {
        let whole = try Self.answer(await Self.ask(["tool": .null, "family": .null]))
        #expect(whole.tools.count == catalogTools().count)
        let one = try Self.answer(await Self.ask(["tool": .string("ping"), "family": .null]))
        #expect(Self.names(one.tools) == ["ping"])
        let family = try Self.answer(
            await Self.ask(["tool": .null, "family": .string("construction")]))
        #expect(family.tools.count == 4)
    }

    // MARK: - family

    @Test("family answers that family's tools, in catalog order, and no others")
    func oneFamily() async throws {
        let result = try Self.answer(await Self.ask(["family": .string("construction")]))
        let expected: Set<String> = [
            "apply_feature", "transform_body", "boolean_op", "mirror_or_pattern",
        ]
        #expect(Set(Self.names(result.tools)) == expected)
        #expect(result.tools.count == 4)
        #expect(result.count == 4)
        #expect(Self.names(result.tools) == catalogTools().map(\.name).filter(expected.contains))
        // The control: the whole catalog is much larger than one family.
        let whole = try Self.answer(await Self.ask([:]))
        #expect(result.bytes * 5 < whole.bytes, "\(result.bytes) of \(whole.bytes)")
    }

    @Test("an unknown family is an error that names it and lists the families")
    func unknownFamily() async throws {
        let message = try await Self.failure(["family": .string("selections")])
        #expect(message.contains("unknown family 'selections'"), "\(message)")
        // The list is every family once, alphabetical. Not a `contains` per family: `selection`
        // and `io` are substrings of the echoed `selections` and of other family names.
        let listed = try Self.listed(in: message)
        #expect(listed == ToolFamilies.names)
        #expect(listed.count == 13)
        let empty = try await Self.failure(["family": .string("")])
        #expect(empty.contains("unknown family ''"), "\(empty)")
    }

    @Test("every family answers, each tool in exactly one of them")
    func everyFamilyAnswers() async throws {
        var seen: [String] = []
        for family in ToolFamilies.names {
            let result = try Self.answer(await Self.ask(["family": .string(family)]))
            #expect(!result.tools.isEmpty, "\(family) answered no tools")
            #expect(result.count == result.tools.count)
            seen += Self.names(result.tools)
        }
        #expect(seen.count == catalogTools().count, "a tool is in two families or in none")
        #expect(Set(seen) == Set(catalogTools().map(\.name)))
    }

    // MARK: - combining

    @Test("tool with family is an error, not a union or an overlap")
    func toolWithFamily() async throws {
        let message = try await Self.failure(
            ["tool": .string("ping"), "family": .string("core")])
        #expect(message.contains("`tool` or `family`, not both"), "\(message)")
    }

    @Test("tool or family with another category is an error, and script is unchanged without them")
    func otherCategories() async throws {
        for (name, value) in [("tool", Value.string("ping")), ("family", .string("core"))] {
            let message = try await Self.failure(["category": .string("script"), name: value])
            #expect(message.contains("category=script"), "\(message)")
            #expect(!message.contains("ScriptContext"), "an error is not the script answer")
        }
        let other = try await Self.failure(
            ["category": .string("primitives"), "tool": .string("ping")])
        #expect(other.contains("category=primitives"), "\(other)")

        // The controls: no filter, or a null one, still answers the category as before.
        let script = try Self.text(
            await Self.ask(["category": .string("script"), "tool": .null]))
        #expect(script.contains("ScriptContext"))
        let pointer = try Self.text(await Self.ask(["category": .string("primitives")]))
        #expect(pointer.contains("https://github.com/SecondMouseAU/OCCTSwift"))
    }

    // MARK: - extra tools

    @Test("an extra tool is answered by name, and belongs to no family")
    func extraTools() async throws {
        let extras = [Self.extra("host_tool")]
        let one = try Self.answer(
            await Self.ask(["tool": .string("host_tool")], extraTools: extras))
        #expect(Self.names(one.tools) == ["host_tool"])

        let both = try Self.answer(
            await Self.ask(
                ["tool": .array([.string("host_tool"), .string("ping")])], extraTools: extras))
        #expect(Self.names(both.tools) == ["ping", "host_tool"], "built-ins first, then extras")

        for family in ToolFamilies.names {
            let result = try Self.answer(
                await Self.ask(["family": .string(family)], extraTools: extras))
            #expect(!Self.names(result.tools).contains("host_tool"), "\(family)")
        }

        // Without the extra registered the name is unknown; with it, the valid names include it.
        let missing = try await Self.failure(["tool": .string("host_tool")])
        #expect(missing.contains("unknown tool 'host_tool'"), "\(missing)")
        #expect(!(try Self.listed(in: missing)).contains("host_tool"))
        let typo = try await Self.failure(["tool": .string("host_too")], extraTools: extras)
        #expect(try Self.listed(in: typo).contains("host_tool"), "the valid names lost the extra")
    }

    @Test("an extra that replaces a built-in answers in that built-in's family")
    func replacingExtra() async throws {
        // The catalog holds one tool of each name, and the extra's takes the built-in's place,
        // so the family, which is a list of names, answers the extra.
        let extras = [Self.extra("ping")]
        let result = try Self.answer(
            await Self.ask(["family": .string("core")], extraTools: extras))
        let ping = try #require(result.tools.first { $0["name"] as? String == "ping" })
        #expect(ping["description"] as? String == "extra ping")
        #expect(Self.names(result.tools).filter { $0 == "ping" }.count == 1)
        #expect(result.tools.count == 6, "core keeps its six tools")

        // The control: without the extra, the same family answers the built-in's description.
        let plain = try Self.answer(await Self.ask(["family": .string("core")]))
        let builtin = try #require(plain.tools.first { $0["name"] as? String == "ping" })
        #expect(builtin["description"] as? String != "extra ping")
    }

    // MARK: - the family table

    @Test("the family table names every catalog tool once, and nothing the catalog lacks")
    func familiesAgreeWithTheCatalog() {
        let declared: Set<String> = [
            "annotations", "construction", "core", "drawing-read", "engineering",
            "introspection", "io", "mesh-analysis", "mesh-visualization", "reconstruction",
            "scene-mutation", "selection", "topology-graph",
        ]
        #expect(Set(ToolFamilies.names) == declared)
        #expect(ToolFamilies.names == ToolFamilies.names.sorted())

        var familiesOf: [String: [String]] = [:]
        for (family, tools) in ToolFamilies.tools {
            #expect(!tools.isEmpty, "\(family) is empty")
            for tool in tools { familiesOf[tool, default: []].append(family) }
        }
        let catalog = catalogTools().map(\.name)
        #expect(catalog.count == 83)
        #expect(
            Set(familiesOf.keys).subtracting(catalog).isEmpty,
            "families name tools the catalog lacks: \(Set(familiesOf.keys).subtracting(catalog))")
        #expect(
            Set(catalog).subtracting(familiesOf.keys).isEmpty,
            "tools in no family: \(Set(catalog).subtracting(familiesOf.keys))")
        for (tool, families) in familiesOf {
            #expect(families.count == 1, "\(tool) is in \(families)")
        }
    }

    @Test("the family table is the pages of docs/reference/ and the tools each documents")
    func familiesAgreeWithTheDocs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("docs/reference")
        let pages = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".md") && $0 != "README.md" }
            .map { String($0.dropLast(3)) }
        #expect(!pages.isEmpty, "no pages under \(directory.path)")
        #expect(Set(pages) == Set(ToolFamilies.names), "pages \(pages.sorted())")

        for page in pages {
            let text = try String(
                contentsOf: directory.appendingPathComponent("\(page).md"), encoding: .utf8)
            // A tool's section is `## \`name\``, one per tool.
            let documented = text.split(separator: "\n").compactMap { line -> String? in
                guard line.hasPrefix("## `") else { return nil }
                return line.dropFirst(4).split(separator: "`", maxSplits: 1).first.map(String.init)
            }
            #expect(!documented.isEmpty, "\(page) documents no tool")
            let members = (ToolFamilies.tools[page] ?? []).sorted()
            #expect(
                Set(documented) == Set(members),
                "\(page): docs \(documented.sorted()), family \(members)")
        }
    }

    // MARK: - the tool's own description and schema

    @Test("the description and schema name tool and family, and the family enum is the table")
    func descriptionAndSchema() throws {
        let tool = try #require(catalogTools().first { $0.name == "get_api_reference" })
        let description = try #require(tool.description)
        #expect(description.contains("pass tool (a name or a list of names)"), "\(description)")
        #expect(description.contains("family"))
        #expect(description.contains("mcp_tools"))

        let properties = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(Set(properties.keys) == ["category", "tool", "family"])
        let toolShapes = try #require(properties["tool"]?.objectValue?["oneOf"]?.arrayValue)
        let types = toolShapes.compactMap { $0.objectValue?["type"]?.stringValue }
        #expect(types == ["string", "array"])
        let items = try #require(toolShapes.last?.objectValue?["items"]?.objectValue)
        #expect(items["type"]?.stringValue == "string")
        let families = try #require(properties["family"]?.objectValue?["enum"]?.arrayValue)
        #expect(families.compactMap(\.stringValue) == ToolFamilies.names)
        #expect(tool.inputSchema.objectValue?["additionalProperties"]?.boolValue == false)
        #expect(tool.inputSchema.objectValue?["required"] == nil, "no argument is required")
    }
}
