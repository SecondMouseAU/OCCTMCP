// OCCTMCPCore: server factory + tool registration for the OCCTMCP MCP
// server. Tools are registered against a single Server instance via the
// MCP SDK's withMethodHandler API.
//
// The Swift port grows tool by tool, mirroring the existing Node
// implementation under src/. Once the Swift side reaches feature parity
// the Node code under src/ can be retired.

import Foundation
import MCP
import OCCTSwiftViewport

public enum OCCTMCPVersion {
    public static let serverName = "occtmcp"
    /// Keep in step with the release tag: clients report this string, and a
    /// stale value makes version triage ambiguous (noted in #75).
    public static let serverVersion = "1.41.0"
}

/// Shared by the three tools that share DeviationTools' signed-distance engine
/// (#72), so the LLM reads one consistent account of what the sign means.
let signModeDescription = """
    How each sample picks WHICH reference triangle it corresponds to. This steers \
    the SIGNED figures only (signedMean/signedMin/signedMax, per-section sweeps, \
    histogram buckets, heatmap colours). The unsigned ones (max/rms/mean/p95/\
    worstPoint/symmetricHausdorff/maxAbs/withinTolerance) always measure to the \
    NEAREST reference surface and mean the same in every mode. \
    "robust" (default) rejects reference triangles whose outward normal opposes the \
    sample's own before the nearest survivor wins. That matters against an OPEN, \
    thin-walled reference (a raw scan / STL skin): a candidate flank sitting 4.5mm \
    inside a 2mm wall is only 2.5mm from the wall's INNER surface, so under \
    "nearest" that surface wins on proximity and reports +2.5 proud when the truth \
    is −4.5 shy: inverted sign, with nothing tying to flag it. So against such a \
    reference expect max/mean to report 2.5 while signedMin reports −4.5: both are \
    true, they measure to different surfaces, and the gap between them is itself \
    the tell that the reference is thin-walled. Samples with no compatible surface \
    in reach are reported ambiguous and excluded from the signed figures rather \
    than guessed; if EVERY sample is (ambiguousFraction ≈ 1.0) the signed figures \
    come back null: do not read that as zero bias, it means the sign channel is \
    unavailable and the reference's winding is likely inverted relative to the \
    sampled body. "nearest" takes the nearest triangle whatever it is: the \
    pre-1.17 behaviour, correct only against a watertight / single-surface reference.
    """

/// A tool supplied by an embedding host, served beside the built-in tools.
///
/// Pass these to `makeOCCTMCPServer(extraTools:)`. Name collisions are resolved
/// deterministically: an extra tool with the same name as a built-in replaces
/// it (the built-in is dropped from `ListTools` and never dispatched), and if
/// several extras share a name the last one in the array wins.
public struct ExtraTool: Sendable {
    /// Handler signature: the call's arguments in, a result out.
    ///
    /// A thrown error is reported to the client as an error result rather than failing the server.
    public typealias Handler = @Sendable ([String: Value]) async throws -> CallTool.Result

    public let tool: Tool
    public let handler: Handler

    public init(tool: Tool, handler: @escaping Handler) {
        self.tool = tool
        self.handler = handler
    }
}

/// Build a fully-configured MCP server with every OCCTMCP tool registered.
///
/// Caller is responsible for `start(transport:)` and `waitUntilCompleted()`.
///
/// `extraTools` are listed after the built-ins and take precedence over a
/// built-in of the same name; see `ExtraTool`.
///
/// `outputDirectory` is where this server reads and writes its scene (manifest, body files,
/// sidecars). `nil` keeps the usual resolution: `OCCTMCP_OUTPUT_DIR`, then iCloud Drive, then
/// `~/.occtswift-scripts/output`. Two servers built with different directories can run in one
/// process; each sees only its own scene and keeps its own selection, zone and history state.
///
/// `manifestWriteObserver` sees every manifest write with the name of the tool that made it, and
/// `toolCallObserver` sees each call start and finish; see `HostObservers.swift`. Neither changes
/// behaviour when `nil`.
///
/// `bodyShapeProvider` lets the host hand a tool the shape it already holds for a body, so a pick
/// the host made and the entity a tool reads are the same one; `nil` from it, or no provider,
/// reads the body's file by its manifest `format`. See `BodyLoader.swift`.
///
/// `scriptStagePromoter` takes over `execute_script`'s last step: the script writes into a stage
/// directory outside the scene, and the promoter, not OCCTMCP, puts what it wrote into the scene.
/// `nil` keeps the built-in promotion, which replaces the scene with the run's output.
public func makeOCCTMCPServer(
    extraTools: [ExtraTool] = [],
    outputDirectory: URL? = nil,
    manifestWriteObserver: ManifestWriteObserver? = nil,
    toolCallObserver: ToolCallObserver? = nil,
    bodyShapeProvider: BodyShapeProvider? = nil,
    scriptStagePromoter: ScriptStagePromoter? = nil
) async -> Server {
    let server = Server(
        name: OCCTMCPVersion.serverName,
        version: OCCTMCPVersion.serverVersion,
        capabilities: .init(
            tools: .init(listChanged: false)
        )
    )
    await registerTools(
        on: server, extraTools: extraTools, outputDirectory: outputDirectory,
        manifestWriteObserver: manifestWriteObserver, toolCallObserver: toolCallObserver,
        bodyShapeProvider: bodyShapeProvider, scriptStagePromoter: scriptStagePromoter)
    return server
}

func registerTools(
    on server: Server, extraTools: [ExtraTool] = [], outputDirectory: URL? = nil,
    manifestWriteObserver: ManifestWriteObserver? = nil,
    toolCallObserver: ToolCallObserver? = nil,
    bodyShapeProvider: BodyShapeProvider? = nil,
    scriptStagePromoter: ScriptStagePromoter? = nil
) async {
    let pump = toolCallObserver.map { ToolCallEventPump(observer: $0) }
    let tools = catalogTools(extraTools: extraTools)

    await server.withMethodHandler(ListTools.self) { _ in
        return .init(tools: tools)
    }

    // `[weak server]`: the server owns this handler, so a strong capture would keep every server,
    // with its observers and `ExtraTool` state, alive for the life of the process.
    await server.withMethodHandler(CallTool.self) { [weak server] params in
        let arguments = params.arguments ?? [:]
        let callID = UUID()
        pump?.emit(params.name, arguments, .started, id: callID)
        let reporter = progressReporter(for: params._meta?.progressToken, on: server)
        let result = await OCCTMCPPaths.withOutputDirectory(outputDirectory) {
            await OCCTMCPContext.$manifestWriteObserver.withValue(manifestWriteObserver) {
                await OCCTMCPContext.$bodyShapeProvider.withValue(bodyShapeProvider) {
                    await OCCTMCPContext.$scriptStagePromoter.withValue(scriptStagePromoter) {
                        await OCCTMCPContext.$progressReporter.withValue(reporter) {
                            await OCCTMCPContext.$currentTool.withValue(params.name) {
                                await dispatch(
                                    callName: params.name, arguments: arguments,
                                    extraTools: extraTools)
                            }
                        }
                    }
                }
            }
        }
        pump?.emit(params.name, arguments, .finished(isError: result.isError ?? false), id: callID)
        // The client cancelled this request and is no longer waiting: the MCP spec says a cancelled
        // request gets no response, and the SDK sends none for a thrown `CancellationError`.
        try Task.checkCancellation()
        return result
    }
}

/// A reporter that sends `notifications/progress` for `token`, or nil when the client sent none.
///
/// Holds the server weakly: the server owns the handler that calls this.
private func progressReporter(for token: ProgressToken?, on server: Server?) -> ProgressReporter? {
    guard let token else { return nil }
    return { [weak server] progress, total, message in
        guard let server else { return }
        let notification = ProgressNotification.message(
            .init(progressToken: token, progress: progress, total: total, message: message))
        try? await server.notify(notification)
    }
}

/// Last-wins view of `extraTools` by name, in order of each name's final occurrence.
private func resolvedExtras(_ extraTools: [ExtraTool]) -> [ExtraTool] {
    var lastIndex: [String: Int] = [:]
    for (i, extra) in extraTools.enumerated() { lastIndex[extra.tool.name] = i }
    return extraTools.enumerated().filter { lastIndex[$0.element.tool.name] == $0.offset }
        .map(\.element)
}

func catalogTools(extraTools: [ExtraTool] = []) -> [Tool] {
    guard !extraTools.isEmpty else { return builtinCatalogTools() }
    let extras = resolvedExtras(extraTools)
    let overridden = Set(extras.map { $0.tool.name })
    return builtinCatalogTools().filter { !overridden.contains($0.name) } + extras.map(\.tool)
}

private func builtinCatalogTools() -> [Tool] {
    return DrawingReadTools.addingReadSettings(to: listedBuiltinTools())
}

