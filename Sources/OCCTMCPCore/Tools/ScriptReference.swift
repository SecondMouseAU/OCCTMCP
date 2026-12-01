// ScriptReference: the answer to get_api_reference(category: "script")
// (SecondMouseAU/OCCTMCP#299), the API an execute_script author writes against.
//
// Before this the category fell through to a link to the OCCTSwift repository, so a script was
// written from memory of `ScriptContext`. The text below is taken from what is on disk: the
// template in okf/references/script-template.md, the run rules in okf/components/execute-script.md,
// and `ScriptContext.swift` and `Manifest.swift` in the pinned OCCTSwiftScripts checkout. It lists
// ScriptHarness only. OCCTSwift's own API is not copied here: it moves with every kernel release,
// and a copy would be the stale reference this category replaces.

/// The `script` category of `get_api_reference`.
enum ScriptReference {
    /// The OCCTSwiftScripts release whose `ScriptContext` the text was checked against.
    ///
    /// A test holds it equal to `ExecuteScriptTool.scriptsPin`, so moving the pin fails that test
    /// until someone reads the new `ScriptContext.swift` against the text.
    static let checkedAgainst = "1.7.1"

    /// The answer, as plain text.
    static let text = """
        execute_script API: what ScriptHarness (OCCTSwiftScripts \(checkedAgainst)) provides.

        A script is the whole of main.swift in a Swift 6 package that depends on the ScriptHarness \
        product. It builds geometry with OCCTSwift, adds each shape to a ScriptContext and calls \
        emit() last. OCCTSwift's own API (Shape, Wire, Edge, curves, surfaces and the rest) is \
        documented in https://github.com/SecondMouseAU/OCCTSwift and is not listed here.

        TEMPLATE
        import OCCTSwift
        import ScriptHarness

        let ctx = ScriptContext()
        let C = ScriptContext.Colors.self

        guard let box = Shape.box(width: 10, height: 10, depth: 10) else {
            throw ScriptError.message("box failed")
        }

        try ctx.add(box, id: "cube", color: C.steel, name: "Cube")
        try ctx.emit(description: "10 mm steel cube")

        ScriptContext (final class)
        init(exportSTEP: Bool = true, metadata: ManifestMetadata? = nil, outputDirectory: URL? = nil)
          Leave outputDirectory out. This server points the output at a private stage directory \
        (OCCTSWIFT_OUTPUT_DIR), so a script never names one.
        add(_ shape: Shape, id: String? = nil, color: [Float]? = nil, name: String? = nil, \
        roughness: Float? = nil, metallic: Float? = nil) throws
          Adds one body and writes its BREP at once. id defaults to "body-N", N being the number \
        of bodies added so far. color is [r, g, b, a], each 0 to 1.
        add(_ wire: Wire, id: String? = nil, color: [Float]? = nil, name: String? = nil) throws
        add(_ edge: Edge, id: String? = nil, color: [Float]? = nil, name: String? = nil) throws
          A wire or an edge is added as a wireframe body.
        addCompound(_ shapes: [Shape], id: String? = nil, color: [Float]? = nil, \
        name: String? = nil) throws
          Adds the shapes as one compound body.
        addGraph(_ graph: BRepGraph, id: String? = nil, sourceBodyId: String? = nil, \
        sqlite: Bool = true, shape: Shape? = nil) throws
        addGraphsForAllShapes(sqlite: Bool = true) throws
          Writes a topology graph as JSON (and SQLite unless sqlite is false), for one graph or for \
        every shape added so far.
        fail(_ message: String) throws
          Marks the run failed: the execute_script call fails and the scene is left as it was.
        emit(description: String? = nil) throws
          Call it last. Writes manifest.json, and output.step (every body as one STEP file) unless \
        exportSTEP is false. A script that never calls emit() succeeds, says it wrote no manifest \
        and changes nothing.

        ScriptContext.Colors: red, green, blue, yellow, orange, purple, cyan, white, gray, steel, \
        brass, copper. Each is a [Float] of r, g, b, a.

        ManifestMetadata(name:, revision:, dateCreated:, dateModified:, source:, tags:, notes:) \
        passed as metadata to ScriptContext(metadata:) is stored in the manifest.

        ScriptError: throw ScriptError.message("...") for your own failure. add (a wire or an \
        edge) and addCompound throw ScriptError.conversionFailed(String) when the conversion fails.

        WHAT THE SERVER DOES WITH A RUN
        By default a clean run replaces the scene with the bodies the script added: earlier \
        bodies are removed (a host that embeds this server can promote the output its own way). \
        A script that fails to compile, exits non-zero or calls ctx.fail(_:) leaves the scene as \
        it was. The first call builds the workspace and takes 60 seconds or more; later calls \
        take a second or two. get_script returns the last source.

        OCCTSwift NOTES
        Fallible factories return optionals: unwrap with guard let, never force-unwrap.
        Boolean operators on Shape: a - b subtracts, a + b unions, a & b intersects.
        Lengths are model units; the examples draw in millimetres.
        """
}
