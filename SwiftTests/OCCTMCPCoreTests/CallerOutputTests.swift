// No tool writes over a file of the scene through a path its caller names
// (SecondMouseAU/OCCTMCP#384).
//
// The tools that take such a path are found by walking the catalog, so that a new one that takes an
// output path and does not claim it fails here: every path-like input of every tool is listed
// below as an input, an output or not a path, and every output is called with each file of the
// scene, by its name and through a symlink, and must refuse it and change nothing.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

/// One argument of a tool that names a file the tool writes.
struct OutputArgument: Sendable, CustomTestStringConvertible {
    let tool: String
    let property: String
    /// A call with `path` as that argument and no other fault.
    let arguments: @Sendable (_ path: String) -> [String: Value]
    /// An extension the call needs of the path, so that only a link with it is tried.
    var suffix: String?
    /// A tool that replaces a body's file as an in-place edit does, which is no overwrite.
    var editsBody = false
    /// Whether the tool can be run to its end without a GPU, so that a write can be shown.
    var runsHeadless = false

    var testDescription: String { "\(tool) \(property)" }
}

/// A scene with a file of every kind that a write must not land on.
struct OutputScene: Sendable {
    let root: URL
    let dir: URL
    /// Where the links are made, outside the scene.
    let links: URL

    static let sidecars = Array(SceneFiles.sidecars).sorted()

    init() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-output-\(UUID().uuidString)")
        dir = root.appendingPathComponent("scene")
        links = root.appendingPathComponent("links")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: links, withIntermediateDirectories: true)
        for (name, size) in [("a", 10.0), ("b", 20.0)] {
            let box = try #require(Shape.box(width: size, height: size, depth: size))
            try Exporter.writeBREP(shape: box, to: dir.appendingPathComponent("\(name).brep"))
        }
        for name in ["m.stl", "section_00.png", "graph-0.json", "graph-0.sqlite"] {
            try Data("KEPT \(name)".utf8).write(to: dir.appendingPathComponent(name))
        }
        for name in Self.sidecars where name != "manifest.json" {
            try Data("KEPT \(name)".utf8).write(to: dir.appendingPathComponent(name))
        }
        try fm.createDirectory(
            at: dir.appendingPathComponent("highlight_requests"), withIntermediateDirectories: true)
        try Data("KEPT request".utf8).write(
            to: dir.appendingPathComponent("highlight_requests/request.json"))
        try ManifestStore(path: dir.appendingPathComponent("manifest.json").path).write(
            ScriptManifest(
                description: "caller outputs",
                bodies: [
                    BodyDescriptor(id: "a", file: "a.brep"),
                    BodyDescriptor(id: "b", file: "b.brep"),
                    BodyDescriptor(id: "m", file: "m.stl", format: "stl"),
                    BodyDescriptor(id: "shot", file: "section_00.png", format: "png"),
                ],
                graphs: [GraphDescriptor(id: "g", file: "graph-0.json")]))
    }

    func path(_ name: String) -> String { dir.appendingPathComponent(name).path }
    func remove() { try? FileManager.default.removeItem(at: root) }

    /// Every file under the scene directory, with what it holds, so that a change anywhere shows.
    func snapshot() -> [String: Data] {
        var found: [String: Data] = [:]
        let fm = FileManager.default
        for name in fm.subpaths(atPath: dir.path) ?? [] {
            let full = dir.appendingPathComponent(name).path
            if let destination = try? fm.destinationOfSymbolicLink(atPath: full) {
                found[name] = Data("-> \(destination)".utf8)
            } else if let data = fm.contents(atPath: full) {
                found[name] = data
            } else {
                found[name] = Data("directory".utf8)
            }
        }
        return found
    }

    /// The files of the scene that a tool must not write to, by name.
    func targets(editsBody: Bool) -> [String] {
        var names =
            Self.sidecars + [
                "highlight_requests/request.json", "graph-0.json", "graph-0.sqlite",
            ]
        if !editsBody { names += ["a.brep", "m.stl", "section_00.png"] }
        return names
    }

    /// Ways a caller can name `name`: itself, and a symlink to it that ends in `suffix`.
    func spellings(of name: String, suffix: String?) throws -> [String] {
        let link = links.appendingPathComponent(
            "link-\(UUID().uuidString.prefix(8))\(suffix ?? "")")
        try FileManager.default.createSymbolicLink(
            atPath: link.path, withDestinationPath: path(name))
        return (suffix == nil ? [path(name)] : []) + [link.path]
    }
}

