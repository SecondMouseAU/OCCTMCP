// ArgumentTypeTests (SecondMouseAU/OCCTMCP#322): an argument of the wrong type used to be read as
// absent, so the tool answered as if it had not been sent. Every case here builds its arguments
// from JSON text and calls the real tool through `dispatch`.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("A tool argument of the wrong type is an error naming it (SecondMouseAU/OCCTMCP#322)")
struct ArgumentTypeTests {

    // MARK: - Harness

    /// Calls `tool` on a scene holding one box, `box`, with `json` as its arguments.
    ///
    /// Most cases name a body that is not in the scene, so a call that gets past the argument
    /// reading answers from the tool itself and renders or writes nothing.
    static func call(_ tool: String, _ json: String) async throws -> TopologyToolHarness.Reply {
        let dir = try TopologyToolHarness.makeScene(id: "box", TopologyToolHarness.box())
        defer { try? FileManager.default.removeItem(at: dir) }
        return try await TopologyToolHarness.call(tool, json, in: dir)
    }

    // MARK: - Whole numbers

    /// One whole-number argument: the call that carries it, and the range it takes.
    struct WholeNumber: Sendable, CustomTestStringConvertible {
        let tool: String
        /// The name the error gives it.
        let name: String
        /// The arguments, with `@` where the value goes.
        let json: String
        /// What the error says the range is.
        let range: String
        let minimum: Int
        let maximum: Int?
        /// Text the tool answers with once its arguments have been read.
        let reached: String
        /// What it answers with for `null`, which is the argument not sent.
        let whenAbsent: String

        var testDescription: String { "\(tool) \(name)" }

        func arguments(_ value: String) -> String {
            json.replacingOccurrences(of: "@", with: value)
        }
    }

    static func whole(
        _ tool: String, _ name: String, _ json: String, minimum: Int, maximum: Int? = nil,
        reached: String, whenAbsent: String? = nil
    ) -> WholeNumber {
        let range = maximum.map { "from \(minimum) to \($0)" } ?? "at least \(minimum)"
        return WholeNumber(
            tool: tool, name: name, json: json, range: range, minimum: minimum, maximum: maximum,
            reached: reached, whenAbsent: whenAbsent ?? reached)
    }

    private static let pair = #""fromBodyId": "nobody", "toBodyId": "no-one""#
    private static let reference = #""fromBodyId": "nobody", "referenceBodyId": "nobody""#
    private static let body = #""bodyId": "nobody""#

