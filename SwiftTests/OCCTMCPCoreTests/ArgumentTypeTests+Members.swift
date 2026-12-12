// What the catalog walk in ArgumentTypeTests+Catalog.swift cannot reach (SecondMouseAU/OCCTMCP#346):
// the members of `params`, which no schema lists, arrays of the wrong length, names that are not
// ones the server knows, and what a refused call leaves alone.

import Foundation
import MCP
@testable import OCCTMCPCore
import ScriptHarness
import Testing

extension ArgumentTypeTests {

    // MARK: - Members of `params`

    /// One member of a `params` object: the call that carries it, with `@` where the value goes.
    struct Member: Sendable, CustomTestStringConvertible {
        let tool: String
        let name: String
        let json: String
        let expected: String
        /// Values of the wrong type or shape, and what the error says was sent.
        let wrong: [Wrong]

        var testDescription: String { "\(tool) \(name)" }

        func arguments(_ value: String) -> String {
            json.replacingOccurrences(of: "@", with: value)
        }
    }

    struct Wrong: Sendable {
        let json: String
        let got: String
    }

    static let notNumbers = [
        Wrong(json: #""5""#, got: "a string"), Wrong(json: "true", got: "a boolean"),
        Wrong(json: "[5]", got: "an array"), Wrong(json: #"{"a": 1}"#, got: "an object"),
    ]

    /// What is not an array of `count` numbers.
    static func notNumberArrays(_ count: Int) -> [Wrong] {
        let short = Array(repeating: "1", count: count - 1).joined(separator: ", ")
        let long = Array(repeating: "1", count: count + 1).joined(separator: ", ")
        let named = (Array(repeating: "1", count: count - 1) + [#""1""#]).joined(separator: ", ")
        return [
            Wrong(json: #""x""#, got: "a string"), Wrong(json: "5", got: "a number"),
            Wrong(json: "{}", got: "an object"),
            Wrong(
                json: "[\(short)]",
                got: count == 2 ? "an array of 1 value" : "an array of \(count - 1) values"),
            Wrong(json: "[\(long)]", got: "an array of \(count + 1) values"),
            Wrong(json: "[\(named)]", got: "an array holding a string"),
        ]
    }

    private static func vector(_ tool: String, _ name: String, _ json: String) -> Member {
        Member(
            tool: tool, name: name, json: json, expected: "an array of three numbers",
            wrong: notNumberArrays(3))
    }

    private static func number(_ tool: String, _ name: String, _ json: String) -> Member {
        Member(tool: tool, name: name, json: json, expected: "a number", wrong: notNumbers)
    }

    private static func pattern(_ key: String) -> String {
        #"{"bodyId": "nobody", "kind": "linear", "params": {"\#(key)": @}}"#
    }

    private static func primitive(_ kind: String, _ key: String) -> String {
        #"{"kind": "\#(kind)", "params": {"\#(key)": @}}"#
    }

    static let members: [Member] =
        ["planeOrigin", "planeNormal", "direction", "axisOrigin", "axisDirection"].map {
            vector("mirror_or_pattern", "params.\($0)", pattern($0))
        }
        + [
            number("mirror_or_pattern", "params.spacing", pattern("spacing")),
            number("mirror_or_pattern", "params.totalAngle", pattern("totalAngle")),
            vector("add_scene_primitive", "params.origin", primitive("trihedron", "origin")),
            number(
                "add_scene_primitive", "params.axisLength", primitive("trihedron", "axisLength")),
            vector("add_scene_primitive", "params.origin", primitive("workPlane", "origin")),
            vector("add_scene_primitive", "params.normal", primitive("workPlane", "normal")),
            number("add_scene_primitive", "params.size", primitive("workPlane", "size")),
            Member(
                tool: "add_scene_primitive", name: "params.color",
                json: primitive("workPlane", "color"), expected: "an array of four numbers",
                wrong: notNumberArrays(4)),
            vector("add_scene_primitive", "params.from", primitive("axis", "from")),
            vector("add_scene_primitive", "params.to", primitive("axis", "to")),
            number("add_scene_primitive", "params.radius", primitive("axis", "radius")),
            vector("add_scene_primitive", "params.color", primitive("axis", "color")),
            number(
                "add_scene_primitive", "params.pointRadius",
                primitive("pointCloud", "pointRadius")),
            Member(
                tool: "add_scene_primitive", name: "params.defaultColor",
                json: primitive("pointCloud", "defaultColor"),
                expected: "an array of four numbers", wrong: notNumberArrays(4)),
            Member(
                tool: "add_scene_primitive", name: "params.points",
                json: primitive("pointCloud", "points"), expected: "an array of [x, y, z] points",
                wrong: [
                    Wrong(json: #""x""#, got: "a string"), Wrong(json: "5", got: "a number"),
                    Wrong(json: "{}", got: "an object"),
                ]),
            Member(
                tool: "add_scene_primitive", name: "params.colors",
                json: primitive("pointCloud", "colors"), expected: "an array of colours",
                wrong: [
                    Wrong(json: #""x""#, got: "a string"), Wrong(json: "5", got: "a number"),
                    Wrong(json: "{}", got: "an object"),
                ]),
        ]

    @Test("a member of params of the wrong type is an error naming it", arguments: members)
    func memberOfTheWrongType(_ member: Member) async throws {
        for wrong in member.wrong {
            let reply = try await Self.call(member.tool, member.arguments(wrong.json))
            #expect(reply.isError, "\(wrong.json): \(reply.text)")
            #expect(
                reply.text
                    == "\(member.tool): `\(member.name)` must be \(member.expected), "
                    + "got \(wrong.got).",
                "\(wrong.json): \(reply.text)")
        }
    }

    @Test("a member of params that is null is not sent", arguments: members)
    func memberThatIsNull(_ member: Member) async throws {
        let null = try await Self.call(member.tool, member.arguments("null"))
        #expect(!null.text.contains("must be"), "\(null.text)")
        // The call goes on to the tool: it adds the annotation, or looks for the body.
        let reached = member.tool == "add_scene_primitive" ? "primitiveId" : "Body not found"
        #expect(null.text.contains(reached), "\(null.text)")
    }

    @Test("a null member of anchors or customAttrs is left out, not read as an empty string")
    func nullMemberOfAStringMap() throws {
        let args = ToolArguments(["anchors": .object(["from": .null, "to": .string("x")])])
        #expect(try args.stringMap("anchors") == ["to": "x"])
        #expect(try args.stringMap("customAttrs") == nil)
    }

    /// An item inside an array member, which is named by its position.
    static let badItems: [(tool: String, json: String, says: String)] = [
        (
            "add_scene_primitive",
            #"{"kind": "pointCloud", "params": {"points": [[1, 2, 3], "x"]}}"#,
            "`params.points[1]` must be an array of three numbers, got a string."
        ),
        (
            "add_scene_primitive",
            #"{"kind": "pointCloud", "params": {"points": [[1, 2]]}}"#,
            "`params.points[0]` must be an array of three numbers, got an array of 2 values."
        ),
        (
            "add_scene_primitive",
            #"{"kind": "pointCloud", "params": {"colors": [[1, 0, 0], [1, "0", 0]]}}"#,
            "`params.colors[1]` must be an array of three or more numbers, "
                + "got an array holding a string."
        ),
        (
            "add_scene_primitive",
            #"{"kind": "pointCloud", "params": {"colors": [[1, 0]]}}"#,
            "`params.colors[0]` must be an array of three or more numbers, "
                + "got an array of 2 values."
        ),
        (
            "find_correspondences",
            #"{"sourceSelectionIds": ["a"], "targetBodyId": "b", "#
                + #""transform": {"kind": "compound", "steps": [{"kind": "translate", "#
                + #""offset": "x"}]}}"#,
            "`transform.steps[0].offset` must be an array of three numbers, got a string."
        ),
        (
            "fit_edge_chain",
            #"{"points": [[0, 0, 0], [1, null, 0]]}"#,
            "`points[1]` must be an array of three numbers, got an array holding null."
        ),
        (
            "measure_drawing",
            #"{"inputPath": "/nonexistent.dxf", "measure": "distance", "a": [1, 2, 3, 4]}"#,
            "`a` must be an entity id or a point [x, y] or [x, y, z], got an array of 4 values."
        ),
        (
            "analyze_clearance",
            #"{"bodyIds": ["a", null]}"#,
            "`bodyIds` must be an array of strings, got an array holding null."
        ),
        (
            "set_appearance",
            #"{"bodyId": "box", "color": [1, "0", 0]}"#,
            "`color` must be an array of numbers, got an array holding a string."
        ),
    ]

    @Test("an item of the wrong type or length is an error naming it", arguments: badItems)
    func itemOfTheWrongType(_ c: (tool: String, json: String, says: String)) async throws {
        let reply = try await Self.call(c.tool, c.json)
        #expect(reply.isError, "\(reply.text)")
        // The drawing tools give an argument error without the tool's name.
        #expect(reply.text.hasSuffix(c.says), "\(reply.text)")
    }

    /// Vectors that are arguments of their own, where a wrong length was ignored.
    static let vectors: [(tool: String, name: String, count: Int, json: String)] = [
        ("transform_body", "translate", 3, #"{"bodyId": "nobody", "translate": @}"#),
        ("transform_body", "rotateEulerXyz", 3, #"{"bodyId": "nobody", "rotateEulerXyz": @}"#),
        ("transform_body", "rotateAxisAngle", 4, #"{"bodyId": "nobody", "rotateAxisAngle": @}"#),
        (
            "measure_deviation", "sectionAxis", 3,
            #"{"fromBodyId": "nobody", "toBodyId": "nobody", "sectionAxis": @}"#
        ),
        (
            "cross_section_compare", "axis", 3,
            #"{"fromBodyId": "nobody", "referenceBodyId": "nobody", "axis": @}"#
        ),
        (
            "cross_section_compare", "through", 3,
            #"{"fromBodyId": "nobody", "referenceBodyId": "nobody", "axis": [0, 0, 1], "#
                + #""through": @}"#
        ),
        ("zone_continuity_sweep", "axis", 3, #"{"bodyId": "nobody", "axis": @}"#),
    ]

    @Test("a vector of the wrong length is an error naming it", arguments: vectors)
    func vectorOfTheWrongLength(
        _ c: (tool: String, name: String, count: Int, json: String)
    ) async throws {
        let expected = "an array of \(c.count == 3 ? "three" : "four") numbers"
        for wrong in Self.notNumberArrays(c.count) {
            let reply = try await Self.call(
                c.tool, c.json.replacingOccurrences(of: "@", with: wrong.json))
            #expect(reply.isError, "\(wrong.json): \(reply.text)")
            #expect(
                reply.text == "\(c.tool): `\(c.name)` must be \(expected), got \(wrong.got).",
                "\(wrong.json): \(reply.text)")
        }
    }

    // MARK: - Names

    static let unknownNames: [OptionCase] = [
        OptionCase(
            options: #"{"camera": "isometric"}"#,
            says: "`options.camera` must be one of \"iso\", \"front\", \"back\", \"top\", "
                + "\"bottom\", \"left\", \"right\", got \"isometric\"."),
        OptionCase(
            options: #"{"camera": "Top"}"#,
            says: "`options.camera` must be one of \"iso\", \"front\", \"back\", \"top\", "
                + "\"bottom\", \"left\", \"right\", got \"Top\"."),
        OptionCase(
            options: #"{"displayMode": "solid"}"#,
            says: "`options.displayMode` must be one of \"wireframe\", \"shaded\", "
                + "\"shadedWithEdges\", \"flat\", \"unlit\", \"xray\", \"rendered\", "
                + "got \"solid\"."),
    ]

    @Test("a camera or displayMode name that is not one is an error", arguments: unknownNames)
    func unknownRenderName(_ c: OptionCase) async throws {
        for render in Self.renderTools {
            let reply = try await Self.call(
                render.tool, "{\(render.members), \"options\": \(c.options)}")
            #expect(reply.isError, "\(reply.text)")
            #expect(reply.text == "\(render.tool): \(c.says)", "\(reply.text)")
        }
    }

    @Test("every name the render_preview schema lists is read")
    func listedRenderNamesAreRead() throws {
        let options = try #require(
            catalogTools().first { $0.name == "render_preview" }?.inputSchema
                .objectValue?["properties"]?.objectValue?["options"]?
                .objectValue?["properties"]?.objectValue)
        for key in ["camera", "displayMode"] {
            let names = try #require(options[key]?.objectValue?["enum"]?.arrayValue)
            #expect(names.count >= 6)
            for name in names {
                let parsed = try parseRenderOptions(.object([key: name]))
                let read = key == "camera" ? parsed.camera.rawValue : parsed.displayMode.rawValue
                #expect(.string(read) == name)
            }
        }
    }

    @Test("the render options of the right type take effect")
    func renderFlagsAndBackground() throws {
        let parsed = try parseRenderOptions(
            .object(["background": .string("dark"), "renderAnnotations": .bool(false)]))
        guard case .dark = parsed.background else {
            Issue.record("background was not read")
            return
        }
        #expect(!parsed.renderAnnotations)
        #expect(try parseRenderOptions(nil).renderAnnotations)
    }

    // MARK: - A refused call changes nothing

    @Test("clear_scene with a keepHistory of the wrong type leaves the scene alone")
    func refusedCallLeavesTheScene() async throws {
        let dir = try TopologyToolHarness.makeScene(id: "box", TopologyToolHarness.box())
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = dir.appendingPathComponent("manifest.json")
        let before = try Data(contentsOf: manifest)
        let reply = try await TopologyToolHarness.call(
            "clear_scene", #"{"keepHistory": "yes"}"#, in: dir)
        #expect(reply.isError, "\(reply.text)")
        #expect(try Data(contentsOf: manifest) == before)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("box.brep").path))
    }
}
