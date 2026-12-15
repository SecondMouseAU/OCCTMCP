// HealingTools: heal_shape. Wraps Shape.healed() (which dispatches
// through OCCT's ShapeFix_Shape pipeline).

import Foundation
import OCCTSwift
import ScriptHarness

public enum HealingTools {

    public struct HealReport: Encodable {
        public let outputPath: String
        public let before: HealthSnapshot
        public let after: HealthSnapshot
        public let warnings: [String]

        public struct HealthSnapshot: Encodable {
            public let faceCount: Int
            public let edgeCount: Int
            public let isValid: Bool
        }
    }

    public static func healShape(
        bodyId: String,
        outputBodyId: String? = nil,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
        if let refusal = IDArguments.emptyRefusal(
            outputBodyId, tool: "heal_shape", argument: "outputBodyId",
            instead: IDArguments.replaceOrAdd)
        {
            return refusal
        }
        // Calls that edit one file run one at a time, so each starts from the last result (#362).
        let turn = await BodyFileTurn.take(bodyId: bodyId, store: store)
        defer { turn.end() }
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
        guard let body = manifest.body(withId: bodyId) else {
            return .init("Body not found: \(bodyId)", isError: true)
        }
        if let refusal = BodyLoader.editRefusal(for: body) { return refusal }
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let inputPath = "\(outputDir)/\(body.file)"
        guard FileManager.default.fileExists(atPath: inputPath) else {
            return .init("BREP file missing: \(inputPath)", isError: true)
        }
        let isInPlace = outputBodyId == nil || outputBodyId == bodyId
        if !isInPlace, let id = outputBodyId, manifest.bodies.contains(where: { $0.id == id }) {
            return .init("Output body id \"\(id)\" already exists.", isError: true)
        }

        let edit: BodyFileEdit?
        let lineage: (shape: Shape, graph: BRepGraph, root: BRepGraph.NodeRef, isFreshLoad: Bool)
        do {
            edit =
                isInPlace
                ? try BodyFileEdit(bodyId: bodyId, file: body.file, outputDir: outputDir) : nil
            lineage = try await HistoryRegistry.shared.currentEditInput(
                bodyId: bodyId, path: inputPath)
        } catch {
            return .init("Failed to load BREP: \(error)", isError: true)
        }
        defer { edit?.discard() }
        let inputShape = lineage.shape
        let before = HealReport.HealthSnapshot(
            faceCount: inputShape.faces().count,
            edgeCount: inputShape.edges().count,
            isValid: inputShape.isValid
        )

        // OCCTSwift 1.13.0 (#327) added healedWithFullHistory(); prefer
        // real per-input-subshape history over the old topology-count
        // heuristic; fall back to the plain (history-less) heal only if
        // the *WithFullHistory variant itself returns nil.
        let healed: Shape
        let healHistory: ShapeHistoryRef?
        if let full = inputShape.healedWithFullHistory() {
            healed = full.result
            healHistory = full.history
        } else if let plain = inputShape.healed() {
            healed = plain
            healHistory = nil
        } else {
            return .init("Healing failed (Shape.healed returned nil).", isError: true)
        }
        let after = HealReport.HealthSnapshot(
            faceCount: healed.faces().count,
            edgeCount: healed.edges().count,
            isValid: healed.isValid
        )

        let outputPath: String
        if isInPlace {
            outputPath = inputPath
        } else {
            outputPath = "\(outputDir)/heal-\(outputBodyId!)-\(ConstructionTools.shortUUID()).brep"
        }
        // A new body's file goes again if the call fails from here on (#374). In place,
        // `outputPath` is the source's file.
        var kept = isInPlace
        defer { if !kept { try? FileManager.default.removeItem(atPath: outputPath) } }
        do {
            try Exporter.writeBREP(
                shape: healed, to: URL(fileURLWithPath: edit?.staged ?? outputPath))
        } catch {
            return .init("Failed to write BREP: \(error.localizedDescription)", isError: true)
        }

        var published: HistoryRegistry.FileFingerprint?
        var unrecorded: Error?
        do {
            try await store.change(recordingIn: history) { current, _ in
                let current = try current.requiringScene()
                if current.body(withId: bodyId) == nil {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                // In place, the manifest's content is unchanged: the write bumps the timestamp so
                // the watcher reloads.
                guard !isInPlace, let newId = outputBodyId else {
                    published = try edit?.publish(into: current)
                    return current
                }
                if current.bodies.contains(where: { $0.id == newId }) {
                    throw ManifestError.bodyIdTaken(newId)
                }
                return current.replacing(
                    bodies: current.bodies + [
                        BodyDescriptor(
                            id: newId,
                            file: (outputPath as NSString).lastPathComponent,
                            format: body.format,
                            name: body.name,
                            color: body.color,
                            roughness: body.roughness,
                            metallic: body.metallic
                        )
                    ])
            }
            kept = true
        } catch {
            // The file is replaced before the manifest is written, so history still follows it.
            guard published != nil else { return .manifestFailure(error) }
            unrecorded = error
        }

        // A heal into a new body leaves the source as it was, so the source's graph must not learn
        // of the result: `remap_selection` answered with the new body's indices under the source's
        // id (#372). The new body gets a graph of its own.
        let recordedBodyId = isInPlace ? bodyId : (outputBodyId ?? bodyId)
        let historyRecorded = await HistoryRegistry.shared.commit(
            bodyId: recordedBodyId,
            fingerprint: published ?? HistoryRegistry.fingerprint(atPath: outputPath),
            output: healed,
            ref: isInPlace ? healHistory : nil,
            from: isInPlace ? (lineage.graph, lineage.root) : nil,
            operationName: "heal_shape"
        )
        if let unrecorded { return .manifestFailure(unrecorded, afterRewriting: bodyId) }

        var warnings: [String] = []
        if before.faceCount == after.faceCount && before.edgeCount == after.edgeCount
            && before.isValid == after.isValid
        {
            warnings.append(
                "Shape.healed() reported no structural change; before/after may be identical")
        }
        if isInPlace, !historyRecorded {
            warnings.append(
                "Heal history unavailable or absorbed no records: remap_selection will fall back to the centroid heuristic for selections on this body."
            )
        }

        return IntrospectionTools.encode(
            HealReport(
                outputPath: outputPath,
                before: before,
                after: after,
                warnings: warnings
            ))
    }
}