@Suite("A tool that writes to a path its caller names (SecondMouseAU/OCCTMCP#384)", .serialized)
struct CallerOutputTests {

    static let box: Value = .array([.double(0), .double(0), .double(1)])

    /// Inputs that name a file that is only read.
    static let inputs: [String: Set<String>] = [
        "graph_validate": ["brep_path"], "graph_compact": ["brep_path"],
        "graph_dedup": ["brep_path"], "graph_ml": ["brep_path"], "graph_select": ["brep_path"],
        "feature_recognize": ["brep_path"], "read_drawing": ["inputPath"],
        "list_drawing_entities": ["inputPath"], "list_drawing_dimensions": ["inputPath"],
        "measure_drawing": ["inputPath"], "inspect_assembly": ["inputPath"],
        "set_assembly_metadata": ["inputPath"], "read_brep": ["inputPath"],
        "import_file": ["inputPath"], "reconstruct_import_session": ["path"],
    ]

    /// Inputs that look like a path and are not one.
    static let notPaths: [String: Set<String>] = [
        "apply_feature": ["outputBodyId"], "transform_body": ["outputBodyId"],
        "boolean_op": ["outputBodyId"], "mirror_or_pattern": ["outputBodyId", "outputBodyIdPrefix"],
        "heal_shape": ["outputBodyId"], "import_file": ["idPrefix"],
        "find_correspondences": ["targetBodyId"], "highlight_selection": ["target"],
    ]

    /// Inputs that go with an output: `imagePrefix` names the pictures inside `outputDir`.
    static let companions: [String: Set<String>] = ["cross_section_compare": ["imagePrefix"]]

    /// Every input that names a file the tool writes.
    static let outputs: [OutputArgument] = [
        OutputArgument(
            tool: "export_scene", property: "outputPath",
            arguments: {
                ["format": "brep", "outputPath": .string($0), "bodyIds": ["a", "b"]]
            }, runsHeadless: true),
        OutputArgument(
            tool: "generate_drawing", property: "outputPath",
            arguments: { ["bodyId": "a", "outputPath": .string($0), "spec": .object([:])] }),
        OutputArgument(
            tool: "set_assembly_metadata", property: "outputPath",
            arguments: {
                [
                    "inputPath": .string("/nonexistent/in.xbf"), "outputPath": .string($0),
                    "metadata": .object([:]),
                ]
            }),
        OutputArgument(
            tool: "render_preview", property: "outputPath",
            arguments: { ["outputPath": .string($0)] }),
        OutputArgument(
            tool: "deviation_histogram", property: "outputPath",
            arguments: {
                ["fromBodyId": "a", "referenceBodyId": "b", "outputPath": .string($0)]
            }, runsHeadless: true),
        OutputArgument(
            tool: "cross_section_compare", property: "outputDir",
            arguments: { path in
                let url = URL(fileURLWithPath: path)
                return [
                    "fromBodyId": "a", "referenceBodyId": "b", "axis": box, "stations": 1,
                    "outputDir": .string(url.deletingLastPathComponent().path),
                    "imagePrefix": .string(String(url.lastPathComponent.dropLast("_00.png".count))),
                ]
            }, suffix: "_00.png", runsHeadless: true),
        OutputArgument(
            tool: "signed_deviation_heatmap", property: "outputPath",
            arguments: {
                ["fromBodyId": "a", "referenceBodyId": "b", "outputPath": .string($0)]
            }),
        OutputArgument(
            tool: "overlay_render", property: "outputPath",
            arguments: { ["solidBodyId": "a", "meshBodyId": "b", "outputPath": .string($0)] }),
        OutputArgument(
            tool: "generate_mesh", property: "outputPath",
            arguments: { ["bodyId": "a", "outputPath": .string($0)] }, suffix: ".stl",
            runsHeadless: true),
        OutputArgument(
            tool: "simplify_mesh", property: "outputPath",
            arguments: {
                ["bodyId": "a", "outputPath": .string($0), "targetReduction": .double(0.5)]
            }, suffix: ".stl", runsHeadless: true),
        OutputArgument(
            tool: "graph_compact", property: "output_path",
            arguments: { ["output_path": .string($0)] }, editsBody: true),
        OutputArgument(
            tool: "graph_dedup", property: "output_path",
            arguments: { ["output_path": .string($0)] }, editsBody: true),
        OutputArgument(
            tool: "reconstruct_export_session", property: "path",
            arguments: { ["sessionId": "nobody", "path": .string($0)] }),
        OutputArgument(
            tool: "segment_mesh_zones", property: "renderPath",
            arguments: { ["bodyId": "a", "renderPath": .string($0)] }),
        OutputArgument(
            tool: "zone_continuity_sweep", property: "renderPath",
            arguments: { ["bodyId": "a", "renderPath": .string($0)] }),
        OutputArgument(
            tool: "zone_continuity_sweep", property: "chartPath",
            arguments: {
                ["bodyId": "a", "render": false, "chart": true, "chartPath": .string($0)]
            }),
        OutputArgument(
            tool: "mesh_thickness", property: "chartPath",
            arguments: { ["bodyId": "a", "chart": true, "chartPath": .string($0)] },
            runsHeadless: true),
        OutputArgument(
            tool: "mesh_curvature", property: "renderPath",
            arguments: { ["bodyId": "a", "renderPath": .string($0)] }),
        OutputArgument(
            tool: "mesh_curvature", property: "chartPath",
            arguments: {
                ["bodyId": "a", "render": false, "chart": true, "chartPath": .string($0)]
            }, runsHeadless: true),
        OutputArgument(
            tool: "fit_primitives", property: "renderPath",
            arguments: { ["bodyId": "a", "renderPath": .string($0)] }),
        OutputArgument(
            tool: "detect_mesh_features", property: "renderPath",
            arguments: { ["bodyId": "a", "renderPath": .string($0)] }),
    ]

