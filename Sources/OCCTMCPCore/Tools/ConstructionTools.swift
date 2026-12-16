// ConstructionTools: scene-mutating tools that build new shapes from
// existing ones via direct OCCTSwift calls. Each tool records the scene
// it replaced, once its write has succeeded, so compare_versions has
// prior state.
//
// Phase 5.3b covers transform_body and boolean_op. mirror_or_pattern
// and apply_feature land alongside Phase 5.3c.

import Foundation
import OCCTSwift
import ScriptHarness

public enum ConstructionTools {

    // ── transform_body ─────────────────────────────────────────────────

    public struct TransformOptions {
        public var translate: SIMD3<Double>?
        public var rotateAxisAngle: (axis: SIMD3<Double>, radians: Double)?
        public var rotateEulerXyz: SIMD3<Double>?
        public var scale: Double?
        public var inPlace: Bool?
        public var outputBodyId: String?
        public init(
            translate: SIMD3<Double>? = nil,
            rotateAxisAngle: (axis: SIMD3<Double>, radians: Double)? = nil,
            rotateEulerXyz: SIMD3<Double>? = nil,
            scale: Double? = nil,
            inPlace: Bool? = nil,
            outputBodyId: String? = nil
        ) {
            self.translate = translate
            self.rotateAxisAngle = rotateAxisAngle
            self.rotateEulerXyz = rotateEulerXyz
            self.scale = scale
            self.inPlace = inPlace
            self.outputBodyId = outputBodyId
        }
    }

    /// Why `scale` cannot be handed to the kernel, or nil when it can.
    ///
    /// OCCTSwift's `Shape.scaled(by:)` does not refuse a zero or NaN factor itself: it answers nil
    /// for some bodies (a cylinder) and an invalid shape for others (a box, a sphere), and the
    /// message that followed named neither the argument nor the rule. A negative factor is not
    /// refused, because the kernel scales by its magnitude and reflects the body through the origin.
    static func scaleRefusal(_ scale: Double) -> String? {
        guard scale.isFinite else {
            return "`scale` must be a finite number (got \(scale))."
        }
        guard scale != 0 else {
            return "`scale` must not be 0: a body scaled by 0 collapses to a point, which the "
                + "kernel cannot keep. Give a positive number (a negative one also reflects the "
                + "body through the origin)."
        }
        return nil
    }

