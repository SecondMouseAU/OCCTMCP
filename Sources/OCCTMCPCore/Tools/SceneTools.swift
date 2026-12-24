// SceneTools: pure-manifest scene-mutation tools (Phase 1 in the Node
// implementation). Each one makes its change to the manifest as it is
// under the lock, and records the scene it replaced into SceneHistory once
// the write has succeeded. OCCTSwiftViewport's ScriptWatcher reloads on
// the file write: that's the side effect that makes the live preview
// update.

import Foundation
import MCP
import ScriptHarness

/// Result envelope used by every scene tool.
public struct ToolText: Sendable {
    public let text: String
    public let isError: Bool
    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
    /// Result for a failed manifest load or `ManifestStore.update`.
    ///
    /// A `ManifestError`, or a body file an edit could not replace, keeps its own message; any
    /// other error is a failed write.
    public static func manifestFailure(_ error: Error) -> ToolText {
        if error is ManifestError || error is BodyFileError {
            return .init(error.localizedDescription, isError: true)
        }
        return .init("Failed to write manifest: \(error.localizedDescription)", isError: true)
    }

    /// A tool could not read or change `zones.json`.
    ///
    /// A `SidecarError` says which file and that it was not modified; any other error is a failed
    /// write.
    static func zonesFailure(_ error: Error) -> ToolText {
        if error is SidecarError {
            return .init(error.localizedDescription, isError: true)
        }
        return .init("Failed to write zones.json: \(error.localizedDescription)", isError: true)
    }

    /// The manifest write failed after an edit had replaced the body's file.
    static func manifestFailure(_ error: Error, afterRewriting bodyId: String) -> ToolText {
        .init(
            "\(manifestFailure(error).text). The body file for '\(bodyId)' was already rewritten "
                + "on disk, so the viewport is stale. Do not run the call again: the change is in "
                + "the file.",
            isError: true)
    }

    public func asCallToolResult() -> CallTool.Result {
        return .init(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            isError: isError
        )
    }
}

public enum SceneTools {
    // ── remove_body ────────────────────────────────────────────────────────