    static let wholeNumbers: [WholeNumber] = [
        whole(
            "diff_overlay", "since", #"{"since": @}"#, minimum: 1,
            reached: "Not enough history: requested"),
        whole(
            "compare_versions", "since", #"{"since": @}"#, minimum: 1,
            reached: "Not enough history: requested"),
        whole(
            "highlight_selection", "index",
            #"{\#(body), "kind": "face", "scheme": "replace", "index": @}"#, minimum: 0,
            reached: "noHost", whenAbsent: "requires"),
        whole(
            "set_assembly_metadata", "componentId",
            #"{"inputPath": "/nonexistent.step", "outputPath": "/nonexistent.xbf", "#
                + #""metadata": {}, "scope": "component", "componentId": @}"#,
            minimum: 0, reached: "File not found"),
        whole(
            "inspect_assembly", "depth", #"{\#(body), "depth": @}"#, minimum: 0,
            reached: "Body not found"),
        whole(
            "graph_select", "face",
            #"{"brep_path": "/nonexistent.brep", "query": "face-neighbors", "face": @}"#,
            minimum: 0, reached: "nonexistent"),
        whole(
            "graph_select", "edge",
            #"{"brep_path": "/nonexistent.brep", "query": "edge-faces", "edge": @}"#,
            minimum: 0, reached: "nonexistent"),
        whole(
            "graph_select", "vertex",
            #"{"brep_path": "/nonexistent.brep", "query": "vertex-edges", "vertex": @}"#,
            minimum: 0, reached: "nonexistent"),
        whole(
            "measure_deviation", "maxSamples", #"{\#(pair), "maxSamples": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "measure_deviation", "sections", #"{\#(pair), "sections": @}"#, minimum: 2,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "deviation_histogram", "bins", #"{\#(reference), "bins": @}"#, minimum: 1,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "deviation_histogram", "maxSamples", #"{\#(reference), "maxSamples": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "cross_section_compare", "stations",
            #"{\#(reference), "axis": [0, 0, 1], "stations": @}"#, minimum: 1, maximum: 10_000,
            reached: "Body not found"),
        whole(
            "zone_continuity_sweep", "stations", #"{\#(body), "stations": @}"#, minimum: 2,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "symmetric_difference_volume", "maxSamples", #"{\#(reference), "maxSamples": @}"#,
            minimum: 1, maximum: 1_000_000, reached: "Body not found"),
        whole(
            "mesh_thickness", "maxSamples", #"{\#(body), "maxSamples": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "detect_symmetry", "maxSamples", #"{\#(body), "maxSamples": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "align_bodies", "maxSamples",
            #"{\#(body), "referenceBodyId": "no-one", "maxSamples": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "align_bodies", "maxIterations",
            #"{\#(body), "referenceBodyId": "no-one", "maxIterations": @}"#, minimum: 0,
            reached: "Body not found"),
        whole(
            "signed_deviation_heatmap", "bands",
            #"{\#(reference), "outputPath": "/nonexistent.png", "bands": @}"#, minimum: 1,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "mirror_or_pattern", "params.count",
            #"{\#(body), "kind": "linear", "params": {"count": @}}"#, minimum: 1,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "mirror_or_pattern", "params.totalCount",
            #"{\#(body), "kind": "circular", "params": {"totalCount": @}}"#, minimum: 1,
            maximum: 10_000, reached: "Body not found"),
        whole(
            "simplify_mesh", "targetTriangleCount",
            #"{\#(body), "outputPath": "/nonexistent.stl", "targetTriangleCount": @}"#,
            minimum: 1, reached: "Body not found", whenAbsent: "Pass exactly one of"),
        whole(
            "segment_mesh_zones", "minRegionTriangles", #"{\#(body), "minRegionTriangles": @}"#,
            minimum: 1, reached: "Body not found"),
        whole(
            "segment_mesh_zones", "maxZones", #"{\#(body), "maxZones": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "segment_mesh_zones", "registerCap", #"{\#(body), "registerCap": @}"#, minimum: 0,
            reached: "Body not found"),
        whole(
            "detect_mesh_features", "maxRings", #"{\#(body), "maxRings": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "fit_primitives", "minSupportTriangles", #"{\#(body), "minSupportTriangles": @}"#,
            minimum: 1, reached: "Body not found"),
        whole(
            "fit_primitives", "maxPrimitives", #"{\#(body), "maxPrimitives": @}"#, minimum: 0,
            reached: "Body not found"),
        whole(
            "measure_vertex_fit", "maxVertices", #"{\#(pair), "maxVertices": @}"#, minimum: 1,
            reached: "Body not found"),
        whole(
            "measure_vertex_fit", "worstN", #"{\#(pair), "worstN": @}"#, minimum: 0,
            reached: "Body not found"),
        whole(
            "query_topology", "neighborLimit",
            #"{\#(body), "entity": "face", "includeNeighbors": true, "neighborLimit": @}"#,
            minimum: 1, reached: "Body not found"),
        whole(
            "query_topology", "maxUnlimitedFaces",
            #"{\#(body), "entity": "face", "includeNeighbors": true, "maxUnlimitedFaces": @}"#,
            minimum: 0, reached: "Body not found"),
        whole(
            "render_preview", "options.width",
            #"{"outputPath": "/nonexistent.png", "bodyIds": ["nobody"], "options": {"width": @}}"#,
            minimum: 1, maximum: 16_384, reached: "Body ids not found"),
        whole(
            "render_preview", "options.height",
            #"{"outputPath": "/nonexistent.png", "bodyIds": ["nobody"], "options": {"height": @}}"#,
            minimum: 1, maximum: 16_384, reached: "Body ids not found"),
    ]

    /// A value of each JSON type that is not a whole number, and what the error calls it.
    static let notWholeNumbers: [(json: String, got: String)] = [
        (#""3""#, "a string"),
        ("2.5", "a fraction"),
        ("true", "a boolean"),
        ("[3]", "an array"),
        (#"{"n": 3}"#, "an object"),
        ("1e30", "a number out of range"),
    ]

    @Test("a whole number of the wrong type is an error naming it", arguments: wholeNumbers)
    func wholeNumberOfTheWrongType(_ argument: WholeNumber) async throws {
        for wrong in Self.notWholeNumbers {
            let reply = try await Self.call(argument.tool, argument.arguments(wrong.json))
            #expect(reply.isError, "\(wrong.json): \(reply.text)")
            #expect(
                reply.text
                    == "\(argument.tool): `\(argument.name)` must be an integer, got \(wrong.got).",
                "\(wrong.json): \(reply.text)")
        }
    }

    @Test("a whole number below its range is an error naming it", arguments: wholeNumbers)
    func wholeNumberBelowItsRange(_ argument: WholeNumber) async throws {
        for value in [argument.minimum - 1, -1, Int.min] where value < argument.minimum {
            let reply = try await Self.call(argument.tool, argument.arguments("\(value)"))
            #expect(reply.isError, "\(value): \(reply.text)")
            #expect(
                reply.text == "\(argument.tool): `\(argument.name)` must be \(argument.range).",
                "\(value): \(reply.text)")
        }
    }

