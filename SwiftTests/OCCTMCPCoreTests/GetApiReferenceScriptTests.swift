// get_api_reference(category: "script") answers with the execute_script API
// (SecondMouseAU/OCCTMCP#299). Before it, every category but mcp_tools answered with a link to the
// OCCTSwift repository, so a script was written from memory of ScriptContext. The answer is
// hand-written text, so these tests hold it to the real ScriptContext in two ways: every call it
// names is made against the real type here (a rename fails to compile), and the behaviours it
// states (the default id, the STEP file, the failure marker) are read back from disk.

import Foundation
import MCP
import OCCTSwift
import ScriptHarness
import Testing

@testable import OCCTMCPCore

@Suite("get_api_reference script category (SecondMouseAU/OCCTMCP#299)", .serialized)
struct GetApiReferenceScriptTests {

    /// The size the answer must stay under, in UTF-8 bytes.
    ///
    /// The `mcp_tools` answer is over 100 KB and a client saved it to a file instead of showing
    /// it (SecondMouseAU/OCCTMCP#299); this answer is a few KB, and 8 KB leaves room to grow
    /// without ever approaching that.
    static let sizeLimitBytes = 8 * 1024

    func scriptAnswer() async throws -> String {
        let result = await dispatch(
            callName: "get_api_reference", arguments: ["category": .string("script")])
        #expect(result.isError != true)
        guard case .text(let text, _, _) = result.content.first else {
            Issue.record("expected a text content block")
            return ""
        }
        return text
    }

    func tempDirectory() throws -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-scriptref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - the answer

    @Test("category script answers with the script API, not a pointer to the OCCTSwift repository")
    func answersWithTheScriptAPI() async throws {
        let text = try await scriptAnswer()
        #expect(!text.isEmpty)
        for name in [
            "ScriptContext", "ScriptHarness", "emit(description:", "add(_ shape: Shape",
            "addCompound", "addGraph", "fail(_ message: String)", "ScriptContext.Colors",
            "ScriptError.message", "conversionFailed", "OCCTSWIFT_OUTPUT_DIR",
            "import OCCTSwift", "import ScriptHarness", "let ctx = ScriptContext()",
            "try ctx.emit(description:", "guard let",
        ] {
            #expect(text.contains(name), "the script answer lost \(name)")
        }
        // The control for the negative: the old pointer answer is a different text.
        let pointer = await dispatch(
            callName: "get_api_reference", arguments: ["category": .string("primitives")])
        guard case .text(let pointerText, _, _) = pointer.content.first else {
            Issue.record("expected a text content block")
            return
        }
        #expect(pointerText != text, "script must not fall through to the pointer answer")
        #expect(!text.contains("browse the public func declarations"))
    }

    @Test("the script answer stays under the size limit, and the limit is far below mcp_tools")
    func scriptAnswerIsSmall() async throws {
        let text = try await scriptAnswer()
        let size = text.utf8.count
        #expect(size > 1000, "an answer this short cannot hold the API (\(size) bytes)")
        #expect(size <= Self.sizeLimitBytes, "script answer is \(size) bytes")

        let catalog = await dispatch(callName: "get_api_reference", arguments: [:])
        guard case .text(let catalogText, _, _) = catalog.content.first else {
            Issue.record("expected a text content block")
            return
        }
        #expect(catalogText.utf8.count > 10 * Self.sizeLimitBytes, "the control: mcp_tools is big")
    }

    @Test("the script answer was checked against the OCCTSwiftScripts release execute_script pins")
    func scriptAnswerTracksThePin() {
        // The text describes ScriptContext as it is at one release. Moving the pin fails this
        // until someone has read the new ScriptContext.swift against the text and updated both.
        #expect(ScriptReference.checkedAgainst == ExecuteScriptTool.scriptsPin)
        #expect(ScriptReference.text.contains("OCCTSwiftScripts \(ScriptReference.checkedAgainst)"))
    }

    @Test("the other categories and the default still answer as before, and the pointer names script")
    func otherCategoriesUnchanged() async throws {
        let pointer = await dispatch(
            callName: "get_api_reference", arguments: ["category": .string("primitives")])
        guard case .text(let pointerText, _, _) = pointer.content.first else {
            Issue.record("expected a text content block")
            return
        }
        #expect(pointerText.contains("https://github.com/SecondMouseAU/OCCTSwift"))
        #expect(pointerText.contains("category=\"mcp_tools\""))
        #expect(pointerText.contains("category=\"script\""))

        let byDefault = await dispatch(callName: "get_api_reference", arguments: [:])
        guard case .text(let defaultText, _, _) = byDefault.content.first else {
            Issue.record("expected a text content block")
            return
        }
        #expect(defaultText.contains("\"tools\""), "no category still means the tool catalog")
    }

