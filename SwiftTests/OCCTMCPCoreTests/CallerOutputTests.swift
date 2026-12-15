// No tool writes over a file of the scene through a path its caller names
// (SecondMouseAU/OCCTMCP#384).
//
// The tools that take such a path are found by walking the catalog, so that a new one that takes an
// output path and does not claim it fails here. The walk reads every string a tool's input schema
// can take, at any depth (an object, an array, a union, a `$ref`) and under any name, and every one
// is listed below as an input path, an output path, an identifier or not a path, with the reason for
// the last (SecondMouseAU/OCCTMCP#394). Every output is called with each file of the scene, by its
// name and through a symlink, and must refuse it and change nothing.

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

/// The strings an input schema can take, at any depth and under any name (SecondMouseAU/OCCTMCP#394).
enum SchemaStrings {
    /// String formats that fix what a value is, so that it is no path.
    static let fixedFormats: Set<String> = [
        "date", "date-time", "time", "duration", "email", "uuid", "ipv4", "ipv6", "hostname",
    ]

    /// Every string that `root` can take, as `leaf: schema`.
    ///
    /// A leaf is spelled as a path into the input: `a.b` for the member `b` of `a`, `a[]` for each
    /// item of the array `a`, and `a{}` for the value of any other member of `a`. A union (`anyOf`,
    /// `oneOf`, `allOf`) or a `$ref` adds nothing to it. A value the schema does not describe at all
    /// can be a string, so it is a leaf too, and so is a member of an object that does not say it
    /// takes no other and an item of an array that does not say what it holds. An enum, a constant
    /// or a value of a fixed format is not one. The Node test's `stringLeaves` reads schemas the
    /// same way.
    static func leaves(of root: Value) -> [String: Value] {
        var found: [String: Value] = [:]
        let keywords = [
            "type", "enum", "const", "$ref", "anyOf", "oneOf", "allOf", "properties", "items",
            "prefixItems", "patternProperties", "additionalProperties", "unevaluatedProperties",
            "dependentSchemas", "additionalItems", "unevaluatedItems", "contains", "not", "if",
        ]
        func resolve(_ ref: String) -> Value? {
            var current: Value? = root
            for part in ref.drop(while: { $0 == "#" }).split(separator: "/") {
                // RFC 6901: `~1` is `/` and `~0` is `~`, in that order.
                let key = String(part).replacingOccurrences(of: "~1", with: "/")
                    .replacingOccurrences(of: "~0", with: "~")
                current = current?.objectValue?[key]
            }
            return current
        }
        func visit(_ schema: Value, _ path: String, _ refs: [String]) {
            switch schema {
            case .bool(let allowed):
                if allowed { found[path] = schema }
            case .object(let fields):
                if keywords.allSatisfy({ fields[$0] == nil }) {
                    found[path] = schema
                    return
                }
                if let ref = fields["$ref"]?.stringValue, !refs.contains(ref),
                    let target = resolve(ref)
                {
                    visit(target, path, refs + [ref])
                }
                for key in ["anyOf", "oneOf", "allOf"] {
                    for branch in fields[key]?.arrayValue ?? [] { visit(branch, path, refs) }
                }
                for key in ["if", "then", "else"] {
                    if let branch = fields[key] { visit(branch, path, refs) }
                }
                let types: [String]
                if let type = fields["type"]?.stringValue {
                    types = [type]
                } else {
                    types = fields["type"]?.arrayValue?.compactMap(\.stringValue) ?? []
                }
                if types.contains("string"), fields["enum"] == nil, fields["const"] == nil,
                    !fixedFormats.contains(fields["format"]?.stringValue ?? "")
                {
                    found[path] = schema
                }
                for (name, member) in fields["properties"]?.objectValue ?? [:] {
                    visit(member, path.isEmpty ? name : "\(path).\(name)", refs)
                }
                for member in fields["patternProperties"]?.objectValue?.values.map({ $0 }) ?? [] {
                    visit(member, "\(path){}", refs)
                }
                // Another member of the object takes what `additionalProperties` says, or anything
                // if it is not said: a schema that lists members, or says it is an object, and does
                // not close it.
                if fields["additionalProperties"] != .bool(false),
                    types.contains("object") || fields["properties"] != nil
                        || fields["additionalProperties"] != nil
                {
                    visit(fields["additionalProperties"] ?? .bool(true), "\(path){}", refs)
                }
                // What an object holds that the keywords above did not name takes
                // `unevaluatedProperties`.
                if let other = fields["unevaluatedProperties"], other != .bool(false) {
                    visit(other, "\(path){}", refs)
                }
                for member in fields["dependentSchemas"]?.objectValue?.values.map({ $0 }) ?? [] {
                    visit(member, path, refs)
                }
                if let items = fields["items"] {
                    for member in items.arrayValue ?? [items] { visit(member, "\(path)[]", refs) }
                }
                for member in fields["prefixItems"]?.arrayValue ?? [] {
                    visit(member, "\(path)[]", refs)
                }
                for key in ["additionalItems", "unevaluatedItems", "contains"] {
                    if let member = fields[key] { visit(member, "\(path)[]", refs) }
                }
                // An array that does not say what it holds holds anything.
                if types.contains("array"), fields["items"] == nil, fields["prefixItems"] == nil,
                    fields["contains"] == nil
                {
                    visit(.bool(true), "\(path)[]", refs)
                }
            default:
                return
            }
        }
        visit(root, "", [])
        return found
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

    /// Strings that are the id of a body of the scene, of a session or of a zone, or the start of
    /// one, by the name they have in every tool that takes them. `outputBodyId` looks like a path to
    /// a reader of the names, and is not one. A name is a leaf as `SchemaStrings` spells it:
    /// `bodyIds[]` is each member of the array `bodyIds`.
    static let identifierNames: Set<String> = [
        "bodyId", "bodyIds[]", "fromBodyId", "toBodyId", "aBodyId", "bBodyId", "newBodyId",
        "outputBodyId", "referenceBodyId", "sessionId", "zoneId", "node", "id",
    ]

    /// Identifiers that only some tools have, or that are not an id of a body as such: the id of a
    /// primitive, a cluster or a selection, a node of a graph, and a selectionId by anchor.
    static let identifiers: [String: Set<String>] = [
        "import_file": ["idPrefix"], "mirror_or_pattern": ["outputBodyIdPrefix"],
        "add_dimension": ["anchors{}"],
        "find_correspondences": ["sourceSelectionIds[]", "targetBodyId"],
        "overlay_render": ["meshBodyId", "solidBodyId"],
        "reconstruct_confirm_instances": ["clusterId", "nodes[]"],
        "remap_selection": ["selectionIds[]"],
        "show_bounding_box": ["primitiveId"],
    ]

    /// What a render tool reads of its `options`: the camera, the size and the background, by name.
    private static let pictureOptions = "how the picture is framed: names and numbers, read by name"

    /// Strings that are neither a path nor an id, with why: an enum or a value of a fixed format is
    /// not one (the walk passes those over on its own), and the rest is said here. A value that a tool
    /// takes of any shape, which the schema does not describe, is `leaf{}`; the reason says what the
    /// tool reads of it.
    static let notPaths: [String: [String: String]] = [
        "add_dimension": ["label": "text shown beside the dimension"],
        "add_scene_primitive": [
            "params{}": "the numbers, points and colours of the primitive, read by name"
        ],
        "apply_feature": [
            "feature{}":
                "the fields of a feature: numbers, points, and the ids of other features (`hole_ref`, `left`)"
        ],
        "compute_metrics": [
            "metrics[]": "the name of a metric, `volume`, `surfaceArea`, `centerOfMass` and so on"
        ],
        "detect_mesh_features": ["options{}": pictureOptions],
        "execute_script": [
            "code": "Swift source, which a script may write files from; no tool reads it as a file name",
            "description": "a short label of what the script makes",
        ],
        "find_correspondences": [
            "transform{}": "the numbers and vectors of the transform, read by name",
            "transform.steps[]{}": "a step of a compound transform: a transform, read by name",
        ],
        "fit_primitives": ["options{}": pictureOptions],
        "generate_drawing": [
            "spec{}":
                "a DrawingSpec; its `shape` and `output` paths are the command line's, and the library does not read them"
        ],
        "get_api_reference": [
            "category": "a topic, `mcp_tools` or `script`, or the name of a part of the OCCT API",
            "tool": "the name of a tool",
            "tool[]": "the name of a tool",
        ],
        "graph_ml": ["description": "text written into the exported graph"],
        "highlight_selection": [
            "label": "text shown beside the marker, 1 to 80 characters",
            "question": "text the viewport host shows with the highlight",
        ],
        "list_drawing_dimensions": [
            "kinds[]": "a kind of dimension, `linear`, `radius` and so on",
            "layers[]": "the name of a layer of the drawing",
        ],
        "list_drawing_entities": ["layers[]": "the name of a layer of the drawing"],
        "measure_distance": [
            "from": "a selectionId, or a reference to a face or an edge of a body such as `face[2]`",
            "to": "a selectionId, or a reference to a face or an edge of a body such as `face[2]`",
        ],
        "measure_drawing": [
            "a": "an entity of the drawing, `e12`; the other branch of the union is a point",
            "b": "an entity of the drawing, `e12`; the other branch of the union is a point",
        ],
        "mesh_curvature": ["options{}": pictureOptions],
        "mirror_or_pattern": ["params{}": "the numbers and vectors of the pattern, read by name"],
        "overlay_render": ["options{}": pictureOptions],
        "pick_surface_point": ["options{}": pictureOptions],
        "query_topology": [
            "filter{}": "what a face, edge or vertex is compared with: a type, an area, a length"
        ],
        "reconstruct_force_fit": [
            "surfaceType": "a surface type, `plane`, `cylinder`, `cone`, `sphere` or `torus`"
        ],
        "render_preview": [
            "options.background": "a colour, or `light`, `dark` or `transparent`",
            "options{}": pictureOptions,
        ],
        "segment_mesh_zones": ["options{}": pictureOptions],
        "select_topology": [
            "filter{}": "what a face, edge or vertex is compared with: a type, an area, a length"
        ],
        "set_appearance": ["name": "a display name"],
        "set_assembly_metadata": [
            "metadata{}": "the members it names, each text or a number, read by name",
            "metadata.title": "text stored in the file",
            "metadata.drawnBy": "text stored in the file",
            "metadata.material": "text stored in the file",
            "metadata.revision": "text stored in the file",
            "metadata.partNumber": "text stored in the file",
            "metadata.customAttrs{}": "text stored in the file",
        ],
        "signed_deviation_heatmap": ["options{}": pictureOptions],
        "zone_continuity_sweep": ["options{}": pictureOptions],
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

    /// What `leaf` of `tool` is listed as, nil when it is not listed.
    static func listedAs(_ tool: String, _ leaf: String) -> String? {
        if inputs[tool]?.contains(leaf) == true { return "an input path" }
        if outputs.contains(where: { $0.tool == tool && $0.property == leaf }) {
            return "an output path"
        }
        if companions[tool]?.contains(leaf) == true { return "part of an output path" }
        if identifierNames.contains(leaf) || identifiers[tool]?.contains(leaf) == true {
            return "an identifier"
        }
        if notPaths[tool]?[leaf] != nil { return "not a path" }
        return nil
    }

    /// `tool.leaf` of every string of `tools` that is not listed.
    static func unlisted(_ tools: [Tool]) -> [String] {
        tools.flatMap { tool in
            SchemaStrings.leaves(of: tool.inputSchema).keys
                .filter { listedAs(tool.name, $0) == nil }
                .map { "\(tool.name).\($0)" }
        }.sorted()
    }

    @Test("every string of every tool is listed: an input path, an output path, an identifier or no path")
    func everyStringIsListed() {
        // An input that names a file the tool writes goes through CallerOutput (and is a row of
        // `outputs` here); one that is only read is listed in `inputs`; an id is in `identifierNames`
        // or `identifiers`; anything else is in `notPaths` with the reason it is no file.
        #expect(Self.unlisted(catalogTools()) == [], "a string no test classifies")
    }

    // MARK: The walk sees what it is meant to see

    private func tool(_ name: String) throws -> Tool {
        try #require(catalogTools().first { $0.name == name })
    }

    /// `export_scene` with `members` added to its input.
    private func withInput(_ members: [String: Value]) throws -> Tool {
        let tool = try tool("export_scene")
        var schema = try #require(tool.inputSchema.objectValue)
        var properties = try #require(schema["properties"]?.objectValue)
        for (name, member) in members { properties[name] = member }
        schema["properties"] = .object(properties)
        return Tool(name: tool.name, description: tool.description, inputSchema: .object(schema))
    }

    /// An object that takes the members it names and no other.
    private func object(_ properties: [String: Value]) -> Value {
        .object([
            "type": "object", "properties": .object(properties),
            "additionalProperties": .bool(false),
        ])
    }

    private let string: Value = .object(["type": "string"])

    @Test("a string under a name nothing about a file is seen")
    func unusualName() throws {
        #expect(Self.unlisted([try withInput(["blob": string])]) == ["export_scene.blob"])
    }

    @Test("a string in an array of objects, an object or an array of arrays is seen")
    func nested() throws {
        let objects: Value = .object(["type": "array", "items": object(["where": string])])
        #expect(
            Self.unlisted([try withInput(["extras": objects])]) == ["export_scene.extras[].where"])
        let inner = object(["inner": object(["x": string])])
        #expect(
            Self.unlisted([try withInput(["extras": inner])]) == ["export_scene.extras.inner.x"])
        let arrays: Value = .object([
            "type": "array", "items": .object(["type": "array", "items": string]),
        ])
        #expect(Self.unlisted([try withInput(["extras": arrays])]) == ["export_scene.extras[][]"])
    }