    @Test(
        "a whole number above its range is an error naming it",
        arguments: wholeNumbers.filter { $0.maximum != nil })
    func wholeNumberAboveItsRange(_ argument: WholeNumber) async throws {
        let maximum = try #require(argument.maximum)
        for value in [maximum + 1, Int.max] {
            let reply = try await Self.call(argument.tool, argument.arguments("\(value)"))
            #expect(reply.isError, "\(value): \(reply.text)")
            #expect(
                reply.text == "\(argument.tool): `\(argument.name)` must be \(argument.range).",
                "\(value): \(reply.text)")
        }
    }

    @Test("a whole number written with a point or an exponent is read", arguments: wholeNumbers)
    func wholeNumberWrittenAsADecimal(_ argument: WholeNumber) async throws {
        let cases = [
            ("5.0", argument.reached), ("1e3", argument.reached), ("null", argument.whenAbsent),
        ]
        for (value, reached) in cases {
            let reply = try await Self.call(argument.tool, argument.arguments(value))
            #expect(!reply.text.contains("`\(argument.name)` must be"), "\(value): \(reply.text)")
            #expect(reply.text.contains(reached), "\(value): \(reply.text)")
        }
    }

    // MARK: - The value takes effect

    @Test(
        "since written 5.0 or 1e3 is the number of runs asked for",
        arguments: [
            ("5.0", "requested 5"), ("1e3", "requested 1000"),
        ])
    func sinceTakesEffect(_ c: (value: String, says: String)) async throws {
        for tool in ["diff_overlay", "compare_versions"] {
            let reply = try await Self.call(tool, #"{"since": \#(c.value)}"#)
            #expect(reply.text.contains(c.says), "\(tool): \(reply.text)")
        }
    }

    @Test("neighborLimit written 1.0 caps the neighbours listed at one")
    func neighborLimitTakesEffect() async throws {
        let reply = try await Self.call(
            "query_topology",
            #"{"bodyId": "box", "entity": "face", "includeNeighbors": true, "neighborLimit": 1.0, "#
                + #""maxUnlimitedFaces": 1e3}"#)
        let rows = try reply.rows("results")
        #expect(rows.count == 6)
        #expect(rows.allSatisfy { ($0["neighbors"] as? [Any])?.count == 1 }, "\(reply.text)")
        #expect(rows.allSatisfy { $0["neighborCount"] as? Int == 4 }, "\(reply.text)")
    }

    @Test(
        "bins written 5.0 gives five buckets and 1e3 a thousand",
        arguments: [
            ("5.0", 5), ("1e3", 1000),
        ])
    func binsTakeEffect(_ c: (value: String, buckets: Int)) async throws {
        let reply = try await Self.call(
            "deviation_histogram",
            #"{"fromBodyId": "box", "referenceBodyId": "box", "bins": \#(c.value)}"#)
        #expect(try reply.rows("buckets").count == c.buckets)
    }

    @Test("graph_select reads face 1.0 as face 1")
    func graphSelectFaceTakesEffect() async throws {
        let dir = try TopologyToolHarness.makeScene(id: "box", TopologyToolHarness.box())
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("box.brep").path
        let reply = try await TopologyToolHarness.call(
            "graph_select",
            #"{"brep_path": "\#(path)", "query": "face-neighbors", "face": 1.0}"#, in: dir)
        #expect(try reply.object()["face"] as? Int == 1)
    }

    // MARK: - Sample caps at the top of the range

    /// `n + maxSamples - 1` overflowed for a cap near `Int.max` and ended the process.
    @Test(
        "the largest sample cap is a cap and not a trap",
        arguments: [
            ("measure_deviation", #""fromBodyId": "box", "toBodyId": "box""#),
            ("deviation_histogram", #""fromBodyId": "box", "referenceBodyId": "box""#),
            ("mesh_thickness", #""bodyId": "box""#),
            ("detect_symmetry", #""bodyId": "box""#),
        ])
    func largestSampleCap(_ c: (tool: String, members: String)) async throws {
        let reply = try await Self.call(c.tool, #"{\#(c.members), "maxSamples": \#(Int.max)}"#)
        #expect(!reply.isError, "\(reply.text)")
    }

    @Test("a scene snapshot Int.min runs back is none, not an overflow")
    func snapshotFarBack() async {
        let history = SceneHistory()
        await history.record(ScriptManifest(version: 1, description: "one", bodies: []))
        let farthest = await history.snapshot(since: Int.min)
        let negative = await history.snapshot(since: -1)
        let zero = await history.snapshot(since: 0)
        let one = await history.snapshot(since: 1)
        #expect(farthest == nil)
        #expect(negative == nil)
        #expect(zero == nil)
        #expect(one?.description == "one")
    }

    // MARK: - Objects

    /// One object argument: the call that carries it.
    struct ObjectArgument: Sendable, CustomTestStringConvertible {
        let tool: String
        let name: String
        /// The arguments, with `@` where the value goes.
        let json: String
        /// Text the tool answers with once its arguments have been read.
        let reached: String
        /// What it answers with for `null`, where that differs.
        var whenAbsent: String? = nil

        var testDescription: String { "\(tool) \(name)" }

        func arguments(_ value: String) -> String {
            json.replacingOccurrences(of: "@", with: value)
        }
    }

    /// The tools that take render `options`, with the arguments each needs beside them.
    static let renderTools: [(tool: String, members: String, reached: String)] = [
        (
            "render_preview", #""outputPath": "/nonexistent.png", "bodyIds": ["nobody"]"#,
            "Body ids not found"
        ),
        ("pick_surface_point", #""screenX": 1, "screenY": 1"#, #""hit""#),
        (
            "signed_deviation_heatmap", reference + #", "outputPath": "/nonexistent.png""#,
            "Body not found"
        ),
        (
            "overlay_render",
            #""solidBodyId": "nobody", "meshBodyId": "nobody", "outputPath": "/nonexistent.png""#,
            "Body not found"
        ),
        ("segment_mesh_zones", body, "Body not found"),
        ("zone_continuity_sweep", body, "Body not found"),
        ("mesh_curvature", body, "Body not found"),
        ("detect_mesh_features", body, "Body not found"),
        ("fit_primitives", body, "Body not found"),
    ]

    static let objects: [ObjectArgument] =
        [
            ObjectArgument(
                tool: "add_dimension", name: "anchors",
                json: #"{"kind": "linear", "anchors": @}"#, reached: "requires anchors.from"),
            ObjectArgument(
                tool: "add_scene_primitive", name: "params",
                json: #"{"kind": "axis", "id": "a", "params": @}"#, reached: "primitiveId"),
            ObjectArgument(
                tool: "set_assembly_metadata", name: "metadata",
                json: #"{"inputPath": "/nonexistent.step", "outputPath": "/nonexistent.xbf", "#
                    + #""metadata": @}"#,
                reached: "File not found"),
            ObjectArgument(
                tool: "set_assembly_metadata", name: "metadata.customAttrs",
                json: #"{"inputPath": "/nonexistent.step", "outputPath": "/nonexistent.xbf", "#
                    + #""metadata": {"customAttrs": @}}"#,
                reached: "File not found"),
            ObjectArgument(
                tool: "mirror_or_pattern", name: "params",
                json: #"{"bodyId": "nobody", "kind": "linear", "params": @}"#,
                reached: "Body not found"),
            ObjectArgument(
                tool: "apply_feature", name: "feature",
                json: #"{"bodyId": "nobody", "feature": @}"#, reached: "Body not found",
                whenAbsent: "requires `bodyId` and `feature`"),
            ObjectArgument(
                tool: "generate_drawing", name: "spec",
                json: #"{"bodyId": "nobody", "outputPath": "/nonexistent.dxf", "spec": @}"#,
                reached: "Body not found", whenAbsent: "requires `outputPath` and `spec`"),
            ObjectArgument(
                tool: "find_correspondences", name: "transform",
                json: #"{"sourceSelectionIds": ["nobody"], "targetBodyId": "nobody", "#
                    + #""transform": @}"#,
                reached: "Target body not found"),
        ]
        + renderTools.map {
            ObjectArgument(
                tool: $0.tool, name: "options", json: "{\($0.members), \"options\": @}",
                reached: $0.reached)
        }

    static let notObjects: [(json: String, got: String)] = [
        (#""x""#, "a string"),
        ("5", "a number"),
        ("2.5", "a number"),
        ("true", "a boolean"),
        ("[1]", "an array"),
    ]

    @Test("an object of the wrong type is an error naming it", arguments: objects)
    func objectOfTheWrongType(_ argument: ObjectArgument) async throws {
        for wrong in Self.notObjects {
            let reply = try await Self.call(argument.tool, argument.arguments(wrong.json))
            #expect(reply.isError, "\(wrong.json): \(reply.text)")
            #expect(
                reply.text
                    == "\(argument.tool): `\(argument.name)` must be an object, got \(wrong.got).",
                "\(wrong.json): \(reply.text)")
        }
    }

    @Test("an object that is empty or null is read", arguments: objects)
    func emptyOrNullObject(_ argument: ObjectArgument) async throws {
        // `transform` and `feature` have required members, so an empty one is refused for those.
        let values = ["transform", "feature"].contains(argument.name) ? ["null"] : ["{}", "null"]
        for value in values {
            let reply = try await Self.call(argument.tool, argument.arguments(value))
            #expect(!reply.text.contains("`\(argument.name)` must be"), "\(value): \(reply.text)")
            let reached =
                value == "null" ? argument.whenAbsent ?? argument.reached : argument.reached
            #expect(reply.text.contains(reached), "\(value): \(reply.text)")
        }
    }

    // MARK: - Render options

    @Test("every tool with render options reads their sizes", arguments: renderTools)
    func renderSizeInEveryTool(_ c: (tool: String, members: String, reached: String)) async throws {
        let reply = try await Self.call(
            c.tool, "{\(c.members), \"options\": {\"width\": \"800\"}}")
        #expect(reply.isError)
        #expect(
            reply.text == "\(c.tool): `options.width` must be an integer, got a string.",
            "\(reply.text)")
    }

    struct OptionCase: Sendable, CustomTestStringConvertible {
        let options: String
        let says: String
        var testDescription: String { options }
    }

    static let badOptions: [OptionCase] =
        ["cameraPosition", "cameraTarget", "cameraUp"].flatMap { key in
            [
                (#""x""#, "a string"), ("5", "a number"), ("true", "a boolean"),
                ("{}", "an object"), ("[1, 2]", "an array of 2 values"),
                (#"[1, 2, "3"]"#, "an array holding a string"),
            ].map {
                OptionCase(
                    options: #"{"\#(key)": \#($0.0)}"#,
                    says: "`options.\(key)` must be an array of three numbers, got \($0.1).")
            }
        }
        + [("5", "a number"), ("true", "a boolean"), (#"["flat"]"#, "an array")].map {
            OptionCase(
                options: #"{"displayMode": \#($0.0)}"#,
                says: "`options.displayMode` must be a string, got \($0.1).")
        }

    @Test("a camera vector or displayMode of the wrong type is an error", arguments: badOptions)
    func renderOptionOfTheWrongType(_ c: OptionCase) async throws {
        let reply = try await Self.call(
            "render_preview",
            #"{"outputPath": "/nonexistent.png", "bodyIds": ["nobody"], "options": \#(c.options)}"#)
        #expect(reply.isError)
        #expect(reply.text == "render_preview: \(c.says)", "\(reply.text)")
    }

    @Test("the render options that are right are still read")
    func renderOptionsOfTheRightType() throws {
        let value = try JSONDecoder().decode(
            Value.self,
            from: Data(
                (#"{"width": 5.0, "height": 1e3, "cameraPosition": [1, 2.5, 3], "#
                    + #""cameraTarget": [0, 0, 0], "cameraUp": null, "displayMode": "flat"}"#).utf8)
        )
        let options = try parseRenderOptions(value)
        #expect(options.width == 5)
        #expect(options.height == 1000)
        #expect(options.cameraPosition == SIMD3<Float>(1, 2.5, 3))
        #expect(options.cameraTarget == SIMD3<Float>(0, 0, 0))
        #expect(options.cameraUp == nil)
        #expect(options.displayMode == .flat)
    }

    // MARK: - query_topology flags

    struct FlagCase: Sendable, CustomTestStringConvertible {
        let member: String
        let says: String
        var testDescription: String { member }
    }

    static let badFlags: [FlagCase] =
        ["includeNeighbors", "oppositeFaces"].flatMap { key in
            [
                (#""yes""#, "a string"), ("1", "a number"), ("2.5", "a number"),
                ("[true]", "an array"), (#"{"on": true}"#, "an object"),
            ].map {
                FlagCase(
                    member: #""\#(key)": \#($0.0)"#,
                    says: "`\(key)` must be true or false, got \($0.1).")
            }
        }
        + [("5", "a number"), ("true", "a boolean"), (#"["bbox"]"#, "an array")].map {
            FlagCase(
                member: #""oppositeFaces": true, "oppositeMethod": \#($0.0)"#,
                says: "`oppositeMethod` must be a string, got \($0.1).")
        }

    @Test("a query_topology flag of the wrong type is an error naming it", arguments: badFlags)
    func queryFlagOfTheWrongType(_ c: FlagCase) async throws {
        let reply = try await Self.call(
            "query_topology", #"{"bodyId": "box", "entity": "face", \#(c.member)}"#)
        #expect(reply.isError)
        #expect(reply.text == "query_topology: \(c.says)", "\(reply.text)")
    }

    @Test(
        "a query_topology flag that is null or false asks for nothing extra",
        arguments: [
            #""includeNeighbors": null, "oppositeFaces": null, "oppositeMethod": null"#,
            #""includeNeighbors": false, "oppositeFaces": false"#,
        ])
    func queryFlagAbsent(_ members: String) async throws {
        let reply = try await Self.call(
            "query_topology", #"{"bodyId": "box", "entity": "face", \#(members)}"#)
        let rows = try reply.rows("results")
        #expect(rows.count == 6)
        #expect(rows.allSatisfy { $0["neighbors"] == nil && $0["oppositeFace"] == nil })
    }

    // MARK: - highlight_selection

    @Test("highlight_selection names a wrong index instead of asking for a missing one")
    func highlightIndexIsNamed() async throws {
        let wrong = try await Self.call(
            "highlight_selection",
            #"{"bodyId": "box", "kind": "face", "scheme": "replace", "index": "1"}"#)
        #expect(wrong.text == "highlight_selection: `index` must be an integer, got a string.")
        let absent = try await Self.call(
            "highlight_selection", #"{"bodyId": "box", "kind": "face", "scheme": "replace"}"#)
        #expect(absent.isError && absent.text.contains("requires"), "\(absent.text)")
    }

    // MARK: - The shared readers say what they got

    @Test(
        "each shared reader's error names the type it got",
        arguments: [
            (
                "set_appearance", #"{"bodyId": "box", "opacity": "1"}"#,
                "set_appearance: `opacity` must be a number, got a string."
            ),
            (
                "check_thickness", #"{"bodyId": "box", "minAcceptable": true}"#,
                "check_thickness: `minAcceptable` must be a number, got a boolean."
            ),
            (
                "read_drawing", #"{"inputPath": "/nonexistent.dxf", "expandBlocks": "no"}"#,
                "`expandBlocks` must be true or false, got a string."
            ),
            (
                "list_drawing_entities", #"{"inputPath": "/nonexistent.dxf", "rectMode": 5}"#,
                "`rectMode` must be a string, got a number."
            ),
            (
                "list_drawing_entities", #"{"inputPath": "/nonexistent.dxf", "types": "LINE"}"#,
                "`types` must be an array of strings, got a string."
            ),
            (
                "list_drawing_entities",
                #"{"inputPath": "/nonexistent.dxf", "types": ["LINE", 1]}"#,
                "`types` must be an array of strings, got an array holding a number."
            ),
            (
                "list_drawing_entities", #"{"inputPath": "/nonexistent.dxf", "rect": "all"}"#,
                "`rect` must be [xmin, ymin, xmax, ymax], an array of four numbers, got a string."
            ),
            (
                "query_topology", #"{"bodyId": "box", "entity": "face", "filter": "plane"}"#,
                "query_topology: `filter` must be an object, got a string."
            ),
            (
                "query_topology", #"{"bodyId": "box", "entity": "face", "limit": "2"}"#,
                "query_topology: `limit` must be an integer, got a string."
            ),
            (
                "query_topology",
                #"{"bodyId": "box", "entity": "face", "filter": {"normalDirection": [0, 1]}}"#,
                "query_topology: `filter.normalDirection` must be an array of three numbers, "
                    + "got an array of 2 values."
            ),
        ])
    func readersSayWhatTheyGot(_ c: (tool: String, json: String, says: String)) async throws {
        let reply = try await Self.call(c.tool, c.json)
        #expect(reply.isError)
        #expect(reply.text == c.says, "\(reply.text)")
    }
}