private func listedBuiltinTools() -> [Tool] {
    return [
        Tool(
            name: "get_scene",
            description:
                "Read the current scene manifest (bodies, colors, materials). The answer then lists the output directory's contents, which are not the scene: only the manifest is, and a host's own replace can leave an earlier scene's files in the directory (a second line names the files the manifest does not). The scene has no unit of its own. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "get_script",
            description:
                "Return the source of the most recent Swift CAD script executed in this session.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "export_model",
            description:
                "List exported model files (BREP, STEP, STL, OBJ, IGES, glTF, JSON) from the current output directory.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "validate_geometry",
            description:
                "Per-body topology validation. Wraps GraphIO + BRepGraph.validate() in-process.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Specific body to validate. If omitted, validates every body except raw stl/obj mesh shells, each read by its manifest `format`; a body that cannot be read gets an `error` entry."
                        ),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "recognize_features",
            description: "Detect pockets and holes via OCCTSwift's AAG heuristics.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "kinds": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array([.string("pocket"), .string("hole")]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "analyze_clearance",
            description:
                "Pairwise interference / minimum-clearance check between 2+ bodies. Each pair gets minDistance + (optionally) up to 16 contacts. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyIds": .object([
                        "type": .string("array"),
                        "minItems": .int(2),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "computeContacts": .object(["type": .string("boolean")]),
                ]),
                "required": .array([.string("bodyIds")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "graph_validate",
            description:
                "Raw-path topology validation. Pass an absolute BREP path; use validate_geometry for the scene-aware version.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")])
                ]),
                "required": .array([.string("brep_path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "graph_compact",
            description:
                "Compact a BREP's topology graph (drops unreferenced nodes); writes the rebuilt shape to output_path.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")]),
                    "output_path": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("brep_path"), .string("output_path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "graph_dedup",
            description:
                "Deduplicate shared surface/curve geometry in a BREP's topology graph; writes the rebuilt shape to output_path.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")]),
                    "output_path": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("brep_path"), .string("output_path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "graph_ml",
            description:
                "Export a BREP's topology graph as ML-friendly JSON. Pass an absolute BREP path and optionally a description. Wraps ScriptHarness BREPGraphJSONExporter, augmented with a `faceAdjacency` block ({face1,face2,convexity,sharedEdgeCount}): the convexity-attributed gAAG edge attribute, face indices in shape.faces() order. Each nodes.edges[] entry also carries `convexity` (convex, concave, smooth or unknown) and `dihedralAngle` (interior angle in radians, absent when unknown, which is an edge not between exactly two faces such as an open shell's boundary); meta.schemaVersion is 1.1.0.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")]),
                    "description": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("brep_path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "graph_select",
            description:
                "Local B-rep graph adjacency / selection query (no full-graph dump). query=face-neighbors needs `face` (returns adjacent faces + convexity + shared-edge count); edge-faces needs `edge`; vertex-edges needs `vertex`; face-adjacency returns the full attributed face-adjacency graph (gAAG); edges-class needs `class` (boundary|non-manifold|seam|degenerate). Face indices follow shape.faces() order (the face[N] scheme query_topology emits), including on compounds where two solids share a face (occurrences merge, shared-edge counts add); edge/vertex indices are BRepGraph indices. For the same adjacency on a scene body, use query_topology with includeNeighbors.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")]),
                    "query": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("face-neighbors"), .string("edge-faces"),
                            .string("vertex-edges"), .string("face-adjacency"),
                            .string("edges-class"),
                        ]),
                    ]),
                    "face": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "edge": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "vertex": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "class": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("boundary"), .string("non-manifold"), .string("seam"),
                            .string("degenerate"),
                        ]),
                    ]),
                ]),
                "required": .array([.string("brep_path"), .string("query")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "feature_recognize",
            description:
                "Detect pockets and holes via AAG heuristics. Pass an absolute BREP path; recognize_features is the scene-aware variant.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "brep_path": .object(["type": .string("string")])
                ]),
                "required": .array([.string("brep_path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "read_drawing",
            description:
                "Read a 2D engineering drawing (ASCII DXF, DWG or JWW) as a drawing, not a picture, and summarise it: entity counts by type and by layer, the drawing's units (the DXF $INSUNITS code, its name and millimetres per unit), its extents (declared in the header and computed from the entities), the source record (file name, byte count, SHA-256, format, the format's own version, reader and reader versions), the read options, and what the reader skipped (entity records it does not model, such as SOLID, by type and layer) with warnings (a block the file does not define, paper space, entities a DWG could not read, no units). Block references (INSERT) are expanded into the entities unless `expandBlocks` is false, and `skipPaperSpace` leaves paper space out. A JWW is read at full size and declares no units: `layerGroupScales` says the scale applied to each layer group that holds a top-level element (already multiplied out, so lengths are real ones), its layers are named `<group>-<layer>` in hexadecimal (`0-E`), and `rebuiltDimensions` counts the dimensions rebuilt from loose lines and text (each marked `rebuilt` in the dimension records). What a JWW or a DWG read leaves out (dimensions inside blocks, a DWG's insert attributes) is in docs/reference/drawing-read.md, under \"What is read, and what is not\". Start here: the SHA-256 and the options identify what every entity id (e<index>) refers to. Read-only; touches no scene body. Returns numbers and names, never an image.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Absolute path of the drawing file (a leading ~ is expanded): an ASCII DXF, a DWG or a JWW, told from its bytes."
                        ),
                    ])
                ]),
                "required": .array([.string("inputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "list_drawing_entities",
            description:
                "List the entities of a 2D drawing (ASCII DXF, DWG or JWW) with identity, geometry and layer, filtered by type, layer or a rectangle on the sheet. Each entity has an id (e<index>, stable for the same file bytes and read options; see read_drawing's sha256), its DXF `handle` (absent when the file has none; it survives an edit that moves entities, which the id does not; entities expanded from one block share the block's handles, and `via` tells them apart), a `locator` (section and position), `via` and `blocks` when it came out of a block expansion, type, layer, colour, bounds and its geometry as numbers in drawing units: line start/end/length; circle center/radius; arc center/radius/angles/start/end/length; ellipse center/majorAxis/ratio/params; polyline vertices/bulges/closed/length; spline degree/closed/periodic/rational and, as stored in the file, controlPoints/knots/weights/fitPoints; hatch patternName/solid/boundaryPaths (each with external and polyline vertices or a chain of line, arc, ellipse and spline edges); leader vertices/arrowhead/splinePath/annotationHandle/styleName; text at/height/text; point at; dimension (the same record list_drawing_dimensions returns). `rect` is [xmin, ymin, xmax, ymax] in drawing units; rectMode `intersects` (default) keeps entities whose bounds overlap it, `within` keeps those wholly inside. Arc and bulge bounds are tight; a spline's bounds follow the curve; a hatch's are its boundary paths' and a leader's its vertices'; an elliptical arc takes its whole ellipse's bounds; text is its insertion point. Paged: `limit` (default 200, max 5000) and `offset`; `total` counts matches before paging. Read-only.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Absolute path of the drawing file (a leading ~ is expanded): an ASCII DXF, a DWG or a JWW, told from its bytes."
                        ),
                    ]),
                    "types": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array(DrawingEntities.typeNames.map { .string($0) }),
                        ]),
                    ]),
                    "layers": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "rect": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "minItems": .int(4),
                        "maxItems": .int(4),
                        "description": .string(
                            "[xmin, ymin, xmax, ymax] on the sheet, in drawing units."),
                    ]),
                    "rectMode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("intersects"), .string("within")]),
                    ]),
                    "limit": .object([
                        "type": .string("integer"), "minimum": .int(1), "maximum": .int(5000),
                    ]),
                    "offset": .object(["type": .string("integer"), "minimum": .int(0)]),
                ]),
                "required": .array([.string("inputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "list_drawing_dimensions",
            description:
                "List every DIMENSION in a 2D drawing (ASCII DXF, DWG or JWW): id (e<index>, as in list_drawing_entities) and its DXF handle and locator, kind (linear, aligned, angular, diameter, radius, angular3Point, ordinate), the stored value in drawing units and in millimetres when the drawing declares its units (absent when the file omits it or stores zero or a negative number, which some writers use for none), `valueFromPoints` (the measurement the dimension's own geometry gives, for linear dimensions along their rotation, and for aligned, radius and diameter ones: a check on the stored value, and the value when the file has none), `rotationDeg`, `obliqueAngleDeg`, `styleName`, the user's text override (absent when the dimension shows its own value, including a text of exactly `<>`), the text position, `rebuilt` (true for a dimension a JWW kept as loose pieces and the reader rebuilt; absent for one the file stores), the definition points (each with its DXF group code, and its role where documented: a linear or aligned dimension's dimension-line point and two extension-line origins, a radius or diameter's two ends), layer and colour. Angular values are returned as stored: DXF does not declare their unit. Filter by `layers` or `kinds`; paged by `limit` (default 500) and `offset`. Read-only; returns numbers, not a rendering.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Absolute path of the drawing file (a leading ~ is expanded): an ASCII DXF, a DWG or a JWW, told from its bytes."
                        ),
                    ]),
                    "layers": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "kinds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "limit": .object([
                        "type": .string("integer"), "minimum": .int(1), "maximum": .int(5000),
                    ]),
                    "offset": .object(["type": .string("integer"), "minimum": .int(0)]),
                ]),
                "required": .array([.string("inputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "measure_drawing",
            description:
                "Measure on a 2D drawing (ASCII DXF, DWG or JWW) between named entities or points, in drawing units and in millimetres. `measure: distance` takes `a` and `b`, each an entity id (e<index> from list_drawing_entities) or a point [x, y(, z)], and returns the exact minimum distance with the nearest point on each end (OCCT extrema over edges built from the entities, so a slot width is the true gap between two lines or arcs; a spline is an exact NURBS edge when its control data defines a curve, and chords within a stated tolerance otherwise, which the result's notes say; a leader is measured along its vertices, which is not exact for a spline leader; text, dimension and hatch entities have no single edge, use their points). `measure: angle` takes two line entities `a` and `b`, or a `vertex` point with points `a` and `b`, and returns degrees (0 to 180, between the drawn directions) and the acute angle between the lines. `measure: radius` takes a circle or arc entity `a` and returns the radius and diameter. Millimetres come from the drawing's declared units; a unitless drawing gives none unless `mmPerUnit` is passed. In a JWW whose layer groups are at different scales a distance between entities of different groups is not the sheet distance, and every distance in such a drawing carries a note that says so. Read-only.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Absolute path of the drawing file (a leading ~ is expanded): an ASCII DXF, a DWG or a JWW, told from its bytes."
                        ),
                    ]),
                    "measure": .object([
                        "type": .string("string"),
                        "enum": .array([.string("distance"), .string("angle"), .string("radius")]),
                    ]),
                    "a": .object([
                        "oneOf": .array([
                            .object(["type": .string("string")]),
                            .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("number")]),
                            ]),
                        ]),
                        "description": .string(
                            "An entity id such as \"e12\", or a point [x, y] or [x, y, z]."),
                    ]),
                    "b": .object([
                        "oneOf": .array([
                            .object(["type": .string("string")]),
                            .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("number")]),
                            ]),
                        ]),
                        "description": .string(
                            "An entity id such as \"e12\", or a point [x, y] or [x, y, z]."),
                    ]),
                    "vertex": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "description": .string(
                            "For `angle` between points: the apex, as [x, y] or [x, y, z]."),
                    ]),
                    "mmPerUnit": .object([
                        "type": .string("number"),
                        "exclusiveMinimum": .int(0),
                        "description": .string(
                            "Millimetres per drawing unit, overriding the drawing's declared units."
                        ),
                    ]),
                ]),
                "required": .array([.string("inputPath"), .string("measure"), .string("a")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "get_api_reference",
            description:
                "Returns a catalog of every MCP tool this server exposes (category=mcp_tools), or the script API an execute_script author writes against (category=script: ScriptContext, add, emit, the colours and what a run does to the scene), or a pointer to OCCTSwift docs for the OCCT API categories. Use mcp_tools for LLM auto-discovery and script before writing execute_script code. The whole mcp_tools catalog is about 100 KB, so for one tool's schema pass tool (a name or a list of names), or family (a group of tools), which answers only those.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "category": .object([
                        "type": .string("string"),
                        "description": .string(
                            "'mcp_tools' for the live tool catalog; 'script' for the execute_script script API (ScriptContext and what the harness provides); any other value returns a pointer to the OCCTSwift sources / docs."
                        ),
                    ]),
                    "tool": .object([
                        "oneOf": .array([
                            .object(["type": .string("string")]),
                            .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                            ]),
                        ]),
                        "description": .string(
                            "With category 'mcp_tools' (the default): a tool name, or an array of names, to answer only those tools, each with its description and input schema. An unknown name is an error that lists the valid ones. Not combined with `family`."
                        ),
                    ]),
                    "family": .object([
                        "type": .string("string"),
                        "enum": .array(ToolFamilies.names.map { .string($0) }),
                        "description": .string(
                            "With category 'mcp_tools' (the default): a tool family, named as its page in docs/reference/ is, to answer only that family's tools. Not combined with `tool`."
                        ),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "apply_feature",
            description:
                "Apply a single feature spec to a scene body via OCCTSwift's FeatureReconstructor. `feature.kind` is one of hole, fillet, chamfer, extrude, revolve, thread or boolean. A feature that cannot be applied is an error and the body is unchanged. Without outputBodyId, replaces in place; with outputBodyId, adds a new body. Brep bodies only (a body of another manifest format is refused).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "feature": .object([
                        "type": .string("object"),
                        "description": .string(
                            "FeatureSpec object with a 'kind' discriminator. See OCCTSwift/Sources/OCCTSwift/FeatureReconstructor.swift for the schema."
                        ),
                    ]),
                    "outputBodyId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId"), .string("feature")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "inspect_assembly",
            description:
                "Walk an XCAF assembly hierarchy. Pass either a scene bodyId or an inputPath (both together are refused): the file's extension decides the answer either way, and a bodyId reads that body's own file. A STEP (.step, .stp) or XBF (.xbf) file gives the full tree, so a STEP assembly body gives the whole tree, which can be large (pass depth to cut it); a .brep file carries no XCAF metadata and gives a single-node answer; any other extension is an error. import_file writes BREP bodies, so to see an imported assembly's tree pass the original STEP file as inputPath.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "inputPath": .object(["type": .string("string")]),
                    "depth": .object(["type": .string("integer"), "minimum": .int(0)]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "generate_drawing",
            description:
                "Render a multi-view ISO 128-30 DXF technical drawing. Pass `bodyId` for a single-part drawing (sections / dimensions honoured), or `bodyIds` (2+) for a general-arrangement / assembly sheet: shared views with a parts list and a numbered balloon per body. Pass a DrawingSpec object (sheet, title, views, sections, dimensions, ...).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string("Single body: standard part drawing."),
                    ]),
                    "bodyIds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string(
                            "Two or more bodies: general-arrangement assembly sheet with a parts list. Takes precedence over `bodyId`."
                        ),
                    ]),
                    "outputPath": .object(["type": .string("string")]),
                    "spec": .object([
                        "type": .string("object"),
                        "description": .string(
                            "DrawingSpec object: { sheet, title?, views, sections?, dimensions?, ... }. See OCCTSwiftScripts/Sources/DrawingComposer/Spec.swift. For a general-arrangement sheet, per-view sections/dimensions are not applied."
                        ),
                    ]),
                ]),
                "required": .array([.string("outputPath"), .string("spec")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "execute_script",
            description:
                "Compile and run an arbitrary Swift CAD script via a cached SPM workspace. The script must import OCCTSwift and ScriptHarness, accumulate geometry on a ScriptContext, and call ctx.emit(). The script writes into a private stage directory, never the scene: when it succeeds its output replaces the scene, and a script that fails, calls ctx.fail(), or never calls ctx.emit() leaves the scene as it was. Cold start ~60s on first call (full SPM build of OCCTSwift); subsequent calls ~1-2s incremental.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "code": .object([
                        "type": .string("string"),
                        "description": .string("Complete Swift source for main.swift."),
                    ]),
                    "description": .object([
                        "type": .string("string"),
                        "description": .string("Short description of what this script creates."),
                    ]),
                ]),
                "required": .array([.string("code")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "set_assembly_metadata",
            description:
                "Write XCAF document- or component-level metadata onto an OCAF document and save as binary .xbf. Mirrors occtkit set-metadata.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object([
                        "type": .string("string"), "description": .string("STEP / XBF input."),
                    ]),
                    "outputPath": .object([
                        "type": .string("string"), "description": .string("Output .xbf path."),
                    ]),
                    "scope": .object([
                        "type": .string("string"),
                        "enum": .array([.string("document"), .string("component")]),
                    ]),
                    "componentId": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "metadata": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "title": .object(["type": .string("string")]),
                            "drawnBy": .object(["type": .string("string")]),
                            "material": .object(["type": .string("string")]),
                            "weight": .object(["type": .string("number")]),
                            "revision": .object(["type": .string("string")]),
                            "partNumber": .object(["type": .string("string")]),
                            "customAttrs": .object([
                                "type": .string("object"),
                                "additionalProperties": .object(["type": .string("string")]),
                            ]),
                        ]),
                    ]),
                ]),
                "required": .array([
                    .string("inputPath"), .string("outputPath"), .string("metadata"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "check_thickness",
            description:
                "Wall-thickness analysis (sheet metal / casting / 3D-printing). UV-grid sample each face + cast inward ray to opposite wall. Reports min/max/mean and flags samples below minAcceptable. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "minAcceptable": .object(["type": .string("number")]),
                    "samplingDensity": .object([
                        "type": .string("string"),
                        "enum": .array([.string("coarse"), .string("medium"), .string("fine")]),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "render_preview",
            description:
                "Headless Metal render of the current scene (or a subset) to PNG. Uses OCCTSwiftViewport's OffscreenRenderer + OCCTSwiftTools' Shape→ViewportBody bridge. Mesh-scale bodies (imported STL/OBJ scans; >10k edges) render via a linear tessellation path: edge overlays kept up to 100k edges (bulk wireframe), surface-only beyond, so large scans return in seconds instead of hanging.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "outputPath": .object(["type": .string("string")]),
                    "bodyIds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "camera": .object([
                                "type": .string("string"),
                                "enum": .array([
                                    .string("iso"), .string("front"), .string("back"),
                                    .string("top"), .string("bottom"), .string("left"),
                                    .string("right"),
                                ]),
                            ]),
                            "cameraPosition": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("number")]),
                                "minItems": .int(3), "maxItems": .int(3),
                            ]),
                            "cameraTarget": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("number")]),
                                "minItems": .int(3), "maxItems": .int(3),
                            ]),
                            "cameraUp": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("number")]),
                                "minItems": .int(3), "maxItems": .int(3),
                            ]),
                            "width": .object([
                                "type": .string("integer"), "minimum": .int(1),
                                "maximum": .int(RenderPreviewTool.maxImageSide),
                            ]),
                            "height": .object([
                                "type": .string("integer"), "minimum": .int(1),
                                "maximum": .int(RenderPreviewTool.maxImageSide),
                            ]),
                            "displayMode": .object([
                                "type": .string("string"),
                                "enum": .array([
                                    .string("wireframe"), .string("shaded"),
                                    .string("shadedWithEdges"), .string("flat"),
                                    .string("xray"), .string("rendered"),
                                ]),
                            ]),
                            "background": .object([
                                "type": .string("string"),
                                "description": .string(
                                    "'light' | 'dark' | 'transparent' | '#rrggbb' / '#rrggbbaa'"),
                            ]),
                            "renderAnnotations": .object([
                                "type": .string("boolean"),
                                "description": .string(
                                    "Overlay sidecar annotations (Trihedron / WorkPlane / Axis / BoundingBox / DiffMarker). Default true."
                                ),
                            ]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("outputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "pick_surface_point",
            description:
                "Cast a ray through pixel (screenX, screenY) of a render_preview-framed view and return the nearest world-space surface point [x,y,z] on a body, plus the bodyId and a selectionId. Pass the SAME options (camera / width / height) you rendered the preview with so the pixel maps to the same ray. The returned selectionId is a valid add_dimension anchor, so you can pick two points and dimension between them: measure to an arbitrary point on a face, not just a topology centroid.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "screenX": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Pixel X (top-left origin) in the options.width×height image."),
                    ]),
                    "screenY": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Pixel Y (top-left origin) in the options.width×height image."),
                    ]),
                    "id": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Optional explicit selectionId for the picked point."),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Camera / framing: same shape as render_preview.options (camera, cameraPosition/Target/Up, width, height)."
                        ),
                    ]),
                ]),
                "required": .array([.string("screenX"), .string("screenY")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "remap_selection",
            description:
                "Remap selectionIds across a scene mutation using a position-matching heuristic (closest-centroid within a body-bbox-relative tolerance). Returns each input mapped to zero or more new selectionIds plus a `fate` ('preserved' | 'approximate' | 'lost'). High-confidence for transforms / in-place edits; approximate for fillets / chamfers / boolean splits.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "selectionIds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "toleranceMmFraction": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Fraction of body bbox diagonal to use as the match tolerance. Default 0.01."
                        ),
                    ]),
                ]),
                "required": .array([.string("selectionIds")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "find_correspondences",
            description:
                "Map selectionIds from a source body onto a target body that's a known transform of the source (typically a mirror_or_pattern output). Returns each source id mapped to one target selectionId (or null) with confidenceMm + fate ('matched' | 'lost'). `transform` is optional: when omitted, falls back to provenance metadata recorded by mirror_or_pattern, then to bbox-translation inference. Use this for cross-body workflows; remap_selection is for the within-body case.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sourceSelectionIds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                    "targetBodyId": .object(["type": .string("string")]),
                    "transform": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Optional. Transform applied to source anchors before nearest-neighbour search. Exactly one of `translate` / `mirror` / `rotate` / `compound` per object. `compound.steps` is an array of nested transform objects applied in order."
                        ),
                        "properties": .object([
                            "kind": .object([
                                "type": .string("string"),
                                "enum": .array([
                                    .string("translate"), .string("mirror"),
                                    .string("rotate"), .string("compound"),
                                ]),
                            ]),
                            "offset": .object([
                                "type": .string("array"),
                                "description": .string("translate: [dx, dy, dz]"),
                                "items": .object(["type": .string("number")]),
                            ]),
                            "planeOrigin": .object([
                                "type": .string("array"),
                                "description": .string("mirror: a point on the mirror plane"),
                                "items": .object(["type": .string("number")]),
                            ]),
                            "planeNormal": .object([
                                "type": .string("array"),
                                "description": .string(
                                    "mirror: plane normal (any length, normalized internally)"),
                                "items": .object(["type": .string("number")]),
                            ]),
                            "axisOrigin": .object([
                                "type": .string("array"),
                                "description": .string("rotate: a point on the rotation axis"),
                                "items": .object(["type": .string("number")]),
                            ]),
                            "axisDirection": .object([
                                "type": .string("array"),
                                "description": .string("rotate: axis direction (any length)"),
                                "items": .object(["type": .string("number")]),
                            ]),
                            "angleDeg": .object([
                                "type": .string("number"),
                                "description": .string(
                                    "rotate: angle in degrees, right-hand rule about axisDirection"),
                            ]),
                            "steps": .object([
                                "type": .string("array"),
                                "description": .string(
                                    "compound: array of transform objects applied in order"),
                                "items": .object(["type": .string("object")]),
                            ]),
                        ]),
                        "required": .array([.string("kind")]),
                    ]),
                    "toleranceMmFraction": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Fraction of target bbox diagonal to use as the match tolerance. Default 0.01."
                        ),
                    ]),
                ]),
                "required": .array([.string("sourceSelectionIds"), .string("targetBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "add_dimension",
            description:
                "Compute a linear / angular / radial dimension from selectionIds, persist to <output_dir>/annotations.json. render_preview overlays it. linear needs anchors.from + anchors.to; angular needs anchors.armA + anchors.apex + anchors.armB; radial needs anchors.circularEdge.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([.string("linear"), .string("angular"), .string("radial")]),
                    ]),
                    "anchors": .object([
                        "type": .string("object"),
                        "additionalProperties": .object(["type": .string("string")]),
                    ]),
                    "label": .object(["type": .string("string")]),
                    "showDiameter": .object(["type": .string("boolean")]),
                    "id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("kind"), .string("anchors")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "add_scene_primitive",
            description:
                "Add a Trihedron / WorkPlane / Axis / PointCloud annotation to <output_dir>/annotations.json. render_preview overlays it. params shape mirrors the OCCTSwiftAIS init: trihedron {origin,axisLength}; workPlane {origin,normal,size,color:[r,g,b,a]}; axis {from,to,color:[r,g,b],radius}; pointCloud {points,colors?,pointRadius}.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("trihedron"), .string("workPlane"), .string("axis"),
                            .string("pointCloud"),
                        ]),
                    ]),
                    "params": .object([
                        "type": .string("object")
                    ]),
                    "id": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("kind"), .string("params")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "remove_scene_annotation",
            description:
                "Remove a dimension or scene primitive from <output_dir>/annotations.json by id. Returns whether the id was found.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object(["type": .string("string")])
                ]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "show_bounding_box",
            description:
                "Compute a body's axis-aligned bounding box and register it as a `boundingBox` scene primitive. Returns min/max/extent/center inline so the LLM can reason about the body's footprint without a separate compute_metrics call. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "primitiveId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "diff_overlay",
            description:
                "Visualise a recent scene change. For each body added/removed/modified since N runs ago, register a tinted scene primitive at its bbox center (added=green, removed=red, changed=yellow). Returns the lists of affected body ids plus the registered primitive ids.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "since": .object([
                        "type": .string("integer"),
                        "minimum": .int(1),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "select_by_feature",
            description:
                "Run AAG feature recognition (recognize_features) and register a selectionId for each detected hole / pocket. Returns selectionIds the LLM can then dimension or refer back to without re-running query_topology. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "kinds": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("string"),
                            "enum": .array([.string("pocket"), .string("hole")]),
                        ]),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "list_selections",
            description:
                "Return every active selectionId in the SelectionRegistry plus its anchor metadata. Cheap introspection: useful when the LLM has lost track of which picks it has made earlier in the session.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "clear_selections",
            description:
                "Drop every selectionId from the SelectionRegistry. Returns the count cleared.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "list_annotations",
            description:
                "Read the <output_dir>/annotations.json sidecar and return its dimensions + scene primitives.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "auto_dimension",
            description:
                "Run AAG hole detection, then add a radial dimension to each hole's circular rim edge. One call instead of N (recognize_features → select_topology → add_dimension per hole). Returns a list of dimensionIds + selectionIds the LLM can refer to later.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "showDiameter": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "If true, dimension shows diameter instead of radius. Default false."),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "select_topology",
            description:
                "Pick faces / edges / vertices on a scene body matching criteria. Returns server-tracked selectionIds (sel:<bodyId>#<kind>[<idx>]) plus an anchor snapshot, which the LLM can refer back to via remap_selection / add_dimension. Edge anchors (#119) carry endpoints ([start,end], every edge kind) plus a unit direction for LINE edges, and circleCenter/radius/axis/startAngle/endAngle for CIRCULAR edges (startAngle/endAngle are radians measured from the circle's own xAxis). \(SelectionTools.Filter.keysByEntity) A `body` selection takes none either, so any filter key is an error there too. The filter bounds (minArea, maxArea, minLength, maxLength, normalTolerance) take a whole number or a decimal; a value that is not a number, a normalDirection that is not three numbers (or is all zero), a surfaceType or curveType that is not a string, and a negative normalTolerance or one with no normalDirection to apply to are errors naming the field, never an ignored key. A `filter` that is not an object, and a `limit` that is not a whole number of at least 1, are errors naming the argument, never ignored. `total` is the number of entities examined on the body (every face, edge or vertex of that kind, or 1 for body), counted before the filter and `limit` apply, so it does not shrink when the filter matches fewer; the matches returned are the length of `selections`, and `truncated` is true when `limit` cut them. \(SelectionTools.Filter.matchedSentence) \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("body"), .string("face"), .string("edge"), .string("vertex"),
                        ]),
                    ]),
                    "filter": .object([
                        "type": .string("object"),
                        "description": .string(
                            "face: surfaceType, minArea, maxArea, normalDirection, normalTolerance. edge: curveType, minLength, maxLength. vertex: none. A key for another kind is an error."
                        ),
                    ]),
                    "limit": .object(["type": .string("integer"), "minimum": .int(1)]),
                ]),
                "required": .array([.string("bodyId"), .string("kind")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "get_selection",
            description:
                "Read the live viewport host's current selection (SecondMouseAU/OCCTSwiftInteraction#17: <output_dir>/selection.json + host.lock). Three-state result: state=\"noHost\" (no viewport host is running at all, selections is null) vs state=\"hostRunning\" with selections=[] (host live, nothing picked) vs selections=[...] (host live, N items picked): never collapse those into one boolean/empty-array reading. Each selection is resolved against this server's own scene the same way select_topology resolves a match (area/bounds/centroid for a face, length/curveType/endpoints for an edge, position for a vertex) and mints a selectionId that composes with remap_selection/measure_distance/add_dimension/etc. A pick on a 2D drawing entity (kind=\"drawing-entity\", written by a host with a drawings pane; SecondMouseAU/OCCTMCP#277) is not resolved against the scene: it comes back as itself with bodyId (the drawing case, not a scene body), kind, entity (the DXF identity as one string: the handle, or the section and position such as ENTITIES:12 when the file has no handle, after the block references it came through, outermost first, such as 8E/31) and entityType (the DXF record type, advisory), and has no selectionId, anchor, index or uid. A drawing-entity pick with no entity is that row's error. highlight_selection does not take a drawing entity. A host running but missing or malformed selection.json is reported as an explicit error, never swallowed into an empty selection list. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "highlight_selection",
            description:
                "Ask the live viewport host to highlight one sub-shape (SecondMouseAU/OCCTSwiftInteraction#17: writes <output_dir>/highlight_requests/<id>.json, polls highlight_requests/handled/<id>.json for the real outcome). target picks what is marked: \"attention\" (default) is the agent's own marker, one entity at a time, which leaves the human's selection untouched; \"selection\" changes the human's selection. A non-blank question always lands in the selection, whatever target says; an empty or blank one (nothing visible) is dropped as no question. Optional label (max 80 characters, not blank) names the attention marker in words and is written into the request as `label`; under target \"selection\" it is ignored (not validated, not written). A host on OCCTSwiftInteraction 3.0.0-beta.4 or later shows it beside the marker; an older host ignores the extra key. Also ignored when a non-blank `question` is given, because that request always selects. scheme mirrors OCCTSwiftAIS.SelectionScheme and applies to the attention slot unless target is \"selection\" (attention: replace/add set the marker, remove clears it if it matches, xor toggles it). With target \"selection\", replace DISCARDS the human's current selection; use add, remove or xor to keep it. kind \"body\" is rejected under attention (no whole-body marker): pass target \"selection\". bodyId/kind/index are written through unvalidated against the live scene (this tool has no other access to check them); an unknown bodyId or out-of-range index still comes back as the host's own rejected outcome through the same poll, not a client-side pre-check. Returns outcome=\"noHost\" immediately (no request written) if no viewport host is running, \"timeout\" if the host never writes a handled/ response within the deadline, or the host's own applied/rejected/superseded outcome. Every outcome except noHost (an argument error is a plain-text error with no outcome) also repeats the request as written (bodyId, kind, index, scheme, and label when the request carried one), so you can see what was asked; it is not a read of the viewport, and no tool reads the attention marker back.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("body"), .string("face"), .string("edge"), .string("vertex"),
                        ]),
                    ]),
                    "index": .object(["type": .string("integer"), "minimum": .int(0)]),
                    "scheme": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("replace"), .string("add"), .string("remove"), .string("xor"),
                        ]),
                    ]),
                    "target": .object([
                        "type": .string("string"),
                        "enum": .array([.string("attention"), .string("selection")]),
                        "description": .string(
                            "Default \"attention\" (the agent's marker; the human's selection is untouched). \"selection\" changes the human's selection and is required for kind \"body\"."
                        ),
                    ]),
                    "question": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Optional natural-language context for the host to show alongside the highlight, e.g. when confirming an ambiguous pick with a human. Empty or blank counts as none."
                        ),
                    ]),
                    "label": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Optional short text naming what the attention marker points at (1 to 80 characters, not blank). Only applies to target \"attention\" without a non-blank `question`; ignored under \"selection\" and when one is given. Shown beside the marker by hosts on OCCTSwiftInteraction 3.0.0-beta.4 or later."
                        ),
                    ]),
                    "timeoutSeconds": .object([
                        "type": .string("number"),
                        "description": .string(
                            "How long to poll handled/<id>.json before returning outcome=\"timeout\". Default 5.0."
                        ),
                    ]),
                ]),
                "required": .array([
                    .string("bodyId"), .string("kind"), .string("index"), .string("scheme"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "ping",
            description:
                "Sanity-check tool: returns 'pong' so callers can verify the OCCTMCP Swift server is alive.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([:]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "remove_body",
            description:
                "Delete a body from the current scene by id. Removes the body's BREP file from the output directory, unless another body names it, and re-emits the manifest (triggers viewport reload). Also drops the body's records from provenance.json, zones.json and annotations.json.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string("The id of the body to remove."),
                    ])
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "clear_scene",
            description:
                "Remove every body from the current scene, with the records they left in provenance.json, zones.json and annotations.json. Optionally preserves the compare_versions history ring buffer.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "keepHistory": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "If true, keep the compare_versions history ring. Default false."),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "rename_body",
            description:
                "Change a body's id in the scene manifest, in its bodies and in the graphs made from the body, and move the body's records in provenance.json, zones.json and annotations.json to the new id. Fails if the new id is already in use.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "newBodyId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId"), .string("newBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "set_appearance",
            description:
                "Update color / opacity / roughness / metallic / display name for a scene body without re-running a script. The viewport reloads automatically.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "color": .object([
                        "type": .string("array"),
                        "description": .string("RGBA or RGB array (0-1 per channel)."),
                        "items": .object(["type": .string("number")]),
                    ]),
                    "opacity": .object([
                        "type": .string("number"),
                        "description": .string("Sets color alpha (0-1). Leaves RGB unchanged."),
                    ]),
                    "roughness": .object(["type": .string("number")]),
                    "metallic": .object(["type": .string("number")]),
                    "name": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "compute_metrics",
            description:
                "Compute volume / surface area / center of mass / bounding box / principal axes for a scene body. Direct OCCTSwift call, no occtkit subprocess. `boundingBox` is the default Bnd_Box (control-point hull, over-reports curved B-spline geometry); request `boundingBoxOptimal` for a tight BRepBndLib::AddOptimal extent that matches the exact surface / mesh. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "metrics": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string(
                            "Subset to compute. Default: all except boundingBoxOptimal. Items: volume, surfaceArea, centerOfMass, boundingBox, boundingBoxOptimal, principalAxes. boundingBoxOptimal (tight AddOptimal extent) is opt-in; list it explicitly."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "query_topology",
            description:
                "Find faces / edges / vertices on a body matching criteria. Returns stable IDs (face[N], edge[N], vertex[N]) plus `index` (N, the same enumeration index get_selection reports as `index` for the same entity; it is NOT the index inside a selectionId, which is a BRepGraph node index that only coincides for faces, so call select_topology to mint a selectionId rather than composing one by hand). Face results carry `center` (a point at the surface's UV midpoint) and `normal` at that point, so faces can be compared without selecting each one first. Edge results (#119) carry endpoints ([start,end], every edge kind) plus a unit direction for LINE edges, and circleCenter/radius/axis/startAngle/endAngle for CIRCULAR edges (startAngle/endAngle are radians measured from the circle's own xAxis). \(IntrospectionTools.vertexFieldsSentence) Face-only extras: `includeNeighbors` adds `neighbors` ([{index, convexity, sharedEdgeCount}], faces() order, capped at `neighborLimit`, default 16), `neighborCount` (true count) and `neighborsTruncated`; `oppositeFaces` adds `oppositeFace` ({index, distance, method}) for planar faces: the nearest anti-parallel planar face behind this one whose outline overlaps it in projection (advisory; absent when none). `oppositeMethod` is `exact` (default, face-outline overlap) or `bbox` (cheaper, can over-report on L-shaped faces). Without a `limit`, either flag on more than `maxUnlimitedFaces` (default 200) matching faces is an error: pass `limit`, narrow with `filter`, or raise the guard. Either flag with entity other than face is an error. \(SelectionTools.Filter.keysByEntity) The `filter` bounds (minArea, maxArea, minLength, maxLength, normalTolerance) take a whole number or a decimal; a value that is not a number, a normalDirection that is not three numbers (or is all zero), a surfaceType or curveType that is not a string, and a negative normalTolerance or one with no normalDirection to apply to are errors naming the field, never an ignored key. A `filter` that is not an object, and a `limit` that is not a whole number of at least 1, are errors naming the argument, never ignored. `total` is the number of entities of that kind on the body (every face, edge or vertex), counted before the filter and `limit` apply, so it does not shrink when the filter matches fewer; the matches returned are the length of `results`, and `truncated` is true when `limit` cut them. \(SelectionTools.Filter.matchedSentence) To read back entities whose `index` you already hold (from get_selection or an earlier query_topology) without listing the body, pass `index` (one integer) or `indices` (an array of integers), for any entity: the answer is the same rows the full query returns for those entries only, in the order given, in the same faces() / edges() / vertices() index space as the rows' `index` (not a selectionId's graph index). `total` still counts every entity of that kind, `matched` is the number of rows listed and `truncated` is false; a repeated index gives a repeated row; an empty `indices` gives no rows; a negative, non-integer or too large index is an error that names the valid range. `index` and `indices` select entities directly, so combining them with each other, with `filter` or with `limit` is an error; includeNeighbors, neighborLimit and oppositeFaces still apply, and the maxUnlimitedFaces guard counts the entries you list, repeats included. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "entity": .object([
                        "type": .string("string"),
                        "enum": .array([.string("face"), .string("edge"), .string("vertex")]),
                    ]),
                    "filter": .object([
                        "type": .string("object"),
                        "description": .string(
                            "face: surfaceType, minArea, maxArea, normalDirection, normalTolerance. edge: curveType, minLength, maxLength. vertex: none. A key for another kind is an error."
                        ),
                    ]),
                    "limit": .object(["type": .string("integer"), "minimum": .int(1)]),
                    "index": .object([
                        "type": .string("integer"), "minimum": .int(0),
                        "description": .string(
                            "Read the one entity at this index (see the tool description)."),
                    ]),
                    "indices": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("integer"), "minimum": .int(0)]),
                        "description": .string(
                            "Read the entities at these indices, in this order (see the tool description)."
                        ),
                    ]),
                    "includeNeighbors": .object(["type": .string("boolean")]),
                    "neighborLimit": .object(["type": .string("integer"), "minimum": .int(1)]),
                    "oppositeFaces": .object(["type": .string("boolean")]),
                    "oppositeMethod": .object([
                        "type": .string("string"),
                        "enum": .array([.string("exact"), .string("bbox")]),
                    ]),
                    "maxUnlimitedFaces": .object(["type": .string("integer"), "minimum": .int(0)]),
                ]),
                "required": .array([.string("bodyId"), .string("entity")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "measure_distance",
            description:
                "Minimum distance between two scene bodies, or between two sub-shapes (face-face, face-edge) of them (#249). Whole bodies: pass fromBodyId and toBodyId. Sub-shapes: pass `from` and/or `to`, each a selectionId (sel:<bodyId>#face[N], from select_topology / get_selection) or a face[N] / edge[N] reference using the query_topology labels (Shape.faces() order, NOT a selectionId's graph index); a bare face[N] / edge[N] is taken on fromBodyId (and `to` falls back to from's body), so two faces of one body need only fromBodyId. A `from` / `to` left out measures that side's whole body. Pass computeContacts=true to also return up to 32 contact pairs. `isParallel` is present only when both ends are single planar faces (a body that is itself one face counts): true when their normals are parallel or antiparallel within 1e-4 radians (coplanar counts), false otherwise; for any other body, an edge, a vertex, or a face whose surface is not a plane (a cylinder, a B-spline) the key is absent, which means not defined, not false. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object(["type": .string("string")]),
                    "toBodyId": .object(["type": .string("string")]),
                    "from": .object([
                        "type": .string("string"),
                        "description": .string(
                            "selectionId, or face[N] / edge[N] on fromBodyId."),
                    ]),
                    "to": .object([
                        "type": .string("string"),
                        "description": .string(
                            "selectionId, or face[N] / edge[N] on toBodyId (default: from's body)."),
                    ]),
                    "computeContacts": .object(["type": .string("boolean")]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "measure_deviation",
            description:
                "Signed, spatially-resolved surface deviation between two scene bodies: the metric for certifying a reconstruction against its source mesh. Unlike measure_distance (minimum gap, ≈0 for overlapping bodies), this samples each body's tessellated surface and reports, in BOTH directions (`fromToTo` = from's surface vs to / over-extension, `toToFrom` = under-coverage): max, rms, mean, p95 (robust worst-case), `signedMean` (≠0 ⇒ a systematic proud(+)/shy(−) bias a Hausdorff hides), signedMin/signedMax, and a worstPoint, plus `symmetricHausdorff`. Optional `sectionAxis`+`sections` bins the forward samples along an axis into per-station signedMean (a near-constant non-zero value across stations ⇒ systematic section-shape error). Mesh-based; fidelity scales with `deflection` (default 0.5% of the from-body bbox diagonal). `maxSamples` (default 20000) stride-subsamples per direction. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object(["type": .string("string")]),
                    "toBodyId": .object(["type": .string("string")]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection (model units). Smaller = finer = tighter bound. Default: 0.5% of the from-body bbox diagonal."
                        ),
                    ]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Max source surface samples per direction (stride-subsampled). Default 20000."
                        ),
                    ]),
                    "sectionAxis": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                        "description": .string(
                            "[x,y,z] axis to bin the forward (from→to) samples along. When set with `sections`, the report gains a per-station signedMean array."
                        ),
                    ]),
                    "sections": .object([
                        "type": .string("integer"), "minimum": .int(2),
                        "maximum": .int(DrawingReadTools.maxCount),
                        "description": .string(
                            "Number of along-axis bins for the per-section signedMean sweep (≥2). Requires sectionAxis."
                        ),
                    ]),
                    "signMode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("robust"), .string("nearest")]),
                        "description": .string(signModeDescription),
                    ]),
                ]),
                "required": .array([.string("fromBodyId"), .string("toBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "deviation_histogram",
            description:
                "Signed point-to-surface deviation DISTRIBUTION of `fromBodyId` vs `referenceBodyId`: μ (mean, non-zero ⇒ systematic bias), σ, median, p95 (of |dev|), proud/shy extremes, percent within ±tolerance, and a bucket histogram, plus an optional PNG. A tight unimodal histogram on 0 is honest noise; a non-zero mean or two humps is a systematic shape error even when the headline mean looks small. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object(["type": .string("string")]),
                    "referenceBodyId": .object(["type": .string("string")]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the from-body bbox diagonal."),
                    ]),
                    "bins": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "maximum": .int(DrawingReadTools.maxCount),
                        "description": .string("Histogram bucket count. Default 40."),
                    ]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Max from-surface vertices sampled (stride-subsampled). Default 50000."),
                    ]),
                    "tolerance": .object([
                        "type": .string("number"),
                        "description": .string(
                            "± band (model units); report fraction of samples within it + shade it on the PNG."
                        ),
                    ]),
                    "outputPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "PNG path for the histogram image. Omit to return stats only."),
                    ]),
                    "signMode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("robust"), .string("nearest")]),
                        "description": .string(signModeDescription),
                    ]),
                ]),
                "required": .array([.string("fromBodyId"), .string("referenceBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "cross_section_compare",
            description:
                "Slice BOTH bodies at N stations across their shared axis overlap, overlay the two 2D profiles, and report per-station signed-mean (the direct detector of a systematic section offset), RMS, area ratio, centroid offset, and a pose-robust radial shape scalar (catches wrong-shape a Hausdorff misses). Default `outerEnvelope` mode compares against the reference's OUTER boundary per angular direction, so inner window-return / frame paths of a thin-wall / scanned part don't pollute the aggregate. Each station reports `axisCoord` (world position along the axis). The highest-leverage tool for a reconstruction whose cross-section is the wrong shape everywhere yet whose 3D mean looks fine. Optional per-station overlay PNGs.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object([
                        "type": .string("string"),
                        "description": .string("Candidate body (e.g. the reconstruction)."),
                    ]),
                    "referenceBodyId": .object([
                        "type": .string("string"),
                        "description": .string("Reference body (e.g. the source mesh)."),
                    ]),
                    "axis": .object([
                        "type": .string("array"), "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                        "description": .string(
                            "[x,y,z] section sweep axis (e.g. the carbody longitudinal axis)."),
                    ]),
                    "stations": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "maximum": .int(DrawingReadTools.maxCount),
                        "description": .string(
                            "Number of evenly-spaced cut planes across the bodies' shared overlap. Default 12."
                        ),
                    ]),
                    "through": .object([
                        "type": .string("array"), "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                        "description": .string(
                            "A point the axis passes through. Default: from-body bbox centre."),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the from-body bbox diagonal."),
                    ]),
                    "outerEnvelope": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Compare against the reference's OUTER boundary per angular direction (default true) so inner window-return / frame paths don't pollute the metric. Set false for raw point-to-main-loop comparison."
                        ),
                    ]),
                    "outputDir": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Directory for per-station overlay PNGs. Omit to return numbers only."),
                    ]),
                    "imagePrefix": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Filename prefix for station PNGs. Default \"section\"."),
                    ]),
                ]),
                "required": .array([
                    .string("fromBodyId"), .string("referenceBodyId"), .string("axis"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "symmetric_difference_volume",
            description:
                "The direct geometric fidelity figure a mean/RMS surface deviation can hide via cancellation (#122): the two ONE-SIDED volumes between fromBodyId and referenceBodyId (excess material only fromBodyId occupies, missing material only referenceBodyId occupies) and their sum. boolean_op cannot produce a true symmetric-difference solid against a mesh-only, possibly non-watertight reference (subtract fails both directions on a real STL); this instead classifies deterministic Halton-sequence sample points against BOTH bodies via OCCTSwiftMesh's generalized winding number (robust to open/non-watertight/self-intersecting meshes, unlike a parity/ray test) and reports the resulting volumes plus a Monte Carlo standard error. Cost is O(fromTriangles + referenceTriangles) per sample point (no spatial acceleration upstream), so total cost scales with maxSamples x (fromTriangles + referenceTriangles); keep maxSamples modest (the default, 300) for scan-scale meshes. \(ModelUnits.lengthsAreasVolumes)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object([
                        "type": .string("string"),
                        "description": .string("Candidate body (e.g. the reconstruction)."),
                    ]),
                    "referenceBodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Reference body (e.g. the source mesh); may be a non-watertight mesh."),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the from-body bbox diagonal."),
                    ]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "maximum": .int(SymmetricDifferenceTools.maxRequestedSamples),
                        "description": .string(
                            "Monte Carlo sample points (Halton low-discrepancy sequence) tested against both meshes. Default 300; cost is O(maxSamples x triangleCount) per body, much steeper per-sample than surface-deviation tools."
                        ),
                    ]),
                ]),
                "required": .array([.string("fromBodyId"), .string("referenceBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "signed_deviation_heatmap",
            description:
                "Render `fromBodyId`'s surface coloured by SIGNED distance to `referenceBodyId`: proud (over-build) red, on-target near-white, shy (under-build) blue, via a diverging colormap, with a colorbar legend. Shows exactly WHERE a reconstruction departs, which a scalar deviation can't. Per-triangle bands; pure-Swift offscreen render to PNG. CAVEAT: the sign is only trustworthy when `referenceBodyId` is a watertight/single-surface solid. Against an OPEN, thin-walled reference (a raw scan/STL skin where an outer and inner surface are a small gap apart) the nearest-triangle sign can flip per sample with no real positional meaning; those triangles render GREY instead of red/blue and are counted in the response's `ambiguousTriangles`/`ambiguousFraction`. A mostly-grey render means trust the magnitude (or `cross_section_compare`), not this tool's sign. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object(["type": .string("string")]),
                    "referenceBodyId": .object(["type": .string("string")]),
                    "outputPath": .object(["type": .string("string")]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the from-body bbox diagonal."),
                    ]),
                    "bands": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "maximum": .int(DrawingReadTools.maxCount),
                        "description": .string("Colormap band count. Default 11."),
                    ]),
                    "clamp": .object([
                        "type": .string("number"),
                        "description": .string(
                            "|signed| ≥ clamp saturates to full red/blue. Default: p95 of |signed|."
                        ),
                    ]),
                    "signMode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("robust"), .string("nearest")]),
                        "description": .string(signModeDescription),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options (camera, width, height, background)."
                        ),
                    ]),
                ]),
                "required": .array([
                    .string("fromBodyId"), .string("referenceBodyId"), .string("outputPath"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "overlay_render",
            description:
                "Render the reference mesh (`meshBodyId`, semi-transparent amber) superimposed over the opaque candidate solid (`solidBodyId`, steel-grey): see in 3D exactly where the reconstruction departs from the source mesh. Pure-Swift offscreen render to PNG.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "solidBodyId": .object([
                        "type": .string("string"),
                        "description": .string("Opaque body (the candidate solid)."),
                    ]),
                    "meshBodyId": .object([
                        "type": .string("string"),
                        "description": .string("Translucent body (the reference mesh)."),
                    ]),
                    "outputPath": .object(["type": .string("string")]),
                    "transparency": .object([
                        "type": .string("number"),
                        "description": .string("Reference-mesh opacity 0.05–0.95. Default 0.5."),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options."),
                    ]),
                ]),
                "required": .array([
                    .string("solidBodyId"), .string("meshBodyId"), .string("outputPath"),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "transform_body",
            description:
                "Apply translate / rotate / uniform-scale to a scene body. Without outputBodyId, replaces in place; with outputBodyId, adds a new body. `inPlace: true` with an outputBodyId is refused. `scale` is about the origin and applied after any translate and rotate. A `scale` of 0 or a non-finite number is refused with an error that names `scale`; a negative one scales by its magnitude and reflects the body through the origin; one so far from 1 that the kernel's result is an invalid shape (1e-15 on a 10 x 20 x 30 box, 1e200 on a sphere of radius 10) is refused, naming `scale`. A refusal writes nothing. Brep bodies only (a body of another manifest format is refused).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "translate": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                    ]),
                    "rotateAxisAngle": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "minItems": .int(4), "maxItems": .int(4),
                        "description": .string("[axisX, axisY, axisZ, radians]"),
                    ]),
                    "rotateEulerXyz": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                    ]),
                    "scale": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Uniform scale about the origin. Not 0 and not infinite or NaN; a negative number also reflects the body through the origin."
                        ),
                    ]),
                    "inPlace": .object(["type": .string("boolean")]),
                    "outputBodyId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "boolean_op",
            description:
                "Boolean op (union / subtract / intersect / split) between two scene bodies. Output is added as a new body. outputBodyId may be an input's id only with removeInputs true. With removeInputs the records a removed input leaves in provenance.json, zones.json and annotations.json go with it, unless the result takes its id. Brep bodies only (a body of another manifest format is refused).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "op": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("union"), .string("subtract"), .string("intersect"),
                            .string("split"),
                        ]),
                    ]),
                    "aBodyId": .object(["type": .string("string")]),
                    "bBodyId": .object(["type": .string("string")]),
                    "outputBodyId": .object(["type": .string("string")]),
                    "removeInputs": .object(["type": .string("boolean")]),
                ]),
                "required": .array([.string("op"), .string("aBodyId"), .string("bBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "mirror_or_pattern",
            description:
                "Mirror / linear / circular pattern of a body. Output is a single (possibly compound) body added to the scene. Brep bodies only (a body of another manifest format is refused).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "kind": .object([
                        "type": .string("string"),
                        "enum": .array([.string("mirror"), .string("linear"), .string("circular")]),
                    ]),
                    "params": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Mirror: planeNormal (required), planeOrigin (optional). Linear: direction, spacing, count. Circular: axisOrigin, axisDirection, totalCount, totalAngle (optional). count and totalCount are 1 to 10000."
                        ),
                    ]),
                    "outputBodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Id of the result, `<kind>-<bodyId>` when left out; not empty, and usable as a file name (no `/`, `\\` or `:`, no leading dot or control character, at most 200 bytes). The Node server makes a body per instance and numbers them from this id: `<outputBodyId>-0`, `<outputBodyId>-1`."
                        ),
                    ]),
                    "outputBodyIdPrefix": .object([
                        "type": .string("string"),
                        "description": .string(
                            "The Node server's name for outputBodyId, accepted here too. Sending both is an error unless they are equal."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId"), .string("kind"), .string("params")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "generate_mesh",
            description:
                "Tessellate a scene body into triangles + quality metrics. Optionally inline geometry or write to .stl/.obj.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "linearDeflection": .object(["type": .string("number")]),
                    "angularDeflection": .object(["type": .string("number")]),
                    "returnGeometry": .object(["type": .string("boolean")]),
                    "outputPath": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "simplify_mesh",
            description:
                "QEM mesh decimation via OCCTSwiftMesh (vendored meshoptimizer). Outputs .stl or .obj.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "outputPath": .object(["type": .string("string")]),
                    "targetTriangleCount": .object(["type": .string("integer"), "minimum": .int(1)]
                    ),
                    "targetReduction": .object(["type": .string("number")]),
                    "preserveBoundary": .object(["type": .string("boolean")]),
                    "preserveTopology": .object(["type": .string("boolean")]),
                    "maxHausdorffDistance": .object(["type": .string("number")]),
                    "linearDeflection": .object(["type": .string("number")]),
                    "angularDeflection": .object(["type": .string("number")]),
                ]),
                "required": .array([.string("bodyId"), .string("outputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "heal_shape",
            description:
                "Heal imported / non-watertight geometry via OCCT ShapeFix. Returns before/after stats. Brep bodies only (a body of another manifest format is refused).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "outputBodyId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "read_brep",
            description: "Add a .brep from disk to the scene as a new body.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object(["type": .string("string")]),
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Id of the new body, the file's name without its extension when left out. An id the scene has is refused. Not empty, and usable as a file name: no `/`, `\\` or `:`, no leading dot or control character, at most 200 bytes."
                        ),
                    ]),
                    "color": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("number")]),
                    ]),
                    "allowInvalid": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Load a topologically invalid / loose-face shape as-is (skip the validity write-gate) so compute_metrics / measure_deviation / validate_geometry can run on an in-progress reconstruction. Default false."
                        ),
                    ]),
                ]),
                "required": .array([.string("inputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "import_file",
            description:
                "Multi-format CAD import (STEP / IGES / BREP / STL / OBJ). Mesh formats (STL / OBJ) land as a raw triangulated shell: the reference scan the deviation / cross-section tools compare against. Adds the imported shape as a single body. A STEP file is read at a 1 mm target unit whatever unit it declares, so its body is in millimetres; this server applies no unit conversion to the other formats.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "inputPath": .object(["type": .string("string")]),
                    "format": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Explicit format overrides extension sniffing. `auto` sniffs the extension."
                        ),
                        "enum": .array([
                            .string("auto"), .string("step"), .string("iges"), .string("obj"),
                            .string("brep"), .string("stl"),
                        ]),
                    ]),
                    "idPrefix": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Start of the new body's id, `imported` when left out: the body is `<idPrefix>`, then `<idPrefix>_1`, `<idPrefix>_2` for each import after it. Not empty, and usable as a file name: no `/`, `\\` or `:`, no leading dot or control character, at most 200 bytes."
                        ),
                    ]),
                    "allowInvalid": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Import a topologically invalid / loose-face shape as-is (skip the validity write-gate) so the analysis tools can measure an in-progress reconstruction. Default false."
                        ),
                    ]),
                ]),
                "required": .array([.string("inputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "export_scene",
            description:
                "Export the current scene (or a subset) to step / iges / brep / stl / obj / gltf / glb.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "format": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("step"), .string("iges"), .string("brep"),
                            .string("stl"), .string("obj"), .string("gltf"), .string("glb"),
                        ]),
                    ]),
                    "outputPath": .object(["type": .string("string")]),
                    "bodyIds": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                    ]),
                ]),
                "required": .array([.string("format"), .string("outputPath")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "compare_versions",
            description:
                "Diff the current scene against a snapshot from N runs ago. Detects added / removed / appearance-changed / file-changed bodies.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "since": .object([
                        "type": .string("integer"),
                        "minimum": .int(1),
                        "description": .string("How many runs back to compare against. Default 1."),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        // ── reconstruct_*: read/write the attributed reconstruction graph (#33)
        Tool(
            name: "reconstruct_get_graph",
            description:
                "Export the attributed reconstruction graph as JSON: topology counts, every annotated node (with its reconstruct.* attributes), and instance clusters. Pass `sessionId` for an existing session, or `bodyId` to start one from a scene body. Nodes are addressed as `<kind>:<index>` (e.g. `face:3`).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sessionId": .object([
                        "type": .string("string"),
                        "description": .string("Existing reconstruction session id."),
                    ]),
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Scene body to start a new session from (sessionId defaults to bodyId)."
                        ),
                    ]),
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "reconstruct_set_decision",
            description:
                "Annotate a node's reconstruction decision: `decidedBy` (geometric | ml | human) and/or `accepted` (accept/reject a proposed fit). At least one must be supplied.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sessionId": .object(["type": .string("string")]),
                    "node": .object([
                        "type": .string("string"),
                        "description": .string("Target node as `<kind>:<index>`, e.g. `face:3`."),
                    ]),
                    "decidedBy": .object([
                        "type": .string("string"),
                        "enum": .array([.string("geometric"), .string("ml"), .string("human")]),
                    ]),
                    "accepted": .object(["type": .string("boolean")]),
                ]),
                "required": .array([.string("sessionId"), .string("node")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "reconstruct_force_fit",
            description:
                "Override a node's fitted surface type (e.g. force `cylinder`). Records the override as an attribute for the OCCTReconstruct engine to honour on its next pass; it does not re-fit here.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sessionId": .object(["type": .string("string")]),
                    "node": .object([
                        "type": .string("string"),
                        "description": .string("Target node as `<kind>:<index>`."),
                    ]),
                    "surfaceType": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Forced surface type, e.g. plane / cylinder / cone / sphere / torus."),
                    ]),
                ]),
                "required": .array([.string("sessionId"), .string("node"), .string("surfaceType")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "reconstruct_confirm_instances",
            description:
                "Confirm or reject a congruence cluster (\"these N nodes are one part definition\"). Tags every listed node with `clusterId` and the `confirmed` flag.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sessionId": .object(["type": .string("string")]),
                    "clusterId": .object(["type": .string("string")]),
                    "nodes": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Cluster member nodes as `<kind>:<index>`."),
                    ]),
                    "confirmed": .object([
                        "type": .string("boolean"), "description": .string("Default true."),
                    ]),
                ]),
                "required": .array([.string("sessionId"), .string("clusterId"), .string("nodes")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "reconstruct_export_session",
            description:
                "Write the session's attributed graph snapshot to disk (byte-stable JSON). Defaults to <output_dir>/reconstruct/<sessionId>.session.json. Round-trips losslessly via reconstruct_import_session.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "sessionId": .object(["type": .string("string")]),
                    "path": .object([
                        "type": .string("string"), "description": .string("Optional output path."),
                    ]),
                ]),
                "required": .array([.string("sessionId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "reconstruct_import_session",
            description:
                "Reload a graph snapshot file into a session and return its state. `sessionId` defaults to the file's stem.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "sessionId": .object(["type": .string("string")]),
                ]),
                "required": .array([.string("path")]),
                "additionalProperties": .bool(false),
            ])
        ),
        // ── mesh zone tools (#101/#102) ─────────────────────────────────
        Tool(
            name: "segment_mesh_zones",
            description:
                "Split a body's mesh into surface zones (plane / cylinder / sphere / cone) via OCCTSwiftMesh's dihedral region-growing + primitive-fit merge. Each zone gets a stable `zone:<bodyId>#<n>` id (largest-first) plus a fitted primitive (kind, params, residual, inlier ratio), a slippage classification (kind: plane/sphere/cylinder/extrusion/revolution/helix/freeform, plus its characteristic axisPoint/axisDirection/pitch, a confidence in [0,1], and erosionSkipped (Gelfand-Guibas local slippage analysis, OCCTSwiftMesh#26/#31), and is minted into the zone registry (<output_dir>/zones.json) so a later zone_continuity_sweep can resolve it without re-segmenting. axisDirection's SIGN is arbitrary and its MEANING is kind-dependent: the surface NORMAL for plane (never a sweep direction), the rotation/screw axis for cylinder/revolution/helix, the extrude direction for extrusion, nil for sphere (no preferred axis) and freeform. confidence is a spectral-gap diagnostic, not a probability: a near-symmetric body's true eigen-spectrum has no clean separation to begin with, so it reads as low-confidence rather than confidently wrong. erosionSkipped is true when the zone was too small/thin for the boundary-vertex-erosion pass to run, so its classification includes boundary-contaminated normals and CAN be a confident, plausible, WRONG kind even at high confidence (not just a low-confidence one); treat erosionSkipped zones with suspicion regardless of the confidence number. Optionally renders a categorical per-zone PNG and/or registers each zone as its own scene body (facet-shell BREP) for downstream measurement tools.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "maxDihedralDegrees": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Region-growing breaks where adjacent face normals exceed this angle. Default 20."
                        ),
                    ]),
                    "mergeToleranceMm": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Absolute mm merge tolerance (converted internally to a fraction of the body's bbox diagonal). Default: library default (0.4% of bbox diagonal)."
                        ),
                    ]),
                    "minRegionTriangles": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Regions smaller than this after growing + merging are dropped and counted in truncatedTriangleCount. Default 8."
                        ),
                    ]),
                    "maxZones": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on returned zones; the largest are kept, the rest counted in truncatedTriangleCount. Default 64, tuned for simple parts. A many-featured/scanned mesh (e.g. a many-toothed gear) can leave 40%+ of the mesh uncovered at the default; if truncatedTriangleCount is non-trivial after a first call, raise this substantially (hundreds to low thousands for dense parts) rather than trusting a small default on a complex part."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                    "registerZones": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "If true, register each zone (up to registerCap, largest-first) as its own scene body `<bodyId>_zone<n>` (facet-shell BREP via writeBREP(allowInvalid:)). Default false."
                        ),
                    ]),
                    "registerCap": .object([
                        "type": .string("integer"), "minimum": .int(0),
                        "description": .string(
                            "Max zones to register as bodies when registerZones is true. Default 32."
                        ),
                    ]),
                    "render": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a categorical per-zone PNG with a legend. Default true."),
                    ]),
                    "renderPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default render path (<output_dir>/<bodyId>_zones.png)."),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options (camera, width, height, background)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "zone_continuity_sweep",
            description:
                "Per-zone (or whole-body) loftable-extent map: slices along an axis at N stations, compares each station's 2D profile against a running reference, and reports maximal within-tolerance runs (the completable/loftable extents) plus deviation intervals between them, each with world axisCoord spans and magnitudes. Pass zoneId (from segment_mesh_zones) to sweep only that zone's own triangles: slicing just the zone keeps a neighbouring feature from polluting its verdict; omit it to sweep the whole body. Axis resolution (see axisSource in the response): an explicit axis argument always wins; otherwise a zoneId-scoped sweep whose zone has a slippage classification of cylinder/extrusion/revolution/helix (never plane, its slippage axis is the surface NORMAL, and never sphere/freeform) with confidence >= 0.25 AND erosionSkipped == false defaults to that axis (axisSource \"slippage\"); anything else, including every whole-body sweep, falls back to the zone/body's principal axis via PCA (axisSource \"pca\"), with a warning naming the rejected kind/confidence when a low-confidence or erosion-skipped slippage classification was the reason (erosionSkipped means the zone was too small/thin for boundary-vertex erosion, so its kind can be a confident, plausible, WRONG classification, not merely a low-confidence one). Revolve-aware angular stationing for revolution zones is not yet implemented (#109 follow-up). Optional render (zone/body colored by nearest-station verdict: constant=blue, deviating=red, missed=grey) and per-station strip chart.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "zoneId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "A zone:<bodyId>#<n> id from segment_mesh_zones. Omit to sweep the whole body."
                        ),
                    ]),
                    "axis": .object([
                        "type": .string("array"), "items": .object(["type": .string("number")]),
                        "minItems": .int(3), "maxItems": .int(3),
                        "description": .string(
                            "[x,y,z] sweep axis. Default: the zone's own slippage axis when eligible (cylinder/extrusion/revolution/helix, confidence >= 0.25) and zoneId is given; otherwise the zone/body's principal axis via PCA over its triangle vertices. See axisSource in the response."
                        ),
                    ]),
                    "stations": .object([
                        "type": .string("integer"), "minimum": .int(2),
                        "maximum": .int(DrawingReadTools.maxCount),
                        "description": .string(
                            "Number of evenly-spaced cut planes across the zone/body's axis extent (2% end margin). Default 32."
                        ),
                    ]),
                    "toleranceMm": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Within-tolerance verdict threshold on profile RMS (mm). Default 0.5."),
                    ]),
                    "lateralToleranceMm": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Within-tolerance verdict threshold on profile centroid offset (mm). Default: same as toleranceMm."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection for a whole-body sweep. Default 0.5% of the body's bbox diagonal. Ignored (and warned) for a zoneId-scoped sweep, which always re-meshes at the zone's own segmentation deflection so triangleIndices stay valid."
                        ),
                    ]),
                    "render": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render the zone/body colored by nearest-station verdict. Default true."
                        ),
                    ]),
                    "renderPath": .object([
                        "type": .string("string"),
                        "description": .string("Override the default render path."),
                    ]),
                    "chart": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a per-station profileRmsMm-vs-axisCoord strip chart PNG with the tolerance line. Default false."
                        ),
                    ]),
                    "chartPath": .object([
                        "type": .string("string"),
                        "description": .string("Override the default chart path."),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options."),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "list_zones",
            description:
                "Return every zone in the zone registry (<output_dir>/zones.json), optionally filtered to one body. Cheap introspection: see what segment_mesh_zones has minted without re-segmenting.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Restrict to this body's zones. Omit to list every zone across all bodies."
                        ),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "clear_zones",
            description:
                "Drop zones from the zone registry and its <output_dir>/zones.json sidecar, optionally for one body only. Returns the count cleared.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Clear only this body's zones. Omit to clear every zone."),
                    ])
                ]),
                "additionalProperties": .bool(false),
            ])
        ),
        // ── mesh inspection (Phase 2 of the mesh-analysis expansion) ────
        Tool(
            name: "mesh_diagnose",
            description:
                "Printability-check-list integrity report over a body's mesh: watertight, edge/vertex-manifold, orientable, connected components, boundary loops, Euler characteristic / genus, duplicate/degenerate triangle counts, and sliver signals (minAngleDegrees, aspectRatio). `checks[]` derives pass/warn/fail verdicts from the raw counts. IMPORTANT: self-intersection is NOT checked (an OCCTSwiftMesh limitation): a self-intersecting closed manifold still reports isWatertight: true.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                    "weldToleranceMm": .object([
                        "type": .string("number"), "minimum": .double(0),
                        "description": .string(
                            "Absolute mm weld tolerance used internally before computing manifoldness. Default 0 (auto: 1e-6 x the mesh's bbox diagonal)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "mesh_thickness",
            description:
                "Mesh-domain wall thickness via the ray method (normal-opposite, first-hit): the complement to the BREP-only check_thickness, which degrades on facet shells (a raw STL import is one BREP face per facet). Samples up to maxSamples surface points and casts a ray from each along its inward normal against an internal triangle BVH; the first hit distance is the local thickness. Rays that exit without hitting anything (open shells) are excluded from the stats and counted in noHitSamples. Optional coneAngleDegrees averages 5 rays per sample (the SDF convention: takes the median) for a more robust estimate near edges/features.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on surface sample points (stride-subsampled). Default 2000."),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                    "thresholdMm": .object([
                        "type": .string("number"), "minimum": .double(0),
                        "description": .string(
                            "If set, adds a belowThreshold section reporting samples thinner than this."
                        ),
                    ]),
                    "coneAngleDegrees": .object([
                        "type": .string("number"), "minimum": .double(0), "maximum": .double(89),
                        "description": .string(
                            "Half-angle of a 5-ray averaging cone (center + 4 boundary rays), median taken. 0 (default) casts a single ray."
                        ),
                    ]),
                    "chart": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a thicknessMm histogram PNG. Default false."),
                    ]),
                    "chartPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default chart path (<output_dir>/<bodyId>_thickness.png)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "detect_symmetry",
            description:
                "Detect reflective (mirror-plane) symmetry: 3 candidate planes through the area-weighted centroid, normal to each PCA principal axis, verified by reflecting sampled surface points across the plane and measuring their unsigned nearest distance back to the mesh's own surface. A candidate is `symmetric` when its p95 residual is within toleranceMm. Reports all 3 candidates sorted best-first, plus bestPlane when any passes. Rotational/axis symmetry detection is deferred to a later phase; this covers mirror-plane symmetry only.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on surface sample points (stride-subsampled). Default 2000."),
                    ]),
                    "toleranceMm": .object([
                        "type": .string("number"), "minimum": .double(0),
                        "description": .string(
                            "A candidate plane is symmetric when its p95 residual is within this. Default 0.5."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "align_bodies",
            description:
                "GOM-style alignment: register a SOURCE body onto a REFERENCE body via point-to-plane ICP (PCA pre-align + normal-space sampling + trimmed correspondence, OCCTSwiftMesh#22/#25). `mode: \"bestFit\"` (default) runs the full pre-align + ICP pipeline; `mode: \"preAlign\"` stops after the coarse PCA/bbox stage (maxIterations forced to 0, ignored if supplied); GOM's \"pre-align\" tier. localBestFit / 3-2-1 / RPS-datum alignment are deferred. Returns the recovered rigid transform (translation + axis-angle rotation) and residual stats; scan-vs-CAD deviation tools (measure_deviation, cross_section_compare, etc.) are meaningless before the two bodies are in a shared frame, which is what this tool establishes. KNOWN LIMITATIONS (see docs/reference/mesh-analysis.md#align_bodies): near-degenerate principal axes make the PCA pre-align orientation ambiguous (near-symmetric bodies may converge to a plausible wrong pose; watch `converged` and `residualRmsMm`); bodies with continuous symmetry about an axis (cylinders) have an unobservable rotation about that axis. `apply: true` writes the recovered transform onto the SOURCE body in place (same generation-reset history semantics as transform_body); omit or leave false to only measure.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "The SOURCE (moving) body: the one that gets registered onto referenceBodyId."
                        ),
                    ]),
                    "referenceBodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "The REFERENCE (fixed) body bodyId is aligned onto."),
                    ]),
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("bestFit"), .string("preAlign")]),
                        "description": .string(
                            "\"bestFit\" (default): full PCA pre-align + ICP refinement. \"preAlign\": PCA/bbox coarse pose only (maxIterations forced to 0)."
                        ),
                    ]),
                    "maxSamples": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on source correspondence-search sample points (normal-space sampled). Default 2000."
                        ),
                    ]),
                    "trimFraction": .object([
                        "type": .string("number"), "minimum": .double(0),
                        "description": .string(
                            "Drop the worst trimFraction of surviving correspondences by residual each iteration (trimmed ICP; robust to partial overlap). Default 0.1."
                        ),
                    ]),
                    "correspondenceDistanceCapMm": .object([
                        "type": .string("number"), "exclusiveMinimum": .double(0),
                        "description": .string(
                            "Absolute mm cap rejecting correspondences farther apart than this. Default: auto, 0.15x the reference body's bbox diagonal."
                        ),
                    ]),
                    "maxIterations": .object([
                        "type": .string("integer"), "minimum": .int(0),
                        "description": .string(
                            "Max ICP refinement iterations after pre-align. Default 50. Ignored (forced to 0) when mode is \"preAlign\"."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection for BOTH bodies. Default 0.5% of the source body's bbox diagonal."
                        ),
                    ]),
                    "apply": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "If true, write the recovered transform onto the source body in place (generation-reset history, same as transform_body); the source must be a brep body. Default false (measure only)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId"), .string("referenceBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "mesh_curvature",
            description:
                "Per-vertex discrete curvature over a body's own mesh (Rusinkiewicz per-face tensor, OCCTSwiftMesh.Mesh.vertexCurvatures, #23/#24): principal curvatures k1 (larger magnitude, convex-positive) / k2, mean = (k1+k2)/2, gaussian = k1*k2, plus a colored render and stats. No reference body needed: Phase 3 of the mesh-analysis expansion, the single-body curvature render mode deferred from #101. UNITS: k1/k2/mean are 1/mm; gaussian is 1/mm^2 (a different unit, k1*k2). Internally welds the mesh before computing curvature (vertexCurvatures' own precondition: unwelded input degrades to zero curvature everywhere); triangleCount/vertexCount in the response are the WELDED counts. `colorBy` picks which channel drives both the render and highCurvatureFraction; `clampPercentile` (default 0.95) clamps the diverging colormap symmetrically at that percentile of |colorBy value| (1.0 = no clamp) so a few extreme vertices (mesh edges, sharp fillets) don't wash out the map. `flatFraction` is colorBy-independent: fraction of vertices with max(|k1|,|k2|) below 0.1/bboxDiag (1/mm), an absolute model-scale flatness threshold. Warns if the internal weld demonstrably failed to merge any vertices (mesh appears unweldable), a real precondition failure distinct from a genuinely flat body reading near-zero curvature. Related upstream primitives not yet available (tracked, not implemented here): curvature-ordered segmentation seeding (OCCTSwiftMesh#29, no MCP-side tracking issue), crease-edge detection (OCCTSwiftMesh#28 / OCCTMCP#108), RANSAC primitive fitting (OCCTSwiftMesh#27 / OCCTMCP#107), slippage-based zone classification (OCCTSwiftMesh#26 / OCCTMCP#109), generalized winding number orientation (OCCTSwiftMesh#30, no MCP-side tracking issue).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                    "colorBy": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("mean"), .string("gaussian"), .string("k1"), .string("maxAbs"),
                        ]),
                        "description": .string(
                            "Which channel drives the render and highCurvatureFraction. \"maxAbs\" = max(|k1|,|k2|). Default \"mean\"."
                        ),
                    ]),
                    "clampPercentile": .object([
                        "type": .string("number"), "exclusiveMinimum": .double(0),
                        "maximum": .double(1),
                        "description": .string(
                            "Colormap clamp: the p-th percentile of |colorBy value|. 1.0 = no clamp. Default 0.95."
                        ),
                    ]),
                    "render": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a per-triangle colored PNG with a colorbar legend. Default true."
                        ),
                    ]),
                    "renderPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default render path (<output_dir>/<bodyId>_curvature.png)."
                        ),
                    ]),
                    "chart": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a histogram PNG of the colorBy channel. Default false."),
                    ]),
                    "chartPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default chart path (<output_dir>/<bodyId>_curvature_hist.png)."
                        ),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options (camera, width, height, background)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "fit_primitives",
            description:
                "RANSAC primitive report over a body's (or one zone's) mesh: Schnabel-style global-inlier extraction (OCCTSwiftMesh.Mesh.segmentedRANSAC/segmentedAutoSelect, OCCTSwiftMesh#27/#32). Distinct from segment_mesh_zones' per-region fits: RANSAC claims GLOBAL inliers, so ONE primitive can span regions the dihedral grower keeps separate (e.g. a cylinder interrupted by a boss): the reverse-engineering question zone fits can't answer. Pass zoneId (from segment_mesh_zones) to fit only that zone's own triangles (re-meshed at the zone's own stored deflection); omit it to fit the whole body. `strategy: \"ransac\"` (default) always uses RANSAC; `strategy: \"auto\"` runs segmentedAutoSelect's dihedral-vs-RANSAC bake-off and reports which won plus both scores (strategyScores). Deterministic: repeat calls with identical arguments against an unchanged mesh/zone return byte-identical primitive tables. `uncoveredFraction` is the fraction of triangles NO primitive ever claimed, computed BEFORE any maxPrimitives cap; a maxPrimitives cap is applied afterward and reported as a SEPARATE warning naming its own triangle count, never folded into uncoveredFraction. Optional categorical per-primitive PNG render (largest-support-first coloring, same band-group + legend machinery as segment_mesh_zones).",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "zoneId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "A zone:<bodyId>#<n> id from segment_mesh_zones, scoping the fit to just that zone's own triangles (re-meshed at the zone's own stored deflection so triangleIndices stay valid). Omit to fit the whole body."
                        ),
                    ]),
                    "strategy": .object([
                        "type": .string("string"),
                        "enum": .array([.string("ransac"), .string("auto")]),
                        "description": .string(
                            "\"ransac\" (default): Schnabel-style global-inlier RANSAC extraction only. \"auto\": runs segmentedAutoSelect's dihedral-vs-RANSAC substantial-clean-coverage bake-off and reports which strategy won (strategyScores)."
                        ),
                    ]),
                    "inlierEpsilonMm": .object([
                        "type": .string("number"), "exclusiveMinimum": .double(0),
                        "description": .string(
                            "Absolute mm point-to-primitive distance for a triangle to count as an inlier of a candidate. Default: library auto (0.5% of the fitted mesh's bbox diagonal)."
                        ),
                    ]),
                    "minSupportTriangles": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Minimum inlier-cluster triangle count for a candidate primitive to be accepted; smaller clusters are left unclaimed. Default: library default (30). For strategy \"auto\", also sets the dihedral bake-off candidate's minRegionTriangles, so both strategies are compared on a consistent floor."
                        ),
                    ]),
                    "maxPrimitives": .object([
                        "type": .string("integer"), "minimum": .int(0),
                        "description": .string(
                            "Cap on returned primitives (largest-support-first kept). Triangles in the dropped primitives are named in a warning with their own count, kept separate from uncoveredFraction (which reflects only triangles no primitive ever claimed, at any cap)."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection for a whole-body fit. Default 0.5% of the body's bbox diagonal. Ignored (and warned) for a zoneId-scoped fit, which always re-meshes at the zone's own segmentation deflection."
                        ),
                    ]),
                    "render": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render a categorical per-primitive PNG with a legend. Default true."),
                    ]),
                    "renderPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default render path (<output_dir>/<bodyId>_primitives.png)."
                        ),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options (camera, width, height, background)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "detect_mesh_features",
            description:
                "Crease-ring feature outlines (doors, panels, window returns, recesses) on a raw scan mesh via dihedral-fold-edge detection (OCCTSwiftMesh.Mesh.creaseEdges, OCCTSwiftMesh#28), for meshes where recognize_features (BREP/AAG) cannot operate at all: a scanned/STL body has no B-rep face/edge structure to recognize features against. Meshes the body, welds it (MANDATORY precondition: on unwelded input every edge is a boundary edge and the dihedral angle is undefined, so zero creases are ever found regardless of the body's actual geometry), then chains dihedral-fold edges exceeding minAngleDegrees into closed rings (e.g. a door outline) and open paths (a crease running off an open mesh boundary), largest-first. Y/T junctions where 3+ creases meet split cleanly into separate rings/paths rather than being wandered through arbitrarily; leftover edges that couldn't be chained are counted in unchainedCreaseEdgeCount, never dropped. When segment_mesh_zones has already been run for this body (same mesh state, verified by signature), each ring reports containingZones: the zone id(s) whose triangles are incident to the ring's own vertices, majority first: omitted with a warning if the zone table is stale or the internal weld guard failed, omitted silently (no warning) if no zones are registered for this body at all. Pass includePoints:true (#120) to also return each ring/path's ordered world-coordinate vertex polyline, not just its statistics; edge-level verification (comparing a built solid's edges against the mesh's own crease lines) needs the ordered chain itself. Optional render: the body surface as a neutral translucent grey mesh, plus each ring as its own categorically-colored wireframe overlay with a legend. maxRings' default of 64 is tuned for simple parts; dense feature parts (many-toothed gears, grilles, frame members) commonly produce hundreds of rings/paths, and truncation at the default can make the reported closed/open ring split look unrepresentative; raise maxRings substantially for coverage-style analysis and check the truncation warning.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "bodyId": .object(["type": .string("string")]),
                    "minAngleDegrees": .object([
                        "type": .string("number"), "exclusiveMinimum": .double(0),
                        "maximum": .double(180),
                        "description": .string(
                            "Dihedral fold-angle threshold in degrees; an edge whose two triangles' normals differ by at least this much is a crease. Default 30."
                        ),
                    ]),
                    "maxRings": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on returned rings/paths; the largest (by length) are kept, the rest counted in a warning. Default 64, tuned for simple parts. Dense feature parts (many-toothed gears, grilles, frame members) commonly produce hundreds of rings/paths: measured truncation of 70-99% at the default on such fixtures, which can also make the reported closed/open split look unrepresentative (all-open in the visible top-N while real closed boundaries sit further down the list). If the truncation warning fires, raise this substantially for coverage-style analysis."
                        ),
                    ]),
                    "deflection": .object([
                        "type": .string("number"),
                        "description": .string(
                            "Mesh linear deflection. Default 0.5% of the body's bbox diagonal."),
                    ]),
                    "includePoints": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Include each ring/path's ordered world-coordinate vertex polyline (#120). Default false; ring statistics only."
                        ),
                    ]),
                    "render": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Render the body with each ring overlaid as a categorically-colored wireframe, with a legend. Default true."
                        ),
                    ]),
                    "renderPath": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Override the default render path (<output_dir>/<bodyId>_features.png)."
                        ),
                    ]),
                    "options": .object([
                        "type": .string("object"),
                        "description": .string(
                            "Render options: same shape as render_preview.options (camera, width, height, background)."
                        ),
                    ]),
                ]),
                "required": .array([.string("bodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "measure_vertex_fit",
            description:
                "Exact per-vertex distance table from fromBodyId's own vertices to toBodyId's real BRep geometry (#118): the vertex-fit instrument measure_distance (body-to-body, capped at 32 pairs, 0 for overlapping bodies), measure_deviation (mesh-to-mesh, approximate, no raw per-vertex table), and find_correspondences (only matches toBodyId's topological vertices, a handful on a typical solid) don't provide. Every scene body is stored as BRep (an STL import is a facet shell, one planar face per triangle), so fromBodyId's own Shape.vertices() ARE its mesh corner points; each is measured via exact BRepExtrema (Shape.vertex(at:).distance(to:)) against toBodyId, with the nearest entity KIND (vertex/edge/face) classified via distanceSolutionDetail. Entity index isn't resolved (would multiply the per-vertex cost by toBodyId's face/edge count for a 'nice to have'). Response is mean/rms/max/p95 plus a worst-N table (largest-first, default 20); pass includeAllVertices:true for the full per-vertex table instead. \(ModelUnits.lengths)",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "fromBodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Body whose OWN vertices are measured (typically a mesh/STL import)."),
                    ]),
                    "toBodyId": .object([
                        "type": .string("string"),
                        "description": .string(
                            "Body each vertex is measured against (typically a BRep solid, e.g. a reconstruction)."
                        ),
                    ]),
                    "maxVertices": .object([
                        "type": .string("integer"), "minimum": .int(1),
                        "description": .string(
                            "Cap on vertices measured (stride-subsampled if fromBodyId has more). Default 2000."
                        ),
                    ]),
                    "worstN": .object([
                        "type": .string("integer"), "minimum": .int(0),
                        "description": .string(
                            "Worst-N vertices (by distance, largest-first) included in the response. Default 20."
                        ),
                    ]),
                    "includeAllVertices": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Return every sampled vertex's entry, not just the worst-N. Default false."
                        ),
                    ]),
                ]),
                "required": .array([.string("fromBodyId"), .string("toBodyId")]),
                "additionalProperties": .bool(false),
            ])
        ),
        Tool(
            name: "fit_edge_chain",
            description:
                "Segments an ordered 3D point chain into line and circular-arc runs (#121): per-segment kind, endpoints, unit direction (line) or center/radius/axis/startAngle/endAngle (arc), and fit residuals. A raw STL has no curved edges by construction: an arc exists on the mesh only as a fit over a chain of straight facet edges. fit_primitives/segment_mesh_zones RANSAC-fit SURFACES; nothing upstream fits a circle/arc to an edge chain, which is the gap this closes. The natural source for `points` is detect_mesh_features(includePoints:true)'s per-ring polyline (#120), but any ordered chain works; this tool has no OCCT dependency. Greedy maximal-run segmentation: a window grows while either a line or an arc fits every point within toleranceMm, preferring line (the simpler model) unless the arc fits meaningfully better, so a multi-radius chain (the failure mode a single-circle-only fit collapses into one wrong radius) breaks into separate segments as soon as the current arc's radius stops explaining the next point. closed:true is not yet segmented across the wrap; see the response warnings.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "points": .object([
                        "type": .string("array"),
                        "items": .object([
                            "type": .string("array"), "items": .object(["type": .string("number")]),
                            "minItems": .int(3), "maxItems": .int(3),
                        ]),
                        "minItems": .int(2),
                        "maxItems": .int(2000),
                        "description": .string(
                            "Ordered chain of [x,y,z] world points, e.g. from detect_mesh_features's includePoints:true. Capped at 2000 (segmentation cost grows quadratically with a single unbroken run's length); downsample longer chains first."
                        ),
                    ]),
                    "closed": .object([
                        "type": .string("boolean"),
                        "description": .string(
                            "Whether the chain wraps (last point connects back to first). Not yet segmented across the wrap; see the response warnings. Default false."
                        ),
                    ]),
                    "toleranceMm": .object([
                        "type": .string("number"), "exclusiveMinimum": .double(0),
                        "description": .string(
                            "Max per-point fit residual (model units) for a segment to stay a single line/arc. Default 0.5% of the chain's own bbox diagonal."
                        ),
                    ]),
                ]),
                "required": .array([.string("points")]),
                "additionalProperties": .bool(false),
            ])
        ),
    ]
}