    @Test("a string in a branch of a union is seen", arguments: ["anyOf", "oneOf", "allOf"])
    func inAUnion(union: String) throws {
        let branches: Value = .array([.object(["type": "number"]), object(["where": string])])
        let extras: Value = .object([union: branches])
        #expect(Self.unlisted([try withInput(["extras": extras])]) == ["export_scene.extras.where"])
    }

    @Test("a string behind a $ref, and in a $ref that refers to itself, is seen")
    func behindARef() throws {
        let node = object(["label": string, "next": .object(["$ref": "#/$defs/node"])])
        let tool = try withInput(["extras": .object(["$ref": "#/$defs/node"])])
        var schema = try #require(tool.inputSchema.objectValue)
        schema["$defs"] = .object(["node": node])
        let copy = Tool(
            name: tool.name, description: tool.description, inputSchema: .object(schema))
        #expect(Self.unlisted([copy]) == ["export_scene.extras.label"])
    }

    @Test("a string behind a $ref to a name that holds a slash or a tilde is seen (RFC 6901)")
    func behindAnEscapedRef() throws {
        let tool = try withInput(["extras": .object(["$ref": "#/$defs/a~1b~0c"])])
        var schema = try #require(tool.inputSchema.objectValue)
        schema["$defs"] = .object(["a/b~c": object(["label": string])])
        let copy = Tool(
            name: tool.name, description: tool.description, inputSchema: .object(schema))
        #expect(Self.unlisted([copy]) == ["export_scene.extras.label"])
    }