    private func call(_ row: OutputArgument, _ path: String, in scene: OutputScene) async
        -> TopologyToolHarness.Reply
    {
        var arguments = row.arguments(path)
        // The graph tools read the BREP they rewrite from another body's file.
        if row.editsBody { arguments["brep_path"] = .string(scene.path("b.brep")) }
        return await TopologyToolHarness.call(row.tool, arguments, in: scene.dir)
    }

    // MARK: - The walk

    @Test("every path-like input of every tool is listed here as an input, an output or neither")
    func everyInputIsListed() {
        var unlisted: [String] = []
        for tool in catalogTools() {
            let properties = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
            for (property, schema) in properties
            where property.range(
                of: "path|file|dir|output|prefix|dest|target|save|write|export",
                options: [.regularExpression, .caseInsensitive]) != nil
                // A number or a flag names no file (`targetReduction`).
                && !["number", "integer", "boolean"].contains(
                    schema.objectValue?["type"]?.stringValue)
            {
                let listed =
                    Self.inputs[tool.name]?.contains(property) == true
                    || Self.notPaths[tool.name]?.contains(property) == true
                    || Self.companions[tool.name]?.contains(property) == true
                    || Self.outputs.contains { $0.tool == tool.name && $0.property == property }
                if !listed { unlisted.append("\(tool.name).\(property)") }
            }
        }
        // An input that names a file the tool writes goes through CallerOutput (and is a row of
        // `outputs` here); one that is only read is listed in `inputs`.
        #expect(unlisted.sorted() == [], "an output path no test walks")
    }