struct ToolCatalog: Encodable {
    let tools: [Tool]
    let count: Int
}

/// Recursively converts an MCP `Value`, the dynamic JSON wrapper, into an `AnyCodable`.
///
/// The members of `add_scene_primitive`'s `params` land in `PrimitiveAnnotation.params` this way.
func toAnyCodable(_ value: Value) -> AnyCodable {
    switch value {
    case .bool(let v): return .bool(v)
    case .int(let v): return .number(Double(v))
    case .double(let v): return .number(v)
    case .string(let v): return .string(v)
    case .array(let arr): return .array(arr.map(toAnyCodable))
    case .object(let o): return .object(o.mapValues(toAnyCodable))
    case .null: return .null
    case .data: return .null  // base64 blobs not used by annotations params
    @unknown default: return .null
    }
}

/// `.robust` unless the caller asks for `"nearest"`: an unrecognised or absent value gets the
/// mode that can't invert a sign silently (#72).
func parseSignMode(_ value: Value?) throws -> DeviationTools.SignMode {
    let raw = try DrawingReadTools.optionalString(value, name: "signMode")
    return raw.flatMap(DeviationTools.SignMode.init(rawValue:)) ?? .robust
}

func parseRenderOptions(_ value: Value?) throws -> RenderPreviewTool.Options {
    var opts = RenderPreviewTool.Options()
    guard let fields = try DrawingReadTools.optionalObject(value, name: "options") else {
        return opts
    }
    let o = ToolArguments(fields, in: "options")
    if let camera = try o.choice("camera", of: RenderPreviewTool.CameraPreset.allCases) {
        opts.camera = camera
    }
    func vec3(_ key: String) throws -> SIMD3<Float>? {
        try o.vector3(key).map { SIMD3<Float>($0) }
    }
    opts.cameraPosition = try vec3("cameraPosition")
    opts.cameraTarget = try vec3("cameraTarget")
    opts.cameraUp = try vec3("cameraUp")
    let side = 1...RenderPreviewTool.maxImageSide
    if let n = try o.int("width", in: side) { opts.width = n }
    if let n = try o.int("height", in: side) { opts.height = n }
    if let mode = try o.choice("displayMode", of: DisplayMode.allCases) {
        opts.displayMode = mode
    }
    if let s = try o.string("background") {
        switch s {
        case "light": opts.background = .light
        case "dark": opts.background = .dark
        case "transparent": opts.background = .transparent
        default: opts.background = .hex(s)
        }
    }
    if let b = try o.bool("renderAnnotations") {
        opts.renderAnnotations = b
    }
    return opts
}