    public static func transformBody(
        bodyId: String,
        options: TransformOptions,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
        if let scale = options.scale, let refusal = scaleRefusal(scale) {
            return .init(refusal, isError: true)
        }
        let namesOutput = !(options.outputBodyId?.isEmpty ?? true)
        // The new body needs a name. Without one the reply had none to give (#361).
        if options.inPlace == false, !namesOutput {
            return .init(
                "transform_body: `outputBodyId` is required when `inPlace` is false.",
                isError: true)
        }
        if let refusal = IDArguments.refusal(
            options.outputBodyId, tool: "transform_body", argument: "outputBodyId",
            instead: IDArguments.replaceOrAdd)
        {
            return refusal
        }
        // `inPlace` replaces the source and `outputBodyId` keeps it: neither wins silently (#366).
        if options.inPlace == true, namesOutput {
            return .init(
                "transform_body: `inPlace: true` and `outputBodyId` do not go together. To "
                    + "replace the source body, leave `outputBodyId` out. To keep it and add the "
                    + "result as a new body, leave `inPlace` out or send `false`.",
                isError: true)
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

        let isInPlace = options.inPlace ?? (options.outputBodyId == nil)
        if !isInPlace, let newId = options.outputBodyId,
            manifest.bodies.contains(where: { $0.id == newId })
        {
            return .init("Output body id \"\(newId)\" already exists.", isError: true)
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

        var current: Shape = inputShape
        if let t = options.translate {
            guard let next = current.translated(by: t) else {
                return .init("Translation failed.", isError: true)
            }
            current = next
        }
        if let r = options.rotateAxisAngle {
            guard let next = current.rotated(axis: r.axis, angle: r.radians) else {
                return .init("Rotation failed.", isError: true)
            }
            current = next
        }
        if let euler = options.rotateEulerXyz {
            // extrinsic XYZ: Rx then Ry then Rz
            for (axis, angle) in [
                (SIMD3<Double>(1, 0, 0), euler.x),
                (SIMD3<Double>(0, 1, 0), euler.y),
                (SIMD3<Double>(0, 0, 1), euler.z),
            ] where angle != 0 {
                guard let next = current.rotated(axis: axis, angle: angle) else {
                    return .init("Rotation failed.", isError: true)
                }
                current = next
            }
        }
        let unscaled = current
        if let s = options.scale {
            guard let next = current.scaled(by: s) else {
                return .init(
                    "Scale failed: the kernel returned no shape for a `scale` of \(s).",
                    isError: true)
            }
            current = next
        }

        let outputPath: String
        if isInPlace {
            outputPath = inputPath
        } else {
            let id = options.outputBodyId ?? bodyId
            outputPath = "\(outputDir)/xform-\(id)-\(shortUUID()).brep"
        }
        // A new body's file goes again if the call fails from here on (#374). In place,
        // `outputPath` is the source's file.
        var kept = isInPlace
        defer { if !kept { try? FileManager.default.removeItem(atPath: outputPath) } }
        do {
            try Exporter.writeBREP(
                shape: current, to: URL(fileURLWithPath: edit?.staged ?? outputPath))
        } catch {
            // Only the scale is blamed when the shape was valid going into it: a body that was
            // already invalid, or one a translate or rotate broke, keeps the exporter's message.
            if case Exporter.ExportError.invalidShape = error, let s = options.scale,
                unscaled.isValid
            {
                return .init(
                    "Scaling by \(s) gave a shape the kernel reports as invalid, so nothing was "
                        + "written. A `scale` far from 1, small or large, can do this.",
                    isError: true)
            }
            return .init("Failed to write BREP: \(error.localizedDescription)", isError: true)
        }

        var published: HistoryRegistry.FileFingerprint?
        var unrecorded: Error?
        do {
            try await store.change(recordingIn: history) { current, _ in
                let current = try current.requiringScene()
                // The source as it is now: the new body takes its name and appearance from this
                // (#386), and a source that has gone leaves nothing written.
                guard let source = current.body(withId: bodyId) else {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                // In place, the manifest's content is unchanged: the write bumps the timestamp so
                // the watcher reloads.
                guard !isInPlace, let newId = options.outputBodyId else {
                    published = try edit?.publish(into: current)
                    return current
                }
                if current.bodies.contains(where: { $0.id == newId }) {
                    throw ManifestError.bodyIdTaken(newId)
                }
                return current.replacing(
                    bodies: current.bodies + [
                        source.derived(
                            id: newId, file: (outputPath as NSString).lastPathComponent,
                            format: body.format)
                    ])
            }
            kept = true
        } catch {
            // The file is replaced before the manifest is written, so history still follows it.
            guard published != nil else { return .manifestFailure(error) }
            unrecorded = error
        }

        // *WithFullHistory variants for transforms shipped in OCCTSwift
        // v1.14.0 (SecondMouseAU/OCCTSwift#331) but aren't wired in here
        // yet, so this is still a generation reset. Still routed through
        // commit() so the retained lineage for this bodyId starts fresh
        // from the post-transform shape rather than going stale.
        let recordedBodyId = isInPlace ? bodyId : (options.outputBodyId ?? bodyId)
        await HistoryRegistry.shared.commit(
            bodyId: recordedBodyId,
            fingerprint: published ?? HistoryRegistry.fingerprint(atPath: outputPath),
            output: current,
            ref: nil,
            from: nil,
            operationName: "transform_body"
        )
        if let unrecorded { return .manifestFailure(unrecorded, afterRewriting: bodyId) }

        let summary =
            isInPlace
            ? "Transformed \"\(bodyId)\" in place (\(body.file))."
            : "Transformed \"\(bodyId)\" → new body \"\(options.outputBodyId!)\" → \((outputPath as NSString).lastPathComponent)"
        return .init(summary)
    }

    // ── boolean_op ─────────────────────────────────────────────────────

    public enum BooleanOp: String {
        case union, subtract, intersect, split
    }

    public static func booleanOp(
        op: BooleanOp,
        aBodyId: String,
        bBodyId: String,
        outputBodyId: String? = nil,
        removeInputs: Bool = false,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared,
        zones: ZoneRegistry = .shared
    ) async -> ToolText {
        if let refusal = IDArguments.refusal(
            outputBodyId, tool: "boolean_op", argument: "outputBodyId",
            instead: "Give the result an id, or leave `outputBodyId` out for "
                + "`<op>-<aBodyId>-<bBodyId>`.")
        {
            return refusal
        }
        let outId = outputBodyId ?? "\(op.rawValue)-\(aBodyId)-\(bBodyId)"
        // The id made from the two inputs' ids is held to the rule too, before the scene is read
        // (#392).
        if outputBodyId == nil,
            let refusal = IDArguments.derivedRefusal(
                outId, tool: "boolean_op",
                made: "`outputBodyId` was left out, and the id made for the result instead, "
                    + "`<op>-<aBodyId>-<bBodyId>`,",
                instead: "Give the result an id with `outputBodyId`.")
        {
            return refusal
        }
        // With `removeInputs` this deletes the inputs' files, so it takes its turn with the edits
        // of them: one that started first is then in the result (#371).
        let turns =
            removeInputs
            ? await BodyFileTurn.take(bodyIds: [aBodyId, bBodyId], store: store) : []
        defer {
            for turn in turns { turn.end() }
        }
        let manifest: ScriptManifest
        do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
        guard let aBody = manifest.body(withId: aBodyId) else {
            return .init("Body not found: \(aBodyId)", isError: true)
        }
        guard let bBody = manifest.body(withId: bBodyId) else {
            return .init("Body not found: \(bBodyId)", isError: true)
        }
        for body in [aBody, bBody] {
            if let refusal = BodyLoader.editRefusal(for: body) { return refusal }
        }
        // An input's id is free for the result only when that input is removed (#364).
        let freed = removeInputs ? [aBodyId, bBodyId] : []
        if manifest.bodies.contains(where: { $0.id == outId }), !freed.contains(outId) {
            return .init(
                "Output body id \"\(outId)\" already exists. Pass a different outputBodyId.",
                isError: true)
        }

        let outputDir = (store.path as NSString).deletingLastPathComponent
        let aPath = "\(outputDir)/\(aBody.file)"
        let bPath = "\(outputDir)/\(bBody.file)"
        let aLineage: (shape: Shape, graph: BRepGraph, root: BRepGraph.NodeRef, isFreshLoad: Bool)
        let bLineage: (shape: Shape, graph: BRepGraph, root: BRepGraph.NodeRef, isFreshLoad: Bool)
        // What the inputs that will be deleted hold, noted before they are read for their shapes.
        var removing: [BodyFileEdit] = []
        do {
            if removeInputs {
                removing = [
                    try BodyFileEdit(bodyId: aBodyId, file: aBody.file, outputDir: outputDir),
                    try BodyFileEdit(bodyId: bBodyId, file: bBody.file, outputDir: outputDir),
                ]
            }
            aLineage = try await HistoryRegistry.shared.currentEditInput(
                bodyId: aBodyId, path: aPath)
            bLineage = try await HistoryRegistry.shared.currentEditInput(
                bodyId: bBodyId, path: bPath)
        } catch {
            return .init("Failed to load input BREP: \(error)", isError: true)
        }
        let aShape = aLineage.shape
        let bShape = bLineage.shape

        // v0.10: prefer the per-input-history variants (gsdali/OCCTSwift#165
        // Tier 1) so remap_selection can resolve via BRepGraph.findDerived
        // instead of the centroid heuristic. Fall back to the no-history calls
        // only if the WithFullHistory variant returned nil: same observable
        // behaviour as v0.9 for the failure path.
        let output: Shape
        let historyRef: ShapeHistoryRef?
        switch op {
        case .union:
            if let r = aShape.unionWithFullHistory(bShape) {
                output = r.result
                historyRef = r.history
            } else if let r = aShape.union(bShape) {
                output = r
                historyRef = nil
            } else {
                return .init("Boolean union failed.", isError: true)
            }
        case .subtract:
            if let r = aShape.subtractedWithFullHistory(bShape) {
                output = r.result
                historyRef = r.history
            } else if let r = aShape.subtracting(bShape) {
                output = r
                historyRef = nil
            } else {
                return .init("Boolean subtract failed.", isError: true)
            }
        case .intersect:
            if let r = aShape.intersectionWithFullHistory(bShape) {
                output = r.result
                historyRef = r.history
            } else if let r = aShape.intersection(bShape) {
                output = r
                historyRef = nil
            } else {
                return .init("Boolean intersect failed.", isError: true)
            }
        case .split:
            // splitWithFullHistory returns [Shape] pieces + history;
            // wrap multi-piece into a Compound so the manifest holds
            // a single body, the same shape v0.9 produced.
            if let r = aShape.splitWithFullHistory(by: bShape), let first = r.pieces.first {
                output =
                    (r.pieces.count > 1)
                    ? (Shape.compound(r.pieces) ?? first)
                    : first
                historyRef = r.history
            } else if let pieces = aShape.split(by: bShape), let first = pieces.first {
                output =
                    (pieces.count > 1)
                    ? (Shape.compound(pieces) ?? first)
                    : first
                historyRef = nil
            } else {
                return .init("Boolean split failed.", isError: true)
            }
        }

        let outFile = "\(op.rawValue)-\(outId)-\(shortUUID()).brep"
        let outputPath = "\(outputDir)/\(outFile)"
        // A call that fails from here on leaves no file behind (#364).
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(atPath: outputPath) } }
        do {
            try Exporter.writeBREP(shape: output, to: URL(fileURLWithPath: outputPath))
        } catch {
            return .init("Failed to write BREP: \(error.localizedDescription)", isError: true)
        }

        var left: [SceneFiles.Leftover] = []
        do {
            (_, left) = try await store.change(recordingIn: history) { current, drop in
                let base = try current.requiringScene()
                // The first input as it is now: the result takes its name and appearance.
                guard let first = base.body(withId: aBodyId) else {
                    throw ManifestError.bodyNotFound(aBodyId)
                }
                if base.body(withId: bBodyId) == nil {
                    throw ManifestError.bodyNotFound(bBodyId)
                }
                // A change another writer made to an input during the run would go with it.
                for input in removing { try input.requireUnchanged(in: base) }
                var bodies = base.bodies
                // The inputs go first: the result may take the id of one of them (#364).
                for id in freed {
                    if let idx = bodies.firstIndex(where: { $0.id == id }) {
                        drop(bodies.remove(at: idx).file)
                    }
                }
                if bodies.contains(where: { $0.id == outId }) {
                    throw ManifestError.bodyIdTaken(outId)
                }
                bodies.append(
                    BodyDescriptor(
                        id: outId,
                        file: outFile,
                        format: aBody.format,
                        name: first.name.map { "\(op.rawValue) \($0)" },
                        color: first.color,
                        roughness: first.roughness,
                        metallic: first.metallic
                    ))
                return base.replacing(bodies: bodies)
            }
        } catch {
            return .manifestFailure(error)
        }
        kept = true

        // Only a write that succeeded is history: a refused call leaves the inputs' graphs alone.
        //
        // History goes to an input's graph only when the result takes that input's id, and so
        // answers for the selections made on it (#90/#93). A kept input is unchanged, so its graph
        // must not learn of the result: `remap_selection` answered with the result's indices under
        // the input's id (#372). Otherwise the result gets a graph of its own, to build on.
        if let hist = historyRef, freed.contains(outId) {
            // A result that takes the second input's id takes its graph too, so that a selection
            // made on that input still resolves against its own lineage (#364).
            let takesB = outId == bBodyId && outId != aBodyId
            let a = (graph: aLineage.graph, root: aLineage.root)
            let b = (graph: bLineage.graph, root: bLineage.root)
            let (primary, other) = takesB ? (b, a) : (a, b)
            let continued = await HistoryRegistry.shared.recordBooleanHistory(
                outId: outId,
                outputPath: outputPath,
                aLineage: primary,
                bLineage: other,
                output: output,
                ref: hist,
                operationName: "boolean_\(op.rawValue)"
            )
            // Selections made on the input whose id the result takes now name the result. A union
            // of disjoint bodies records nothing for them, and a new graph would answer by index,
            // with another body's face.
            if !continued {
                await HistoryRegistry.shared.continueUnchanged(
                    bodyId: outId, path: outputPath, input: takesB ? bShape : aShape,
                    output: output, graph: primary.graph)
            }
        } else {
            await HistoryRegistry.shared.commit(
                bodyId: outId,
                path: outputPath,
                output: output,
                ref: nil,
                from: nil,
                operationName: "boolean_\(op.rawValue)"
            )
        }

        // What a removed input leaves in the sidecars goes too, by the rule of remove_body (#399),
        // once the manifest, which is the scene, has changed: a call that failed above has left the
        // records alone. An input whose id the result takes is not gone: its id names the result, as
        // after an edit in place, and its records stay. Best effort, as in remove_body (#236).
        var warning = ""
        let gone = removeInputs ? [aBodyId, bBodyId].filter { $0 != outId } : []
        if !gone.isEmpty {
            warning = await SceneSidecars.dropRecords(
                of: gone, outputDir: outputDir, zones: zones)
        }

        let extra = removeInputs ? "; inputs removed" : ""
        return .init(
            "Boolean \(op.rawValue)(\(aBodyId), \(bBodyId)) → \"\(outId)\" (\(outFile))\(extra)."
                + SceneFiles.leftoverNote(left, of: "a removed input") + warning)
    }

    // ── mirror_or_pattern ──────────────────────────────────────────────

    public enum PatternKind: String {
        case mirror, linear, circular
    }

    public struct PatternParams {
        // mirror
        public var planeOrigin: SIMD3<Double>?
        public var planeNormal: SIMD3<Double>?
        // linear
        public var direction: SIMD3<Double>?
        public var spacing: Double?
        public var count: Int?
        // circular
        public var axisOrigin: SIMD3<Double>?
        public var axisDirection: SIMD3<Double>?
        public var totalCount: Int?
        public var totalAngle: Double?
        public init() {}
    }

    /// OCCTSwift's pattern primitives return a single (possibly compound)
    /// Shape, different from the Node implementation which split the
    /// compound into N separate BREPs/bodies.
    ///
    /// Emit one body per call;
    /// callers wanting individual instances can do scene-graph splits in
    /// a follow-up.
    public static func mirrorOrPattern(
        bodyId: String,
        kind: PatternKind,
        params: PatternParams,
        outputBodyId: String? = nil,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
        if let refusal = IDArguments.refusal(
            outputBodyId, tool: "mirror_or_pattern", argument: "outputBodyId",
            instead: "Give the result an id, or leave `outputBodyId` out for `<kind>-<bodyId>`.")
        {
            return refusal
        }
        let outId = outputBodyId ?? "\(kind.rawValue)-\(bodyId)"
        // The id made from the body's is held to the rule too, before the scene is read (#392).
        if outputBodyId == nil,
            let refusal = IDArguments.derivedRefusal(
                outId, tool: "mirror_or_pattern",
                made: "`outputBodyId` was left out, and the id made for the result instead, "
                    + "`<kind>-<bodyId>`,",
                instead: "Give the result an id with `outputBodyId`.")
        {
            return refusal
        }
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
        if manifest.bodies.contains(where: { $0.id == outId }) {
            return .init("Output body id \"\(outId)\" already exists.", isError: true)
        }

        let lineage: (shape: Shape, graph: BRepGraph, root: BRepGraph.NodeRef, isFreshLoad: Bool)
        do {
            lineage = try await HistoryRegistry.shared.currentEditInput(
                bodyId: bodyId, path: inputPath)
        } catch {
            return .init("Failed to load BREP: \(error)", isError: true)
        }
        let shape = lineage.shape

        let result: Shape?
        switch kind {
        case .mirror:
            guard let normal = params.planeNormal else {
                return .init("mirror requires `planeNormal`.", isError: true)
            }
            result = shape.mirrored(planeNormal: normal, planeOrigin: params.planeOrigin ?? .zero)
        case .linear:
            guard let dir = params.direction, let spacing = params.spacing, let count = params.count
            else {
                return .init("linear requires `direction`, `spacing`, `count`.", isError: true)
            }
            result = shape.linearPattern(direction: dir, spacing: spacing, count: count)
        case .circular:
            guard let axisO = params.axisOrigin, let axisD = params.axisDirection,
                let total = params.totalCount
            else {
                return .init(
                    "circular requires `axisOrigin`, `axisDirection`, `totalCount`.", isError: true)
            }
            result = shape.circularPattern(
                axisPoint: axisO,
                axisDirection: axisD,
                count: total,
                angle: params.totalAngle ?? 0
            )
        }
        guard let output = result else {
            return .init("Pattern \(kind.rawValue) failed.", isError: true)
        }

        let outFile = "\(kind.rawValue)-\(outId)-\(shortUUID()).brep"
        let outputPath = "\(outputDir)/\(outFile)"
        // A call that fails from here on leaves no file behind (#374).
        var kept = false
        defer { if !kept { try? FileManager.default.removeItem(atPath: outputPath) } }
        do {
            try Exporter.writeBREP(shape: output, to: URL(fileURLWithPath: outputPath))
        } catch {
            return .init("Failed to write BREP: \(error.localizedDescription)", isError: true)
        }

        do {
            try await store.change(recordingIn: history) { current, _ in
                let current = try current.requiringScene()
                // The source as it is now: the new body takes its name and appearance from this
                // (#386), and a source that has gone leaves nothing written.
                guard let source = current.body(withId: bodyId) else {
                    throw ManifestError.bodyNotFound(bodyId)
                }
                if current.bodies.contains(where: { $0.id == outId }) {
                    throw ManifestError.bodyIdTaken(outId)
                }
                return current.replacing(
                    bodies: current.bodies + [
                        source.derived(
                            id: outId, file: outFile, format: body.format,
                            name: { $0.map { "\(kind.rawValue) \($0)" } })
                    ])
            }
        } catch {
            return .manifestFailure(error)
        }
        kept = true

        // *WithFullHistory variants for mirror/pattern shipped in OCCTSwift
        // v1.14.0 (SecondMouseAU/OCCTSwift#331) but aren't wired in here
        // yet, so this is still a generation reset for outId only. The
        // source body's own entry (bodyId) stays untouched: its file
        // didn't change, so overwriting its lineage here would corrupt the
        // next read of it. Made after the write, so a refused call leaves
        // the lineage of the id it did not take.
        await HistoryRegistry.shared.commit(
            bodyId: outId,
            path: outputPath,
            output: output,
            ref: nil,
            from: nil,
            operationName: "mirror_or_pattern"
        )

        // Mirror provenance: single-target case fits
        // find_correspondences's "one target id per source id" contract.
        // Linear / circular patterns produce N copies, so a single
        // TransformHint can't describe the full mapping; skip those
        // until find_correspondences grows a multi-target return type.
        // Best effort by design: the pattern body is already in the manifest and only
        // find_correspondences' default transformHint is lost, so warn rather than fail (#236).
        var warning = ""
        if kind == .mirror,
            let normal = params.planeNormal
        {
            do {
                try await ProvenanceStore.shared.upsert(
                    bodyId: outId,
                    record: ProvenanceRecord(
                        sourceBodyId: bodyId,
                        transform: .mirror(
                            planeOrigin: params.planeOrigin ?? .zero,
                            planeNormal: normal
                        )
                    ),
                    outputDir: outputDir
                )
            } catch {
                warning =
                    " Warning: failed to write provenance.json: \(error.localizedDescription)"
            }
        }

        return .init(
            "Pattern \(kind.rawValue) on \"\(bodyId)\" → \"\(outId)\" (\(outFile))." + warning)
    }

    // ── helpers ────────────────────────────────────────────────────────

    static func shortUUID() -> String {
        return String(UUID().uuidString.prefix(8))
    }
}