    @Test("every input listed here is one that a tool has")
    func listedInputsExist() {
        let catalog = Dictionary(
            uniqueKeysWithValues: catalogTools().map {
                (
                    $0.name,
                    Set(
                        $0.inputSchema.objectValue?["properties"]?.objectValue?.keys.map { $0 }
                            ?? [])
                )
            })
        for (table, rows) in [
            ("inputs", Self.inputs), ("notPaths", Self.notPaths), ("companions", Self.companions),
        ] {
            for (tool, properties) in rows {
                for property in properties {
                    #expect(
                        catalog[tool]?.contains(property) == true, "\(table): \(tool).\(property)")
                }
            }
        }
        for row in Self.outputs {
            #expect(catalog[row.tool]?.contains(row.property) == true, "\(row)")
        }
    }

    // MARK: - Every output refuses every file of the scene

    @Test(
        "a file of the scene is refused by its name and through a symlink, and nothing changes",
        arguments: CallerOutputTests.outputs)
    func refusesTheScenesFiles(row: OutputArgument) async throws {
        let scene = try OutputScene()
        defer { scene.remove() }
        let before = scene.snapshot()
        for target in scene.targets(editsBody: row.editsBody) {
            // A cross-section picture is named by its directory, so only a file of that name is hit.
            if row.tool == "cross_section_compare",
                target != "section_00.png", target != "highlight_requests/request.json"
            {
                continue
            }
            for path in try scene.spellings(of: target, suffix: row.suffix) {
                let reply = await call(row, path, in: scene)
                #expect(reply.isError, "\(target) through \(path): \(reply.text)")
                #expect(
                    reply.text.contains("Nothing was written"), "\(target): \(reply.text)")
                #expect(scene.snapshot() == before, "\(target) through \(path) changed the scene")
            }
        }
    }

    @Test(
        "a hard link to a file the scene keeps is not written into",
        arguments: CallerOutputTests.outputs.filter { $0.tool != "cross_section_compare" })
    func hardLinkIsNotWrittenInto(row: OutputArgument) async throws {
        let scene = try OutputScene()
        defer { scene.remove() }
        let before = scene.snapshot()
        let hard = scene.links.appendingPathComponent("hard\(row.suffix ?? "")").path
        try FileManager.default.linkItem(atPath: scene.path("annotations.json"), toPath: hard)

        let reply = await call(row, hard, in: scene)

        // A tool that replaces a body's file as an edit renames over the name it is given, which
        // leaves the other names of the file as they were; any other refuses the name.
        if !row.editsBody { #expect(reply.text.contains("Nothing was written"), "\(reply.text)") }
        #expect(scene.snapshot() == before)
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: scene.path("annotations.json")))
                == Data("KEPT annotations.json".utf8))
    }

    @Test(
        "a path in the scene directory that is none of the scene's is written",
        arguments: CallerOutputTests.outputs.filter(\.runsHeadless))
    func writesAnotherFile(row: OutputArgument) async throws {
        let scene = try OutputScene()
        defer { scene.remove() }
        let path = scene.path("made\(row.suffix ?? ".out")")

        let reply = await call(row, path, in: scene)

        #expect(!reply.isError, "\(reply.text)")
        #expect(FileManager.default.fileExists(atPath: path), "\(row) wrote nothing: \(reply.text)")
        let left = try FileManager.default.contentsOfDirectory(atPath: scene.dir.path)
            .filter { $0.hasSuffix(".partial") }
        #expect(left.isEmpty, "a file of the call's own was left behind: \(left)")
    }

    // MARK: - A path the tool makes up

    /// A tool that makes up a path when it is not given one, and a file a body of the scene has
    /// there.
    struct Default: Sendable, CustomTestStringConvertible {
        let tool: String
        let arguments: [String: Value]
        let file: String
        var testDescription: String { "\(tool) \(file)" }
    }

    static let defaults: [Default] = [
        Default(tool: "segment_mesh_zones", arguments: ["bodyId": "a"], file: "a_zones.png"),
        Default(
            tool: "zone_continuity_sweep", arguments: ["bodyId": "a"], file: "a_sweep.png"),
        Default(
            tool: "zone_continuity_sweep",
            arguments: ["bodyId": "a", "render": false, "chart": true],
            file: "a_sweep_chart.png"),
        Default(
            tool: "mesh_thickness", arguments: ["bodyId": "a", "chart": true],
            file: "a_thickness.png"),
        Default(tool: "mesh_curvature", arguments: ["bodyId": "a"], file: "a_curvature.png"),
        Default(
            tool: "mesh_curvature", arguments: ["bodyId": "a", "render": false, "chart": true],
            file: "a_curvature_hist.png"),
        Default(tool: "fit_primitives", arguments: ["bodyId": "a"], file: "a_primitives.png"),
        Default(
            tool: "detect_mesh_features", arguments: ["bodyId": "a"], file: "a_features.png"),
        Default(
            tool: "reconstruct_export_session", arguments: ["sessionId": "nobody"],
            file: "reconstruct/nobody.session.json"),
    ]

    @Test(
        "a path a tool makes up is claimed too: a body's file of that name is not written over",
        arguments: CallerOutputTests.defaults)
    func defaultPathIsClaimed(row: Default) async throws {
        let scene = try OutputScene()
        defer { scene.remove() }
        let file = scene.dir.appendingPathComponent(row.file)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("THEIRS".utf8).write(to: file)
        try ManifestStore(path: scene.path("manifest.json")).update { current in
            let current = try current.requiringScene()
            return current.replacing(
                bodies: current.bodies + [BodyDescriptor(id: "kept", file: row.file)])
        }
        let before = scene.snapshot()

        let reply = await TopologyToolHarness.call(row.tool, row.arguments, in: scene.dir)

        #expect(reply.isError, "\(reply.text)")
        #expect(reply.text.contains("Nothing was written"), "\(reply.text)")
        #expect(scene.snapshot() == before)
    }

    @Test("segment_mesh_zones answers a refused renderPath before it registers any zone")
    func refusalComesBeforeTheWork() async throws {
        let scene = try OutputScene()
        defer { scene.remove() }
        let reply = await TopologyToolHarness.call(
            "segment_mesh_zones",
            [
                "bodyId": "a", "registerZones": true,
                "renderPath": .string(scene.path("zones.json")),
            ], in: scene.dir)

        #expect(reply.isError, "\(reply.text)")
        #expect(
            try Data(contentsOf: URL(fileURLWithPath: scene.path("zones.json")))
                == Data("KEPT zones.json".utf8), "zones.json was written before the refusal")
    }

    // MARK: - The directory of the path

    /// A write that fails, or succeeds, into a directory that is not there.
    private struct Failure: Error {}

    private func writeIntoNewDirectory(
        creating: Bool, succeeding: Bool, in scene: OutputScene
    ) throws -> (error: String?, directory: String) {
        let directory = scene.root.appendingPathComponent("new").path
        let output = try CallerOutput(
            path: "\(directory)/deeper/out.png", tool: "t", argument: "outputPath",
            store: ManifestStore(path: scene.path("manifest.json")))
        do {
            try output.write(createsDirectory: creating) { staged in
                if !succeeding { throw Failure() }
                try Data("PNG".utf8).write(to: URL(fileURLWithPath: staged))
            }
            return (nil, directory)
        } catch {
            return ("\(error)", directory)
        }
    }

    @Test("a call that fails leaves no directory it made for the path")
    func failedCallLeavesNoDirectory() throws {
        let scene = try OutputScene()
        defer { scene.remove() }

        let result = try writeIntoNewDirectory(creating: true, succeeding: false, in: scene)

        #expect(result.error != nil)
        #expect(
            !FileManager.default.fileExists(atPath: result.directory), "left \(result.directory)")
    }

    @Test("a call that succeeds keeps the directories it made, with only its file in them")
    func succeededCallKeepsDirectories() throws {
        let scene = try OutputScene()
        defer { scene.remove() }

        let result = try writeIntoNewDirectory(creating: true, succeeding: true, in: scene)

        #expect(result.error == nil)
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: "\(result.directory)/deeper")
                == ["out.png"])
    }

    @Test(
        "a tool that does not make the directory is refused one that is not there, and makes none")
    func missingDirectoryIsNotMade() throws {
        let scene = try OutputScene()
        defer { scene.remove() }

        let result = try writeIntoNewDirectory(creating: false, succeeding: true, in: scene)

        let error = try #require(result.error)
        #expect(error.contains("does not exist"), "\(error)")
        #expect(!error.contains(".partial"), "\(error)")
        #expect(!FileManager.default.fileExists(atPath: result.directory))
    }

    // MARK: - The two servers agree

    @Test("the Node server keeps the same sidecars")
    func nodeKeepsTheSameSidecars() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("src/scene-files.ts")
        let text = try String(contentsOf: source, encoding: .utf8)
        let block = try #require(
            text.range(of: "SCENE_SIDECARS: ReadonlySet<string> = new Set([")
        )
        let end = try #require(text.range(of: "]);", range: block.upperBound..<text.endIndex))
        let names = text[block.upperBound..<end.lowerBound]
            .split(whereSeparator: { $0 == "," || $0 == "\n" || $0 == " " })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            .filter { !$0.isEmpty }
        #expect(Set(names) == SceneFiles.sidecars)
        let hosts = try #require(text.range(of: "HOST_DIRECTORIES: readonly string[] = ["))
        #expect(
            text[hosts.upperBound...].hasPrefix("\"highlight_requests\"]"),
            "the host directories differ from Swift's \(SceneFiles.hostDirectories)")
    }
}