    public static func removeBody(
        bodyId: String,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared,
        zones: ZoneRegistry = .shared
    ) async -> ToolText {
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
        guard manifest.body(withId: bodyId) != nil else {
            return .init("Body not found: \(bodyId)", isError: true)
        }
        let outputDir = (store.path as NSString).deletingLastPathComponent

        var file = ""
        let changed: (manifest: ScriptManifest, left: [SceneFiles.Leftover])
        do {
            changed = try await store.change(recordingIn: history) { current, drop in
                let current = try current.requiringScene()
                guard let target = current.body(withId: bodyId) else {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                file = target.file
                drop(target.file)
                return current.replacing(bodies: current.bodies.filter { $0.id != bodyId })
            }
        } catch {
            return .manifestFailure(error)
        }
        // Best effort by design: the manifest write above is what removed the body, and the records
        // of an absent body in the sidecars are only stale. Report a file that cannot be cleaned
        // rather than fail (#236, #393, #395).
        let warning = await SceneSidecars.dropRecords(
            of: [bodyId], outputDir: outputDir, zones: zones)
        return .init(
            "Removed body \"\(bodyId)\" (file: \(file)). Remaining: \(changed.manifest.bodies.count)."
                + SceneFiles.leftoverNote(changed.left, of: "a removed body") + warning
        )
    }

    // ── clear_scene ────────────────────────────────────────────────────────

    public static func clearScene(
        keepHistory: Bool = false,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared,
        zones: ZoneRegistry = .shared
    ) async -> ToolText {
        do { _ = try store.requireScene() } catch { return .manifestFailure(error) }

        let outputDir = (store.path as NSString).deletingLastPathComponent
        var removedCount = 0
        var left: [SceneFiles.Leftover] = []

        do {
            (_, left) = try await store.change(recordingIn: history) { current, drop in
                let current = try current.requiringScene()
                removedCount = current.bodies.count
                for body in current.bodies { drop(body.file) }
                return current.replacing(bodies: [], description: "(cleared)")
            }
        } catch {
            return .manifestFailure(error)
        }
        // Best effort by design, as in remove_body: the scene is already cleared (#236).
        let warning = await SceneSidecars.dropRecords(of: nil, outputDir: outputDir, zones: zones)
        if !keepHistory {
            await history.clear()
        }
        return .init(
            "Cleared \(removedCount) bodies from scene." + (keepHistory ? "" : " History reset.")
                + SceneFiles.leftoverNote(left, of: "a removed body") + warning
        )
    }

    // ── rename_body ────────────────────────────────────────────────────────

    public static func renameBody(
        bodyId: String,
        newBodyId: String,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared,
        zones: ZoneRegistry = .shared,
        selections: SelectionRegistry = .shared
    ) async -> ToolText {
        if let refusal = IDArguments.refusal(
            newBodyId, tool: "rename_body", argument: "newBodyId",
            instead: "Give the body's new id.")
        {
            return refusal
        }
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }

        guard manifest.body(withId: bodyId) != nil else {
            return .init("Body not found: \(bodyId)", isError: true)
        }
        if manifest.bodies.contains(where: { $0.id == newBodyId }) {
            return .init(
                "Cannot rename: a body with id \"\(newBodyId)\" already exists.", isError: true)
        }

        do {
            try await store.change(recordingIn: history) { current, _ in
                let current = try current.requiringScene()
                guard current.body(withId: bodyId) != nil else {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                if current.bodies.contains(where: { $0.id == newBodyId }) {
                    throw ManifestError.bodyIdTaken(newBodyId)
                }
                return current.replacing(
                    bodies: current.bodies.map { body -> BodyDescriptor in
                        guard body.id == bodyId else { return body }
                        return BodyDescriptor(
                            id: newBodyId,
                            file: body.file,
                            format: body.format,
                            name: body.name,
                            color: body.color,
                            roughness: body.roughness,
                            metallic: body.metallic
                        )
                    }
                    // In the same write, so no reader sees a graph of a body that has no such id (#402).
                ).withGraphs(madeFrom: bodyId, nowMadeFrom: newBodyId)
            }
        } catch {
            return .manifestFailure(error)
        }
        // Re-key the retained lineage (#93) so a body's history survives a
        // rename. selectionIds embed bodyId, so old selection strings
        // still go stale here (unchanged, documented behaviour); this
        // only keeps the GRAPH itself (and any future mutation chained
        // off it) alive under the new id.
        await HistoryRegistry.shared.rename(bodyId: bodyId, to: newBodyId)
        // A point picked on the body is on the renamed body, so a dimension added on it from now on
        // names the new id (SecondMouseAU/OCCTMCP#399).
        await selections.renamePointBody(from: bodyId, to: newBodyId)
        // What the sidecars hold under the old id moves to the new one. Best effort by design, as in
        // remove_body: the manifest write above is what renamed the body (#236, #400).
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let warning = await SceneSidecars.renameRecords(
            from: bodyId, to: newBodyId, outputDir: outputDir, zones: zones)
        return .init("Renamed \"\(bodyId)\" → \"\(newBodyId)\"." + warning)
    }

    // ── set_appearance ─────────────────────────────────────────────────────

    public struct AppearanceUpdate {
        public var color: [Float]?
        public var opacity: Float?
        public var roughness: Float?
        public var metallic: Float?
        public var name: String?
        public init(
            color: [Float]? = nil,
            opacity: Float? = nil,
            roughness: Float? = nil,
            metallic: Float? = nil,
            name: String? = nil
        ) {
            self.color = color
            self.opacity = opacity
            self.roughness = roughness
            self.metallic = metallic
            self.name = name
        }
        var anyFieldSet: Bool {
            color != nil || opacity != nil || roughness != nil || metallic != nil || name != nil
        }
    }

    public static func setAppearance(
        bodyId: String,
        update: AppearanceUpdate,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
        if !update.anyFieldSet {
            return .init(
                "No appearance fields provided. Pass at least one of: color, opacity, roughness, metallic, name.",
                isError: true
            )
        }
        if let c = update.color, c.count != 3 && c.count != 4 {
            return .init(
                "color must be [r,g,b] or [r,g,b,a]; got length \(c.count).", isError: true)
        }
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }

        guard manifest.body(withId: bodyId) != nil else {
            return .init("Body not found: \(bodyId)", isError: true)
        }

        // Derived from the body as read under the lock, so a concurrent change to a field this
        // call does not set is kept.
        var applied: [String: String] = [:]
        if let o = update.opacity { applied["opacity"] = "\(o)" }
        if let r = update.roughness { applied["roughness"] = "\(r)" }
        if let m = update.metallic { applied["metallic"] = "\(m)" }
        if let n = update.name { applied["name"] = n }

        do {
            try await store.change(recordingIn: history) { current, _ in
                let current = try current.requiringScene()
                guard let target = current.body(withId: bodyId) else {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                var newColor = target.color
                if let c = update.color {
                    let alpha: Float =
                        (c.count == 4) ? c[3] : (target.color?.count == 4 ? target.color![3] : 1)
                    newColor = c.count == 3 ? [c[0], c[1], c[2], alpha] : c
                    applied["color"] = "\(newColor!)"
                }
                if let o = update.opacity {
                    var rgba = newColor ?? [0.7, 0.7, 0.7, 1]
                    if rgba.count == 3 { rgba.append(1) }
                    rgba[3] = o
                    newColor = rgba
                }
                return current.replacing(
                    bodies: current.bodies.map { body -> BodyDescriptor in
                        guard body.id == bodyId else { return body }
                        return BodyDescriptor(
                            id: body.id,
                            file: body.file,
                            format: body.format,
                            name: update.name ?? body.name,
                            color: newColor,
                            roughness: update.roughness ?? body.roughness,
                            metallic: update.metallic ?? body.metallic
                        )
                    })
            }
        } catch {
            return .manifestFailure(error)
        }
        let pretty =
            applied
            .sorted { $0.key < $1.key }
            .map { "  \($0.key): \($0.value)" }
            .joined(separator: "\n")
        return .init("Updated appearance of \"\(bodyId)\":\n\(pretty)")
    }

    // ── compare_versions ───────────────────────────────────────────────────

    public struct DiffReport: Encodable {
        public let since: Int
        public let available: Int
        public let added: [String]
        public let removed: [String]
        public let appearanceChanged: [AppearanceChange]
        public let fileChanged: [String]
        public let unchanged: [String]
    }
    public struct AppearanceChange: Encodable {
        public let id: String
        public let fields: [String]
    }

    public static func compareVersions(
        since: Int = 1,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
        let current: ScriptManifest
        do { current = try store.requireScene() } catch { return .manifestFailure(error) }
        let availableCount = await history.count()
        guard let prior = await history.snapshot(since: since) else {
            return .init(
                "Not enough history: requested \(since) runs back, only \(availableCount) snapshots available. Make at least \(since) state changes (execute_script or scene-mutation tools) before comparing.",
                isError: true
            )
        }
        let diff = diffManifests(
            prev: prior, curr: current, since: since, available: availableCount)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(diff)
            return .init(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            return .init("Failed to encode diff: \(error.localizedDescription)", isError: true)
        }
    }

    static func diffManifests(
        prev: ScriptManifest,
        curr: ScriptManifest,
        since: Int,
        available: Int
    ) -> DiffReport {
        func key(_ b: BodyDescriptor) -> String {
            return b.id ?? "__noid_\(b.file)"
        }
        let prevByKey = Dictionary(uniqueKeysWithValues: prev.bodies.map { (key($0), $0) })
        let currByKey = Dictionary(uniqueKeysWithValues: curr.bodies.map { (key($0), $0) })

        var added: [String] = []
        var removed: [String] = []
        var appearanceChanged: [AppearanceChange] = []
        var fileChanged: [String] = []
        var unchanged: [String] = []

        for (k, currBody) in currByKey {
            guard let prevBody = prevByKey[k] else {
                added.append(k)
                continue
            }
            var fields: [String] = []
            if currBody.color != prevBody.color { fields.append("color") }
            if currBody.name != prevBody.name { fields.append("name") }
            if currBody.roughness != prevBody.roughness { fields.append("roughness") }
            if currBody.metallic != prevBody.metallic { fields.append("metallic") }
            if currBody.file != prevBody.file {
                fileChanged.append(k)
            }
            if !fields.isEmpty {
                appearanceChanged.append(AppearanceChange(id: k, fields: fields))
            }
            if fields.isEmpty && currBody.file == prevBody.file {
                unchanged.append(k)
            }
        }
        for k in prevByKey.keys where currByKey[k] == nil {
            removed.append(k)
        }

        return DiffReport(
            since: since,
            available: available,
            added: added.sorted(),
            removed: removed.sorted(),
            appearanceChanged: appearanceChanged.sorted { $0.id < $1.id },
            fileChanged: fileChanged.sorted(),
            unchanged: unchanged.sorted()
        )
    }
}