func dispatch(
    callName: String, arguments: [String: Value], extraTools: [ExtraTool] = []
) async -> CallTool.Result {
    if let extra = resolvedExtras(extraTools).first(where: { $0.tool.name == callName }) {
        do {
            return try await extra.handler(arguments)
        } catch {
            return ToolText("\(callName) failed: \(error)", isError: true).asCallToolResult()
        }
    }
    do {
        return try await dispatchBuiltIn(
            callName: callName, arguments: arguments, extraTools: extraTools)
    } catch {
        // An argument that could not be read, found before the tool ran; the error names it.
        return ToolText("\(callName): \(error)", isError: true).asCallToolResult()
    }
}

/// The built-in tool `callName`.
///
/// Throws a `DrawingReadTools.ArgumentError` for an argument of the wrong type or out of range,
/// before the tool runs, so every argument is read through `ToolArguments` and never with a
/// `Value` accessor, which gives nil for a wrong type as it does for an absent argument.
private func dispatchBuiltIn(
    callName: String, arguments: [String: Value], extraTools: [ExtraTool]
) async throws -> CallTool.Result {
    let args = ToolArguments(arguments)
    switch callName {
    case "ping":
        return ToolText("pong").asCallToolResult()

    case "show_bounding_box":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("show_bounding_box requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        return await GapFillerTools.showBoundingBox(
            bodyId: bodyId,
            primitiveId: try args.string("primitiveId")
        ).asCallToolResult()

    case "diff_overlay":
        let since = try args.int("since", in: 1...Int.max) ?? 1
        return await GapFillerTools.diffOverlay(since: since).asCallToolResult()

    case "select_by_feature":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("select_by_feature requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        let kinds = try args.strings("kinds")
        return await GapFillerTools.selectByFeature(bodyId: bodyId, kinds: kinds).asCallToolResult()

    case "add_dimension":
        guard let kindStr = try args.string("kind"),
            let kind = AnnotationsTools.DimensionKind(rawValue: kindStr)
        else {
            return ToolText("add_dimension requires `kind`.", isError: true).asCallToolResult()
        }
        return await AnnotationsTools.addDimension(
            kind: kind,
            anchors: try args.stringMap("anchors") ?? [:],
            label: try args.string("label"),
            showDiameter: try args.bool("showDiameter") ?? false,
            id: try args.string("id")
        ).asCallToolResult()

    case "add_scene_primitive":
        guard let kindStr = try args.string("kind"),
            let kind = AnnotationsTools.PrimitiveKind(rawValue: kindStr)
        else {
            return ToolText("add_scene_primitive requires `kind`.", isError: true)
                .asCallToolResult()
        }
        let params = try args.object("params")
        if let params { try AnnotationsTools.checkParams(params, kind: kind) }
        return await AnnotationsTools.addScenePrimitive(
            kind: kind, params: (params?.values ?? [:]).mapValues(toAnyCodable),
            id: try args.string("id")
        ).asCallToolResult()

    case "remove_scene_annotation":
        guard let id = try args.string("id") else {
            return ToolText("remove_scene_annotation requires `id`.", isError: true)
                .asCallToolResult()
        }
        return await AnnotationsTools.removeSceneAnnotation(id: id).asCallToolResult()

    case "remap_selection":
        let ids = try args.strings("selectionIds")
        let tol = try args.number("toleranceMmFraction") ?? 0.01
        guard let ids, !ids.isEmpty else {
            return ToolText("remap_selection requires `selectionIds` array.", isError: true)
                .asCallToolResult()
        }
        return await RemapTools.remapSelection(
            selectionIds: ids, toleranceMmFraction: tol
        ).asCallToolResult()

    case "find_correspondences":
        let ids = try args.strings("sourceSelectionIds")
        let target = try args.string("targetBodyId")
        let tol = try args.number("toleranceMmFraction") ?? 0.01
        let transformMembers = try args.object("transform")
        if let transformMembers { try CorrespondenceTools.checkTransform(transformMembers) }
        guard let ids, !ids.isEmpty else {
            return ToolText(
                "find_correspondences requires `sourceSelectionIds` array.", isError: true
            ).asCallToolResult()
        }
        guard let targetId = target else {
            return ToolText("find_correspondences requires `targetBodyId`.", isError: true)
                .asCallToolResult()
        }
        // transform is now optional: find_correspondences falls back
        // to provenance metadata (mirror_or_pattern emits this) and
        // then bbox-translation inference when omitted.
        var transform: CorrespondenceTools.TransformHint?
        if let fields = transformMembers?.values {
            do {
                let data = try JSONEncoder().encode(Value.object(fields))
                transform = try JSONDecoder().decode(
                    CorrespondenceTools.TransformHint.self, from: data)
            } catch {
                return ToolText(
                    "transform parse failed: \(error.localizedDescription)",
                    isError: true
                ).asCallToolResult()
            }
        }
        return await CorrespondenceTools.findCorrespondences(
            sourceSelectionIds: ids,
            targetBodyId: targetId,
            transform: transform,
            toleranceMmFraction: tol
        ).asCallToolResult()

    case "list_selections":
        return await RegistryIntrospectionTools.listSelections().asCallToolResult()

    case "clear_selections":
        return await RegistryIntrospectionTools.clearSelections().asCallToolResult()

    case "list_annotations":
        return await RegistryIntrospectionTools.listAnnotations().asCallToolResult()

    case "auto_dimension":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("auto_dimension requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await AutoDimensionTool.autoDimension(
            bodyId: bodyId,
            showDiameter: try args.bool("showDiameter") ?? false
        ).asCallToolResult()

    case "select_topology":
        guard let bodyId = try args.string("bodyId"),
            let kind = try args.string("kind")
        else {
            return ToolText("select_topology requires `bodyId` and `kind`.", isError: true)
                .asCallToolResult()
        }
        let filter = try SelectionTools.Filter.read(arguments["filter"], entity: kind)
        let limit = try TopologyArguments.limit(arguments["limit"])
        return await SelectionTools.selectTopology(
            bodyId: bodyId, kind: kind, filter: filter, limit: limit
        ).asCallToolResult()

    case "get_selection":
        return await SelectionBridgeTools.getSelection().asCallToolResult()

    case "highlight_selection":
        // Read first, so a wrong argument is named and not answered as a missing one.
        let bodyId = try args.string("bodyId")
        let kind = try args.string("kind")
        let index = try args.int("index", in: 0...Int.max)
        let scheme = try args.string("scheme")
        guard let bodyId, let kind, let index, let scheme else {
            return ToolText(
                "highlight_selection requires `bodyId`, `kind`, `index`, and `scheme`.",
                isError: true
            ).asCallToolResult()
        }
        return await SelectionBridgeTools.highlightSelection(
            bodyId: bodyId, kind: kind, index: index, scheme: scheme,
            target: try args.string("target") ?? SelectionBridgeTools.defaultTarget,
            question: try args.string("question"),
            label: try args.string("label"),
            timeoutSeconds: try args.number("timeoutSeconds")
                ?? SelectionBridgeTools.defaultTimeoutSeconds
        ).asCallToolResult()

    case "set_assembly_metadata":
        guard let inputPath = try args.string("inputPath"),
            let outputPath = try args.string("outputPath")
        else {
            return ToolText(
                "set_assembly_metadata requires `inputPath` and `outputPath`.", isError: true
            ).asCallToolResult()
        }
        let scope =
            try args.string("scope")
            .flatMap(AssemblyTools.MetadataScope.init(rawValue:)) ?? .document
        let componentId = try args.int("componentId", in: 0...Int.max).map(Int64.init)
        var meta = AssemblyTools.AssemblyMetadata()
        if let m = try args.object("metadata") {
            meta.title = try m.string("title")
            meta.drawnBy = try m.string("drawnBy")
            meta.material = try m.string("material")
            meta.weight = try m.number("weight")
            meta.revision = try m.string("revision")
            meta.partNumber = try m.string("partNumber")
            if let attrs = try m.stringMap("customAttrs") { meta.customAttrs = attrs }
        }
        return await AssemblyTools.setAssemblyMetadata(
            inputPath: inputPath,
            outputPath: outputPath,
            scope: scope,
            componentId: componentId,
            metadata: meta
        ).asCallToolResult()

    case "check_thickness":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("check_thickness requires `bodyId`.", isError: true).asCallToolResult()
        }
        let density =
            try args.string("samplingDensity")
            .flatMap(EngineeringTools.SamplingDensity.init(rawValue:)) ?? .medium
        return await EngineeringTools.checkThickness(
            bodyId: bodyId,
            minAcceptable: try args.number("minAcceptable"),
            samplingDensity: density
        ).asCallToolResult()

    case "render_preview":
        guard let outputPath = try args.string("outputPath") else {
            return ToolText("render_preview requires `outputPath`.", isError: true)
                .asCallToolResult()
        }
        let ids = try args.strings("bodyIds")
        let opts = try parseRenderOptions(arguments["options"])
        return await RenderPreviewTool.render(
            outputPath: outputPath, bodyIds: ids, options: opts
        ).asCallToolResult()

    case "pick_surface_point":
        let sx = try args.number("screenX")
        let sy = try args.number("screenY")
        guard let sx, let sy else {
            return ToolText("pick_surface_point requires `screenX` and `screenY`.", isError: true)
                .asCallToolResult()
        }
        return await RayPickTool.pickSurfacePoint(
            screenX: sx,
            screenY: sy,
            options: try parseRenderOptions(arguments["options"]),
            id: try args.string("id")
        ).asCallToolResult()

    case "execute_script":
        // Both are read before anything is run.
        let code = try args.string("code")
        let description = try args.string("description")
        guard let code else {
            return ToolText("execute_script requires `code`.", isError: true).asCallToolResult()
        }
        return await ExecuteScriptTool.execute(
            code: code,
            description: description
        ).asCallToolResult()

    case "apply_feature":
        let fields = try args.object("feature")?.values
        guard let bodyId = try args.string("bodyId"),
            let feature = fields.map(Value.object)
        else {
            return ToolText("apply_feature requires `bodyId` and `feature`.", isError: true)
                .asCallToolResult()
        }
        return await FeatureTools.applyFeature(
            bodyId: bodyId,
            feature: feature,
            outputBodyId: try args.string("outputBodyId")
        ).asCallToolResult()

    case "inspect_assembly":
        return await AssemblyTools.inspectAssembly(
            bodyId: try args.string("bodyId"),
            inputPath: try args.string("inputPath"),
            depth: try args.int("depth", in: 0...Int.max)
        ).asCallToolResult()

    case "generate_drawing":
        let specFields = try args.object("spec")?.values
        guard let outputPath = try args.string("outputPath"),
            let spec = specFields.map(Value.object)
        else {
            return ToolText("generate_drawing requires `outputPath` and `spec`.", isError: true)
                .asCallToolResult()
        }
        // Accept either a single `bodyId` or a `bodyIds` array (general-arrangement).
        let one = try args.string("bodyId")
        let ids = try args.strings("bodyIds") ?? one.map { [$0] }
        guard let bodyIds = ids, !bodyIds.isEmpty else {
            return ToolText(
                "generate_drawing requires `bodyId` or a non-empty `bodyIds`.", isError: true
            ).asCallToolResult()
        }
        return await DrawingTools.generateDrawing(
            bodyIds: bodyIds, outputPath: outputPath, spec: spec
        ).asCallToolResult()

    case "read_drawing":
        guard let inputPath = try args.string("inputPath") else {
            return ToolText("read_drawing requires `inputPath`.", isError: true).asCallToolResult()
        }
        do {
            try DrawingReadTools.rejectUnknownArguments(
                arguments, allowed: ["inputPath"] + DrawingReadTools.readSettingNames,
                tool: "read_drawing")
            return await DrawingReadTools.readDrawing(
                inputPath: inputPath, settings: try DrawingReadTools.readSettings(arguments)
            ).asCallToolResult()
        } catch {
            return ToolText("\(error)", isError: true).asCallToolResult()
        }

    case "list_drawing_entities":
        guard let inputPath = try args.string("inputPath") else {
            return ToolText("list_drawing_entities requires `inputPath`.", isError: true)
                .asCallToolResult()
        }
        do {
            try DrawingReadTools.rejectUnknownArguments(
                arguments,
                allowed: ["inputPath", "types", "layers", "rect", "rectMode", "limit", "offset"]
                    + DrawingReadTools.readSettingNames,
                tool: "list_drawing_entities")
            return await DrawingReadTools.listDrawingEntities(
                inputPath: inputPath,
                types: try args.strings("types"),
                layers: try args.strings("layers"),
                rect: try DrawingReadTools.numberList(arguments["rect"], name: "rect"),
                rectMode: try args.string("rectMode"),
                limit: try args.int("limit", in: 1...5000),
                offset: try args.int("offset", in: 0...Int.max),
                settings: try DrawingReadTools.readSettings(arguments)
            ).asCallToolResult()
        } catch {
            return ToolText("\(error)", isError: true).asCallToolResult()
        }

    case "list_drawing_dimensions":
        guard let inputPath = try args.string("inputPath") else {
            return ToolText("list_drawing_dimensions requires `inputPath`.", isError: true)
                .asCallToolResult()
        }
        do {
            try DrawingReadTools.rejectUnknownArguments(
                arguments,
                allowed: ["inputPath", "layers", "kinds", "limit", "offset"]
                    + DrawingReadTools.readSettingNames,
                tool: "list_drawing_dimensions")
            return await DrawingReadTools.listDrawingDimensions(
                inputPath: inputPath,
                layers: try args.strings("layers"),
                kinds: try args.strings("kinds"),
                limit: try args.int("limit", in: 1...5000),
                offset: try args.int("offset", in: 0...Int.max),
                settings: try DrawingReadTools.readSettings(arguments)
            ).asCallToolResult()
        } catch {
            return ToolText("\(error)", isError: true).asCallToolResult()
        }

    case "measure_drawing":
        let drawingPath = try args.string("inputPath")
        let measureName = try args.string("measure")
        guard let inputPath = drawingPath, let measure = measureName else {
            return ToolText("measure_drawing requires `inputPath` and `measure`.", isError: true)
                .asCallToolResult()
        }
        do {
            try DrawingReadTools.rejectUnknownArguments(
                arguments,
                allowed: ["inputPath", "measure", "a", "b", "vertex", "mmPerUnit"]
                    + DrawingReadTools.readSettingNames,
                tool: "measure_drawing")
            // The ends not used by this `measure` are checked as well, not passed over.
            try DrawingReadTools.checkEnd(arguments["a"], name: "a")
            try DrawingReadTools.checkEnd(arguments["b"], name: "b")
            _ = try DrawingReadTools.optionalNumbers(
                arguments["vertex"], name: "vertex", counts: 2...3,
                expected: "a point [x, y] or [x, y, z]")
            return await DrawingReadTools.measureDrawing(
                inputPath: inputPath, measure: measure, a: arguments["a"], b: arguments["b"],
                vertex: DrawingReadTools.present(arguments["vertex"]),
                mmPerUnit: try args.number("mmPerUnit"),
                settings: try DrawingReadTools.readSettings(arguments)
            ).asCallToolResult()
        } catch {
            return ToolText("\(error)", isError: true).asCallToolResult()
        }

    case "get_api_reference":
        let category = try args.string("category") ?? "mcp_tools"
        if category != "mcp_tools" && ToolCatalogSelection.isGiven(arguments) {
            return ToolText(
                "get_api_reference: `tool` and `family` pick tools from category=mcp_tools, "
                    + "not category=\(category).", isError: true
            ).asCallToolResult()
        }
        if category == "mcp_tools" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let selected: [Tool]
            switch ToolCatalogSelection.select(
                from: catalogTools(extraTools: extraTools), arguments: arguments)
            {
            case .success(let tools): selected = tools
            case .failure(let error):
                return ToolText("get_api_reference: \(error)", isError: true).asCallToolResult()
            }
            let payload = ToolCatalog(tools: selected, count: selected.count)
            if let data = try? encoder.encode(payload),
                let str = String(data: data, encoding: .utf8)
            {
                return ToolText(str).asCallToolResult()
            }
            return ToolText("Failed to encode tool catalog.", isError: true).asCallToolResult()
        }
        if category == "script" {
            return ToolText(ScriptReference.text).asCallToolResult()
        }
        return ToolText(
            "OCCTSwift API documentation lives at https://github.com/SecondMouseAU/OCCTSwift; browse the public func declarations there. "
                + "Pass category=\"mcp_tools\" to get this server's live tool catalog as JSON "
                + "(add `tool` or `family` for part of it), "
                + "or category=\"script\" for the API an execute_script script is written against."
        ).asCallToolResult()

    case "get_scene":
        return await CoreTools.getScene().asCallToolResult()

    case "get_script":
        return await CoreTools.getScript().asCallToolResult()

    case "export_model":
        return await CoreTools.exportModel().asCallToolResult()

    case "validate_geometry":
        return await AnalysisTools.validateGeometry(
            bodyId: try args.string("bodyId")
        ).asCallToolResult()

    case "recognize_features":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("recognize_features requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        let kinds = try args.strings("kinds")
        return await AnalysisTools.recognizeFeatures(bodyId: bodyId, kinds: kinds)
            .asCallToolResult()

    case "analyze_clearance":
        let ids = try args.strings("bodyIds")
        let computeContacts = try args.bool("computeContacts") ?? true
        guard let ids, !ids.isEmpty else {
            return ToolText("analyze_clearance requires `bodyIds` array.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.analyzeClearance(
            bodyIds: ids,
            computeContacts: computeContacts
        ).asCallToolResult()

    case "graph_validate":
        guard let path = try args.string("brep_path") else {
            return ToolText("graph_validate requires `brep_path`.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.graphValidate(brepPath: path).asCallToolResult()

    case "graph_compact":
        guard let inP = try args.string("brep_path"),
            let outP = try args.string("output_path")
        else {
            return ToolText("graph_compact requires `brep_path` and `output_path`.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.graphCompact(brepPath: inP, outputPath: outP).asCallToolResult()

    case "graph_dedup":
        guard let inP = try args.string("brep_path"),
            let outP = try args.string("output_path")
        else {
            return ToolText("graph_dedup requires `brep_path` and `output_path`.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.graphDedup(brepPath: inP, outputPath: outP).asCallToolResult()

    case "feature_recognize":
        guard let path = try args.string("brep_path") else {
            return ToolText("feature_recognize requires `brep_path`.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.featureRecognize(brepPath: path).asCallToolResult()

    case "graph_select":
        guard let path = try args.string("brep_path"),
            let query = try args.string("query")
        else {
            return ToolText("graph_select requires `brep_path` and `query`.", isError: true)
                .asCallToolResult()
        }
        return await AnalysisTools.graphSelect(
            brepPath: path,
            query: query,
            face: try args.int("face", in: 0...Int.max),
            edge: try args.int("edge", in: 0...Int.max),
            vertex: try args.int("vertex", in: 0...Int.max),
            edgeClass: try args.string("class")
        ).asCallToolResult()

    case "graph_ml":
        guard let path = try args.string("brep_path") else {
            return ToolText("graph_ml requires `brep_path`.", isError: true).asCallToolResult()
        }
        return await AnalysisTools.graphML(
            brepPath: path,
            description: try args.string("description")
        ).asCallToolResult()

    case "remove_body":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("remove_body requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await SceneTools.removeBody(bodyId: bodyId).asCallToolResult()

    case "clear_scene":
        let keepHistory = try args.bool("keepHistory") ?? false
        return await SceneTools.clearScene(keepHistory: keepHistory).asCallToolResult()

    case "rename_body":
        guard let bodyId = try args.string("bodyId"),
            let newBodyId = try args.string("newBodyId")
        else {
            return ToolText("rename_body requires `bodyId` and `newBodyId`.", isError: true)
                .asCallToolResult()
        }
        return await SceneTools.renameBody(bodyId: bodyId, newBodyId: newBodyId).asCallToolResult()

    case "set_appearance":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("set_appearance requires `bodyId`.", isError: true).asCallToolResult()
        }
        let update = SceneTools.AppearanceUpdate(
            color: try args.numbers("color")?.map { Float($0) },
            opacity: try args.number("opacity").map { Float($0) },
            roughness: try args.number("roughness").map { Float($0) },
            metallic: try args.number("metallic").map { Float($0) },
            name: try args.string("name")
        )
        return await SceneTools.setAppearance(bodyId: bodyId, update: update).asCallToolResult()

    case "compute_metrics":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("compute_metrics requires `bodyId`.", isError: true).asCallToolResult()
        }
        let metricsArr = try args.strings("metrics")
        let metrics: Set<String>? = metricsArr.flatMap { $0.isEmpty ? nil : Set($0) }
        return await IntrospectionTools.computeMetrics(bodyId: bodyId, metrics: metrics)
            .asCallToolResult()

    case "query_topology":
        guard let bodyId = try args.string("bodyId"),
            let entity = try args.string("entity")
        else {
            return ToolText("query_topology requires `bodyId` and `entity`.", isError: true)
                .asCallToolResult()
        }
        var relations = IntrospectionTools.FaceRelations()
        relations.includeNeighbors = try args.bool("includeNeighbors") ?? false
        relations.neighborLimit =
            try args.int("neighborLimit", in: 1...Int.max) ?? relations.neighborLimit
        relations.oppositeFaces = try args.bool("oppositeFaces") ?? false
        relations.oppositeMethod =
            try args.string("oppositeMethod") ?? relations.oppositeMethod
        relations.maxUnlimitedFaces =
            try args.int("maxUnlimitedFaces", in: 0...Int.max) ?? relations.maxUnlimitedFaces
        let indices: [Int]?
        switch TopologyIndexSelection.read(
            index: arguments["index"], indices: arguments["indices"], filter: arguments["filter"],
            limit: arguments["limit"])
        {
        case .success(let read): indices = read
        case .failure(let error): throw error
        }
        // After the `index` / `indices` read, so a list given with a bad `filter` or `limit` is
        // still reported as the conflict it is. `body` is a kind only select_topology takes:
        // leave it to the unknown-entity error.
        let filter = try IntrospectionTools.TopologyFilter.read(
            arguments["filter"], entity: entity == "body" ? nil : entity)
        let limit = try TopologyArguments.limit(arguments["limit"])
        return await IntrospectionTools.queryTopology(
            bodyId: bodyId, entity: entity, filter: filter, limit: limit, relations: relations,
            indices: indices
        ).asCallToolResult()

    case "measure_distance":
        let fromRef = try args.string("from")
        let toRef = try args.string("to")
        let fromId = try args.string("fromBodyId")
        let toId = try args.string("toBodyId")
        let computeContacts = try args.bool("computeContacts") ?? false
        guard fromRef != nil || fromId != nil, toRef != nil || toId != nil else {
            return ToolText(
                "measure_distance requires `fromBodyId` or `from`, and `toBodyId` or `to`.",
                isError: true
            ).asCallToolResult()
        }
        return await IntrospectionTools.measureDistance(
            fromBodyId: fromId, toBodyId: toId, from: fromRef, to: toRef,
            computeContacts: computeContacts
        ).asCallToolResult()

    case "measure_deviation":
        guard let fromId = try args.string("fromBodyId"),
            let toId = try args.string("toBodyId")
        else {
            return ToolText(
                "measure_deviation requires `fromBodyId` and `toBodyId`.", isError: true
            ).asCallToolResult()
        }
        return await DeviationTools.measureDeviation(
            fromBodyId: fromId, toBodyId: toId, deflection: try args.number("deflection"),
            maxSamples: try args.int("maxSamples", in: 1...Int.max) ?? 20_000,
            sectionAxis: try args.vector3("sectionAxis"),
            sectionCount: try args.int("sections", in: 2...DrawingReadTools.maxCount) ?? 0,
            signMode: try parseSignMode(arguments["signMode"])
        ).asCallToolResult()

    case "deviation_histogram":
        guard let fromId = try args.string("fromBodyId"),
            let refId = try args.string("referenceBodyId")
        else {
            return ToolText(
                "deviation_histogram requires `fromBodyId` and `referenceBodyId`.", isError: true
            ).asCallToolResult()
        }
        return await DeviationHistogramTool.deviationHistogram(
            fromBodyId: fromId,
            referenceBodyId: refId,
            deflection: try args.number("deflection"),
            bins: try args.int("bins", in: 1...DrawingReadTools.maxCount) ?? 40,
            maxSamples: try args.int("maxSamples", in: 1...Int.max) ?? 50_000,
            tolerance: try args.number("tolerance"),
            signMode: try parseSignMode(arguments["signMode"]),
            outputPath: try args.string("outputPath")
        ).asCallToolResult()

    case "cross_section_compare":
        let fromBody = try args.string("fromBodyId")
        let referenceBody = try args.string("referenceBodyId")
        let sweep = try args.vector3("axis")
        guard let fromId = fromBody, let refId = referenceBody, let axis = sweep else {
            return ToolText(
                "cross_section_compare requires `fromBodyId`, `referenceBodyId`, and `axis` [x,y,z].",
                isError: true
            ).asCallToolResult()
        }
        return await CrossSectionCompareTool.crossSectionCompare(
            fromBodyId: fromId,
            referenceBodyId: refId,
            axis: axis,
            stations: try args.int("stations", in: 1...DrawingReadTools.maxCount) ?? 12,
            through: try args.vector3("through"),
            deflection: try args.number("deflection"),
            outerEnvelope: try args.bool("outerEnvelope") ?? true,
            outputDir: try args.string("outputDir"),
            imagePrefix: try args.string("imagePrefix") ?? "section"
        ).asCallToolResult()

    case "symmetric_difference_volume":
        guard let fromId = try args.string("fromBodyId"),
            let refId = try args.string("referenceBodyId")
        else {
            return ToolText(
                "symmetric_difference_volume requires `fromBodyId` and `referenceBodyId`.",
                isError: true
            ).asCallToolResult()
        }
        return await SymmetricDifferenceTools.symmetricDifferenceVolume(
            fromBodyId: fromId,
            referenceBodyId: refId,
            deflection: try args.number("deflection"),
            maxSamples: try args.int(
                "maxSamples", in: 1...SymmetricDifferenceTools.maxRequestedSamples)
                ?? SymmetricDifferenceTools.defaultMaxSamples
        ).asCallToolResult()

    case "signed_deviation_heatmap":
        guard let fromId = try args.string("fromBodyId"),
            let refId = try args.string("referenceBodyId"),
            let outputPath = try args.string("outputPath")
        else {
            return ToolText(
                "signed_deviation_heatmap requires `fromBodyId`, `referenceBodyId`, and `outputPath`.",
                isError: true
            ).asCallToolResult()
        }
        return await HeatmapTools.signedDeviationHeatmap(
            fromBodyId: fromId,
            referenceBodyId: refId,
            outputPath: outputPath,
            deflection: try args.number("deflection"),
            bands: try args.int("bands", in: 1...DrawingReadTools.maxCount) ?? 11,
            clamp: try args.number("clamp"),
            signMode: try parseSignMode(arguments["signMode"]),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "overlay_render":
        guard let solidId = try args.string("solidBodyId"),
            let meshId = try args.string("meshBodyId"),
            let outputPath = try args.string("outputPath")
        else {
            return ToolText(
                "overlay_render requires `solidBodyId`, `meshBodyId`, and `outputPath`.",
                isError: true
            ).asCallToolResult()
        }
        return await HeatmapTools.overlayRender(
            solidBodyId: solidId,
            meshBodyId: meshId,
            outputPath: outputPath,
            transparency: try args.number("transparency") ?? 0.5,
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "transform_body":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("transform_body requires `bodyId`.", isError: true).asCallToolResult()
        }
        var opts = ConstructionTools.TransformOptions()
        opts.translate = try args.vector3("translate")
        if let axisAngle = try args.vector4("rotateAxisAngle") {
            opts.rotateAxisAngle = (SIMD3(axisAngle.x, axisAngle.y, axisAngle.z), axisAngle.w)
        }
        opts.rotateEulerXyz = try args.vector3("rotateEulerXyz")
        opts.scale = try args.number("scale")
        opts.inPlace = try args.bool("inPlace")
        opts.outputBodyId = try args.string("outputBodyId")
        return await ConstructionTools.transformBody(bodyId: bodyId, options: opts)
            .asCallToolResult()

    case "boolean_op":
        guard let opStr = try args.string("op"),
            let op = ConstructionTools.BooleanOp(rawValue: opStr),
            let a = try args.string("aBodyId"),
            let b = try args.string("bBodyId")
        else {
            return ToolText("boolean_op requires `op`, `aBodyId`, `bBodyId`.", isError: true)
                .asCallToolResult()
        }
        return await ConstructionTools.booleanOp(
            op: op,
            aBodyId: a, bBodyId: b,
            outputBodyId: try args.string("outputBodyId"),
            removeInputs: try args.bool("removeInputs") ?? false
        ).asCallToolResult()

    case "mirror_or_pattern":
        guard let bodyId = try args.string("bodyId"),
            let kindStr = try args.string("kind"),
            let kind = ConstructionTools.PatternKind(rawValue: kindStr)
        else {
            return ToolText("mirror_or_pattern requires `bodyId` and `kind`.", isError: true)
                .asCallToolResult()
        }
        var p = ConstructionTools.PatternParams()
        if let params = try args.object("params") {
            p.planeOrigin = try params.vector3("planeOrigin")
            p.planeNormal = try params.vector3("planeNormal")
            p.direction = try params.vector3("direction")
            p.spacing = try params.number("spacing")
            p.count = try params.int("count", in: 1...DrawingReadTools.maxCount)
            p.axisOrigin = try params.vector3("axisOrigin")
            p.axisDirection = try params.vector3("axisDirection")
            p.totalCount = try params.int("totalCount", in: 1...DrawingReadTools.maxCount)
            p.totalAngle = try params.number("totalAngle")
        }
        // `outputBodyIdPrefix` is the Node server's name for the same argument (#387).
        let outputBodyId = try IDArguments.oneSpelling(
            try args.string("outputBodyId"), try args.string("outputBodyIdPrefix"),
            argument: "outputBodyId", olderArgument: "outputBodyIdPrefix")
        return await ConstructionTools.mirrorOrPattern(
            bodyId: bodyId, kind: kind, params: p,
            outputBodyId: outputBodyId
        ).asCallToolResult()

    case "generate_mesh":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("generate_mesh requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await MeshTools.generateMesh(
            bodyId: bodyId,
            linearDeflection: try args.number("linearDeflection") ?? 0.1,
            angularDeflection: try args.number("angularDeflection") ?? 0.5,
            returnGeometry: try args.bool("returnGeometry") ?? false,
            outputPath: try args.string("outputPath")
        ).asCallToolResult()

    case "simplify_mesh":
        guard let bodyId = try args.string("bodyId"),
            let outputPath = try args.string("outputPath")
        else {
            return ToolText("simplify_mesh requires `bodyId` and `outputPath`.", isError: true)
                .asCallToolResult()
        }
        return await MeshTools.simplifyMesh(
            bodyId: bodyId, outputPath: outputPath,
            targetTriangleCount: try args.int("targetTriangleCount", in: 1...Int.max),
            targetReduction: try args.number("targetReduction"),
            preserveBoundary: try args.bool("preserveBoundary") ?? true,
            preserveTopology: try args.bool("preserveTopology") ?? true,
            maxHausdorffDistance: try args.number("maxHausdorffDistance"),
            linearDeflection: try args.number("linearDeflection") ?? 0.1,
            angularDeflection: try args.number("angularDeflection") ?? 0.5
        ).asCallToolResult()

    case "heal_shape":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("heal_shape requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await HealingTools.healShape(
            bodyId: bodyId,
            outputBodyId: try args.string("outputBodyId")
        ).asCallToolResult()

    case "read_brep":
        guard let inputPath = try args.string("inputPath") else {
            return ToolText("read_brep requires `inputPath`.", isError: true).asCallToolResult()
        }
        return await IOTools.readBrep(
            inputPath: inputPath,
            bodyId: try args.string("bodyId"),
            color: try args.numbers("color")?.map { Float($0) },
            allowInvalid: try args.bool("allowInvalid") ?? false
        ).asCallToolResult()

    case "import_file":
        guard let inputPath = try args.string("inputPath") else {
            return ToolText("import_file requires `inputPath`.", isError: true).asCallToolResult()
        }
        let format =
            try args.string("format").flatMap(IOTools.ImportFormat.init(rawValue:)) ?? .auto
        return await IOTools.importFile(
            inputPath: inputPath,
            format: format,
            idPrefix: try args.string("idPrefix") ?? "imported",
            allowInvalid: try args.bool("allowInvalid") ?? false
        ).asCallToolResult()

    case "export_scene":
        guard let formatStr = try args.string("format"),
            let format = IOTools.ExportFormat(rawValue: formatStr),
            let outputPath = try args.string("outputPath")
        else {
            return ToolText("export_scene requires `format` and `outputPath`.", isError: true)
                .asCallToolResult()
        }
        let ids = try args.strings("bodyIds")
        return await IOTools.exportScene(format: format, outputPath: outputPath, bodyIds: ids)
            .asCallToolResult()

    case "compare_versions":
        let since = try args.int("since", in: 1...Int.max) ?? 1
        return await SceneTools.compareVersions(since: since).asCallToolResult()

    case "reconstruct_get_graph":
        return await ReconstructTools.getGraph(
            sessionId: try args.string("sessionId"),
            bodyId: try args.string("bodyId")
        ).asCallToolResult()

    case "reconstruct_set_decision":
        guard let sessionId = try args.string("sessionId"),
            let node = try args.string("node")
        else {
            return ToolText(
                "reconstruct_set_decision requires `sessionId` and `node`.", isError: true
            ).asCallToolResult()
        }
        return await ReconstructTools.setDecision(
            sessionId: sessionId,
            node: node,
            decidedBy: try args.string("decidedBy"),
            accepted: try args.bool("accepted")
        ).asCallToolResult()

    case "reconstruct_force_fit":
        guard let sessionId = try args.string("sessionId"),
            let node = try args.string("node"),
            let surfaceType = try args.string("surfaceType")
        else {
            return ToolText(
                "reconstruct_force_fit requires `sessionId`, `node`, and `surfaceType`.",
                isError: true
            ).asCallToolResult()
        }
        return await ReconstructTools.forceFit(
            sessionId: sessionId, node: node, surfaceType: surfaceType
        ).asCallToolResult()

    case "reconstruct_confirm_instances":
        let session = try args.string("sessionId")
        let cluster = try args.string("clusterId")
        let members = try args.strings("nodes")
        let confirmed = try args.bool("confirmed") ?? true
        guard let sessionId = session, let clusterId = cluster, let nodes = members,
            !nodes.isEmpty
        else {
            return ToolText(
                "reconstruct_confirm_instances requires `sessionId`, `clusterId`, and a non-empty `nodes` array.",
                isError: true
            ).asCallToolResult()
        }
        return await ReconstructTools.confirmInstances(
            sessionId: sessionId,
            clusterId: clusterId,
            nodes: nodes,
            confirmed: confirmed
        ).asCallToolResult()

    case "reconstruct_export_session":
        guard let sessionId = try args.string("sessionId") else {
            return ToolText("reconstruct_export_session requires `sessionId`.", isError: true)
                .asCallToolResult()
        }
        return await ReconstructTools.exportSession(
            sessionId: sessionId, path: try args.string("path")
        ).asCallToolResult()

    case "reconstruct_import_session":
        guard let path = try args.string("path") else {
            return ToolText("reconstruct_import_session requires `path`.", isError: true)
                .asCallToolResult()
        }
        return await ReconstructTools.importSession(
            path: path, sessionId: try args.string("sessionId")
        ).asCallToolResult()

    case "segment_mesh_zones":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("segment_mesh_zones requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        return await MeshZoneTools.segmentMeshZones(
            bodyId: bodyId,
            maxDihedralDegrees: try args.number("maxDihedralDegrees") ?? 20,
            mergeToleranceMm: try args.number("mergeToleranceMm"),
            minRegionTriangles: try args.int("minRegionTriangles", in: 1...Int.max) ?? 8,
            maxZones: try args.int("maxZones", in: 1...Int.max) ?? 64,
            deflection: try args.number("deflection"),
            registerZones: try args.bool("registerZones") ?? false,
            registerCap: try args.int("registerCap", in: 0...Int.max) ?? 32,
            render: try args.bool("render") ?? true,
            renderPath: try args.string("renderPath"),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "zone_continuity_sweep":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("zone_continuity_sweep requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        return await ZoneSweepTool.zoneContinuitySweep(
            bodyId: bodyId,
            zoneId: try args.string("zoneId"),
            axis: try args.vector3("axis"),
            stations: try args.int("stations", in: 2...DrawingReadTools.maxCount) ?? 32,
            toleranceMm: try args.number("toleranceMm") ?? 0.5,
            lateralToleranceMm: try args.number("lateralToleranceMm"),
            deflection: try args.number("deflection"),
            render: try args.bool("render") ?? true,
            renderPath: try args.string("renderPath"),
            chart: try args.bool("chart") ?? false,
            chartPath: try args.string("chartPath"),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "list_zones":
        return await RegistryIntrospectionTools.listZones(bodyId: try args.string("bodyId"))
            .asCallToolResult()

    case "clear_zones":
        return await RegistryIntrospectionTools.clearZones(bodyId: try args.string("bodyId"))
            .asCallToolResult()

    case "mesh_diagnose":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("mesh_diagnose requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await MeshDiagnoseTools.meshDiagnose(
            bodyId: bodyId,
            deflection: try args.number("deflection"),
            weldToleranceMm: try args.number("weldToleranceMm") ?? 0
        ).asCallToolResult()

    case "mesh_thickness":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("mesh_thickness requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await MeshThicknessTools.meshThickness(
            bodyId: bodyId,
            maxSamples: try args.int("maxSamples", in: 1...Int.max) ?? 2000,
            deflection: try args.number("deflection"),
            thresholdMm: try args.number("thresholdMm"),
            coneAngleDegrees: try args.number("coneAngleDegrees") ?? 0,
            chart: try args.bool("chart") ?? false,
            chartPath: try args.string("chartPath")
        ).asCallToolResult()

    case "detect_symmetry":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("detect_symmetry requires `bodyId`.", isError: true).asCallToolResult()
        }
        return await SymmetryTools.detectSymmetry(
            bodyId: bodyId,
            maxSamples: try args.int("maxSamples", in: 1...Int.max) ?? 2000,
            toleranceMm: try args.number("toleranceMm") ?? 0.5,
            deflection: try args.number("deflection")
        ).asCallToolResult()

    case "align_bodies":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("align_bodies requires `bodyId`.", isError: true).asCallToolResult()
        }
        guard let referenceBodyId = try args.string("referenceBodyId") else {
            return ToolText("align_bodies requires `referenceBodyId`.", isError: true)
                .asCallToolResult()
        }
        // An unrecognized mode must error, not silently fall back to bestFit: MCP clients don't
        // reliably validate the schema's enum, and the description itself names deferred modes
        // (localBestFit / 3-2-1 / RPS) a caller could plausibly try.
        let mode: AlignTools.Mode
        if let modeString = try args.string("mode") {
            guard let parsed = AlignTools.Mode(rawValue: modeString) else {
                return ToolText(
                    "align_bodies: unknown mode \"\(modeString)\". Valid modes: \"bestFit\" (default), \"preAlign\". "
                        + "localBestFit / 3-2-1 / RPS-datum alignment are not implemented yet.",
                    isError: true
                ).asCallToolResult()
            }
            mode = parsed
        } else {
            mode = .bestFit
        }
        return await AlignTools.alignBodies(
            bodyId: bodyId,
            referenceBodyId: referenceBodyId,
            mode: mode,
            maxSamples: try args.int("maxSamples", in: 1...Int.max) ?? 2000,
            trimFraction: try args.number("trimFraction") ?? 0.1,
            correspondenceDistanceCapMm: try args.number("correspondenceDistanceCapMm"),
            maxIterations: try args.int("maxIterations", in: 0...Int.max) ?? 50,
            deflection: try args.number("deflection"),
            apply: try args.bool("apply") ?? false
        ).asCallToolResult()

    case "mesh_curvature":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("mesh_curvature requires `bodyId`.", isError: true).asCallToolResult()
        }
        // Same #106 convention as align_bodies' `mode`: an unrecognized colorBy must error,
        // naming the valid values, not silently fall back to the default.
        let colorBy: MeshCurvatureTools.ColorBy
        if let colorByString = try args.string("colorBy") {
            guard let parsed = MeshCurvatureTools.ColorBy(rawValue: colorByString) else {
                let valid = MeshCurvatureTools.ColorBy.allCases.map { "\"\($0.rawValue)\"" }.joined(
                    separator: ", ")
                return ToolText(
                    "mesh_curvature: unknown colorBy \"\(colorByString)\". Valid values: \(valid).",
                    isError: true
                ).asCallToolResult()
            }
            colorBy = parsed
        } else {
            colorBy = .mean
        }
        return await MeshCurvatureTools.meshCurvature(
            bodyId: bodyId,
            deflection: try args.number("deflection"),
            colorBy: colorBy,
            clampPercentile: try args.number("clampPercentile") ?? 0.95,
            render: try args.bool("render") ?? true,
            renderPath: try args.string("renderPath"),
            chart: try args.bool("chart") ?? false,
            chartPath: try args.string("chartPath"),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "detect_mesh_features":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("detect_mesh_features requires `bodyId`.", isError: true)
                .asCallToolResult()
        }
        // Dispatch-level guard (the #106 convention): an invalid minAngleDegrees must error here
        // too, not just inside the tool function: this is the layer an MCP client's own schema
        // validation can be bypassed at.
        let minAngle = try args.number("minAngleDegrees") ?? 30
        guard minAngle > 0, minAngle <= 180 else {
            return ToolText(
                "detect_mesh_features: minAngleDegrees must be in (0, 180].", isError: true
            ).asCallToolResult()
        }
        return await MeshFeatureTools.detectMeshFeatures(
            bodyId: bodyId,
            minAngleDegrees: minAngle,
            maxRings: try args.int("maxRings", in: 1...Int.max) ?? 64,
            deflection: try args.number("deflection"),
            includePoints: try args.bool("includePoints") ?? false,
            render: try args.bool("render") ?? true,
            renderPath: try args.string("renderPath"),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "fit_primitives":
        guard let bodyId = try args.string("bodyId") else {
            return ToolText("fit_primitives requires `bodyId`.", isError: true).asCallToolResult()
        }
        // Same #106 convention as align_bodies' `mode` / mesh_curvature's `colorBy`: an
        // unrecognized strategy must error, naming the valid values, not silently fall back.
        let strategy: FitPrimitivesTools.Strategy
        if let strategyString = try args.string("strategy") {
            guard let parsed = FitPrimitivesTools.Strategy(rawValue: strategyString) else {
                let valid = FitPrimitivesTools.Strategy.allCases.map { "\"\($0.rawValue)\"" }
                    .joined(separator: ", ")
                return ToolText(
                    "fit_primitives: unknown strategy \"\(strategyString)\". Valid values: \(valid).",
                    isError: true
                ).asCallToolResult()
            }
            strategy = parsed
        } else {
            strategy = .ransac
        }
        return await FitPrimitivesTools.fitPrimitives(
            bodyId: bodyId,
            zoneId: try args.string("zoneId"),
            strategy: strategy,
            inlierEpsilonMm: try args.number("inlierEpsilonMm"),
            minSupportTriangles: try args.int("minSupportTriangles", in: 1...Int.max),
            maxPrimitives: try args.int("maxPrimitives", in: 0...Int.max),
            deflection: try args.number("deflection"),
            render: try args.bool("render") ?? true,
            renderPath: try args.string("renderPath"),
            options: try parseRenderOptions(arguments["options"])
        ).asCallToolResult()

    case "measure_vertex_fit":
        guard let fromId = try args.string("fromBodyId"),
            let toId = try args.string("toBodyId")
        else {
            return ToolText(
                "measure_vertex_fit requires `fromBodyId` and `toBodyId`.", isError: true
            ).asCallToolResult()
        }
        return await VertexFitTools.measureVertexFit(
            fromBodyId: fromId, toBodyId: toId,
            maxVertices: try args.int("maxVertices", in: 1...Int.max) ?? 2000,
            worstN: try args.int("worstN", in: 0...Int.max) ?? 20,
            includeAllVertices: try args.bool("includeAllVertices") ?? false
        ).asCallToolResult()

    case "fit_edge_chain":
        guard let points = try args.points("points"), points.count >= 2 else {
            return ToolText(
                "fit_edge_chain requires `points`: an array of at least 2 [x,y,z] triples.",
                isError: true
            ).asCallToolResult()
        }
        return await EdgeChainFitTools.fitEdgeChain(
            points: points,
            closed: try args.bool("closed") ?? false,
            toleranceMm: try args.number("toleranceMm")
        ).asCallToolResult()

    default:
        return ToolText("Unknown tool: \(callName)", isError: true).asCallToolResult()
    }
}