    @Test("a string that is the value of a member that is not named is seen")
    func unnamedMembers() throws {
        let byName: Value = .object(["type": "object", "additionalProperties": string])
        #expect(Self.unlisted([try withInput(["byName": byName])]) == ["export_scene.byName{}"])
        // A value the schema does not describe can be a string, and so can what an open object holds.
        let anything = try withInput(["anything": .object([:])])
        #expect(Self.unlisted([anything]) == ["export_scene.anything"])
        let open: Value = .object(["type": "object", "properties": .object([:])])
        #expect(Self.unlisted([try withInput(["open": open])]) == ["export_scene.open{}"])
        let bare: Value = .object(["type": "object"])
        #expect(Self.unlisted([try withInput(["bare": bare])]) == ["export_scene.bare{}"])
    }

    @Test("a string in an array that does not say what it holds is seen")
    func untypedArray() throws {
        let paths: Value = .object(["type": "array"])
        #expect(Self.unlisted([try withInput(["paths": paths])]) == ["export_scene.paths[]"])
    }

    @Test("a string is seen by each keyword that says what a member, an item or an other value is")
    func eachKeyword() throws {
        let number: Value = .object(["type": "number"])
        let pattern: Value = .object([
            "type": "object", "patternProperties": .object(["^x": string]),
            "additionalProperties": .bool(false),
        ])
        let prefix: Value = .object([
            "type": "array", "prefixItems": .array([string, number]), "items": .bool(false),
        ])
        let tuple: Value = .object(["type": "array", "items": .array([string, number])])
        let contains: Value = .object(["type": "array", "items": number, "contains": string])
        let additional: Value = .object([
            "type": "array", "items": .array([number]), "additionalItems": string,
        ])
        let unevaluatedItems: Value = .object([
            "type": "array", "prefixItems": .array([number]), "items": .bool(false),
            "unevaluatedItems": string,
        ])
        let unevaluated: Value = .object([
            "type": "object", "properties": .object([:]), "additionalProperties": .bool(false),
            "unevaluatedProperties": string,
        ])
        let dependent: Value = .object([
            "type": "object", "properties": .object([:]), "additionalProperties": .bool(false),
            "dependentSchemas": .object(["a": object(["where": string])]),
        ])
        let branches: Value = .object([
            "if": .object(["const": "x"]), "then": object(["yes": string]),
            "else": object(["no": string]),
        ])
        let members: [String: Value] = [
            "patternProperties": pattern, "prefixItems": prefix, "tupleItems": tuple,
            "contains": contains, "additionalItems": additional,
            "unevaluatedItems": unevaluatedItems, "unevaluatedProperties": unevaluated,
            "dependentSchemas": dependent, "branches": branches,
        ]
        #expect(
            Self.unlisted([try withInput(members)]) == [
                "export_scene.additionalItems[]", "export_scene.branches.no",
                "export_scene.branches.yes", "export_scene.contains[]",
                "export_scene.dependentSchemas.where", "export_scene.patternProperties{}",
                "export_scene.prefixItems[]", "export_scene.tupleItems[]",
                "export_scene.unevaluatedItems[]", "export_scene.unevaluatedProperties{}",
            ])
    }

    @Test("a string that may also be null is seen")
    func maybeNull() throws {
        let maybe: Value = .object(["type": .array(["string", "null"])])
        #expect(Self.unlisted([try withInput(["maybe": maybe])]) == ["export_scene.maybe"])
    }

    @Test("an enum, a constant, a number and an object that takes no other member are not strings")
    func notStrings() throws {
        let fixed: [String: Value] = [
            "mode": .object(["type": "string", "enum": .array(["a", "b"])]),
            "always": .object(["const": "x"]),
            "count": .object(["type": "integer"]),
            "when": .object(["type": "string", "format": "date-time"]),
            "shut": object([:]),
        ]
        #expect(Self.unlisted([try withInput(fixed)]) == [])
    }

    @Test("a tool that is not in the catalog is walked all the same")
    func madeUpTool() {
        let made = Tool(
            name: "made_up", description: "", inputSchema: object(["target": string]))
        #expect(Self.unlisted([made]) == ["made_up.target"])
    }

    @Test("the walk reads the strings of the real catalog at every depth")
    func readsTheCatalog() {
        let seen = Set(
            catalogTools().flatMap { tool in
                SchemaStrings.leaves(of: tool.inputSchema).keys.map { "\(tool.name).\($0)" }
            })
        // One of each way a string can sit in a schema.
        let expected: Set<String> = [
            "export_scene.outputPath",  // a member of the input
            "export_scene.bodyIds[]",  // an item of an array
            "render_preview.options.background",  // a member of an object
            "set_assembly_metadata.metadata.title",
            "set_assembly_metadata.metadata.customAttrs{}",  // the value of any member
            "add_dimension.anchors{}",
            "render_preview.options{}",  // what an open object holds
            "measure_drawing.a",  // a branch of a union
            "get_api_reference.tool[]",  // an array in a branch of a union
        ]
        #expect(expected.subtracting(seen) == [], "the walk did not find these")
    }

    @Test("every string listed here is one that a tool has, listed once, and the rest has a reason")
    func listedStringsExist() {
        let leaves = Dictionary(
            uniqueKeysWithValues: catalogTools().map {
                ($0.name, Set(SchemaStrings.leaves(of: $0.inputSchema).keys))
            })
        var listed: [String] = []
        let tables: [(String, [String: Set<String>])] = [
            ("inputs", Self.inputs), ("identifiers", Self.identifiers),
            ("companions", Self.companions),
            ("notPaths", Self.notPaths.mapValues { Set($0.keys) }),
            (
                "outputs",
                Dictionary(grouping: Self.outputs, by: \.tool).mapValues { Set($0.map(\.property)) }
            ),
        ]
        for (table, rows) in tables {
            for (tool, properties) in rows {
                for property in properties {
                    #expect(
                        leaves[tool]?.contains(property) == true,
                        "\(table): \(tool) has no string \(property)")
                    listed.append("\(tool).\(property)")
                }
            }
        }
        #expect(
            Dictionary(grouping: listed, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
                == [], "a string is listed as more than one thing")
        for name in Self.identifierNames {
            #expect(
                leaves.values.contains { $0.contains(name) },
                "identifierNames: no tool has \(name)")
        }
        for (tool, names) in Self.identifiers {
            #expect(
                names.isDisjoint(with: Self.identifierNames),
                "identifiers: \(tool) repeats a name of identifierNames")
        }
        for (tool, rows) in Self.notPaths {
            for (leaf, reason) in rows {
                #expect(
                    !reason.trimmingCharacters(in: .whitespaces).isEmpty,
                    "\(tool).\(leaf) has no reason")
            }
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