    @Test("the get_api_reference description and schema offer the script category")
    func descriptionOffersScript() throws {
        let tool = try #require(catalogTools().first { $0.name == "get_api_reference" })
        let description = try #require(tool.description)
        #expect(description.contains("category=script"))
        #expect(description.contains("ScriptContext"))
        let properties = try #require(tool.inputSchema.objectValue?["properties"]?.objectValue)
        let category = try #require(properties["category"]?.objectValue?["description"]?.stringValue)
        #expect(category.contains("'script'"))
        #expect(category.contains("'mcp_tools'"))
    }

    // MARK: - the answer against the real ScriptContext

    @Test("every ScriptContext call the answer names exists with the arguments it lists")
    func theNamedCallsCompileAndBehaveAsStated() async throws {
        let text = try await scriptAnswer()
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // init(exportSTEP:metadata:outputDirectory:), with the metadata the answer names.
        let metadata = ManifestMetadata(
            name: "part", revision: "A", dateCreated: Date(), dateModified: Date(),
            source: "test", tags: ["t"], notes: "n")
        let ctx = ScriptContext(exportSTEP: true, metadata: metadata, outputDirectory: dir)

        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let plate = try #require(Shape.box(width: 20, height: 5, depth: 2))
        let wire = try #require(Wire.rectangle(width: 4, height: 3))
        let edge = try #require(box.edges().first)
        let C = ScriptContext.Colors.self

        // add(shape) with every argument the answer lists, and with none: the default id.
        try ctx.add(
            box, id: "cube", color: C.steel, name: "Cube", roughness: 0.4, metallic: 0.6)
        try ctx.add(plate)
        try ctx.add(wire, id: "sketch", color: C.red, name: "Sketch")
        try ctx.add(edge, id: "rib", color: C.green, name: "Rib")
        try ctx.addCompound([box, plate], id: "pair", color: C.blue, name: "Pair")
        let graph = try #require(BRepGraph(shape: box))
        try ctx.addGraph(graph, id: "g", sourceBodyId: "cube", sqlite: false, shape: box)
        try ctx.addGraphsForAllShapes(sqlite: false)

        // Every color name the answer lists is a [Float] of r, g, b, a.
        let colors: [String: [Float]] = [
            "red": C.red, "green": C.green, "blue": C.blue, "yellow": C.yellow,
            "orange": C.orange, "purple": C.purple, "cyan": C.cyan, "white": C.white,
            "gray": C.gray, "steel": C.steel, "brass": C.brass, "copper": C.copper,
        ]
        #expect(colors.count == 12)
        // The names are read off the "ScriptContext.Colors:" line, not searched for anywhere in
        // the text: "steel" and "red" also appear in the template, so a search would pass with
        // the color missing from its list.
        let colorLine = try #require(
            text.split(separator: "\n").map(String.init).first {
                $0.hasPrefix("ScriptContext.Colors:")
            },
            "the answer has no ScriptContext.Colors line")
        let listed = Set(
            colorLine.dropFirst("ScriptContext.Colors:".count)
                .components(separatedBy: ".")[0]
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) })
        #expect(listed == Set(colors.keys), "listed \(listed.sorted())")
        for (name, rgba) in colors {
            #expect(rgba.count == 4, "\(name) is not r, g, b, a")
        }

        // fail(_:) marks the run failed, as the answer says; a later emit clears the marker.
        try ctx.fail("because")
        let marker = dir.appendingPathComponent(ManifestIO.failureMarkerFilename)
        #expect(FileManager.default.fileExists(atPath: marker.path), "fail wrote no marker")

        try ctx.emit(description: "described")
        #expect(!FileManager.default.fileExists(atPath: marker.path), "emit left the marker")

        // emit writes manifest.json, and output.step because exportSTEP is true.
        let manifestURL = dir.appendingPathComponent("manifest.json")
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("output.step").path))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(ScriptManifest.self, from: Data(contentsOf: manifestURL))
        #expect(manifest.description == "described")
        #expect(manifest.metadata?.name == "part", "metadata is stored in the manifest")
        // "id defaults to body-N, N being the number of bodies added so far": plate was second.
        #expect(manifest.bodies.map(\.id) == ["cube", "body-1", "sketch", "rib", "pair"])
        #expect(manifest.graphs?.isEmpty == false, "addGraph wrote no graph descriptor")

        // ScriptError has exactly the two cases the answer names: an exhaustive switch stops
        // compiling if one is added or renamed.
        func detail(_ error: ScriptError) -> String {
            switch error {
            case .message(let text): return text
            case .conversionFailed(let text): return text
            }
        }
        #expect(detail(.message("m")) == "m")
        #expect(detail(.conversionFailed("c")) == "c")
    }

    @Test("with exportSTEP false, emit writes no output.step, as the answer says")
    func emitWithoutSTEP() async throws {
        let text = try await scriptAnswer()
        #expect(text.contains("unless exportSTEP is false"))
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ctx = ScriptContext(exportSTEP: false, outputDirectory: dir)
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        try ctx.add(box)
        try ctx.emit()
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("manifest.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("output.step").path))
    }
}
