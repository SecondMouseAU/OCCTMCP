// CoreTools: get_scene, get_script, export_model, get_api_reference.
// Pure file-system / process-state operations that don't need OCCTSwift.
//
// get_api_reference's `mcp_tools` category is supplied by Server.swift
// (it needs the live tool registry); the OCCT API categories will be
// regenerated from OCCTSwift sources in a follow-up: for v1 the tool
// returns a pointer to the OCCTSwift docs.

import Foundation
import ScriptHarness

/// Holds the source of the most recent script run in this MCP session.
/// Updated by the (yet-to-be-ported) execute_script handler in Phase 5.4.
public actor ScriptHistoryStore {
    private static let scope = DirectoryScoped<ScriptHistoryStore> { ScriptHistoryStore() }
    public static var shared: ScriptHistoryStore { scope.current }
    private var lastSource: String?
    public func set(_ source: String) { self.lastSource = source }
    public func get() -> String? { return lastSource }
}

public enum CoreTools {

    /// The lock files of the scene directory, which `get_scene` leaves out of its listing.
    static let sidecarLocks: Set<String> = [
        "manifest.lock", "annotations.lock", "zones.lock", "provenance.lock",
    ]

    // ── get_scene ──────────────────────────────────────────────────────

    public static func getScene(
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        guard FileManager.default.fileExists(atPath: store.path) else {
            // Informational on purpose: get_scene is a read of the current state, and an empty
            // workspace is a valid state (the Node twin answers the same way).
            return .init("No scene loaded. Run execute_script first.")
        }
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let files =
            ((try? FileManager.default.contentsOfDirectory(atPath: outputDir)) ?? [])
            .filter { !sidecarLocks.contains($0) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let summary: String
        if let data = try? encoder.encode(manifest), let str = String(data: data, encoding: .utf8) {
            summary = str
        } else {
            summary = "{}"
        }
        let sorted = files.sorted()
        var text =
            "Current scene:\n\(summary)\n\n"
            + "Output directory contents (the directory's files, not the scene: only the manifest "
            + "above is the scene, and a host's own replace can leave an earlier scene's files "
            + "here, such as its body files and manifest.json.prev): \(sorted.joined(separator: ", "))"
        let named = Set(manifest.bodies.map(\.file) + (manifest.graphs ?? []).map(\.file))
        let manifestName = (store.path as NSString).lastPathComponent
        let unnamed = sorted.filter { $0 != manifestName && !named.contains($0) }
        if !unnamed.isEmpty {
            text +=
                "\nNot named by the manifest (leftovers, or companion files such as output.step, "
                + "a graph's .sqlite and annotations.json): "
                + unnamed.joined(separator: ", ")
        }
        return .init(text)
    }

    // ── get_script ─────────────────────────────────────────────────────

    public static func getScript(history: ScriptHistoryStore = .shared) async -> ToolText {
        if let src = await history.get() {
            return .init(src)
        }
        return .init("No script has been executed in this session. Call execute_script first.")
    }

    // ── export_model ───────────────────────────────────────────────────

    public static func exportModel(
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let outputDir = (store.path as NSString).deletingLastPathComponent
        guard FileManager.default.fileExists(atPath: outputDir) else {
            return .init("No output directory found. Run execute_script first.")
        }
        let allFiles = (try? FileManager.default.contentsOfDirectory(atPath: outputDir)) ?? []
        let exts: Set<String> = [
            "step", "stp", "brep", "stl", "obj", "json", "iges", "igs", "gltf", "glb",
        ]
        let modelFiles =
            allFiles
            .filter { exts.contains(($0 as NSString).pathExtension.lowercased()) }
            .sorted()
        if modelFiles.isEmpty {
            return .init("No model files found in output.")
        }
        let paths = modelFiles.map { "\(outputDir)/\($0)" }
        return .init("Exported model files:\n\(paths.joined(separator: "\n"))")
    }
}
