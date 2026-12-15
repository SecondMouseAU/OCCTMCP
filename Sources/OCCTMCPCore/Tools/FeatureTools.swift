// FeatureTools: apply_feature. Wraps OCCTSwift's
// FeatureReconstructor.buildJSON, the JSON-driven dispatcher for the
// FeatureSpec catalog (hole / fillet / chamfer / extrude / revolve /
// thread / boolean).

import Foundation
import MCP
import OCCTSwift
import ScriptHarness

public enum FeatureTools {

    public struct ApplyReport: Encodable {
        public let outputPath: String
        public let inPlace: Bool
        public let bodyId: String
        public let outputBodyId: String?
        public let fulfilled: [String]
        public let skipped: [SkippedReport]
        public let annotations: [AnnotationReport]

        public struct SkippedReport: Encodable {
            public let id: String
            public let stage: String
            public let reason: String
        }
        public struct AnnotationReport: Encodable {
            public let id: String
            public let kind: String
        }
    }

    /// The `kind`s that FeatureReconstructor's JSON front end accepts.
    ///
    /// The kernel decides what it accepts; this is the list an error names. A test holds each
    /// entry to the kernel.
    static let featureKinds = [
        "hole", "fillet", "chamfer", "extrude", "revolve", "thread", "boolean",
    ]

    /// The id given to a feature sent without one.
    ///
    /// The reconstructor records neither success nor failure for a feature with no id, so a
    /// feature it could not apply looked applied (SecondMouseAU/OCCTMCP#351).
    static let anonymousFeatureID = "@feature"

    /// The kinds as an error lists them.
    private static var featureKindList: String {
        featureKinds.map { "\"\($0)\"" }.joined(separator: ", ")
    }

    /// Why nothing was done, from the reconstructor's one `skipped` entry.
    private static func refusal(
        for skip: FeatureReconstructor.Skipped, kind: String
    ) -> String {
        switch skip.reason {
        case .unsupported where !featureKinds.contains(kind):
            return "Unknown feature kind \"\(kind)\". `feature.kind` takes one of "
                + "\(featureKindList)."
        case .unsupported(let detail), .underDetermined(let detail), .occtFailure(let detail),
            .unresolvedRef(let detail):
            return "apply_feature did not apply the \(kind): \(detail). The body is unchanged."
        }
    }

    /// An error that names the field the reconstructor's decoder stopped at, or nil if it names none.
    ///
    /// Its `localizedDescription` says only that data is missing or in the wrong format
    /// (SecondMouseAU/OCCTMCP#357).
    private static func fieldRefusal(
        for error: Error, in fields: [String: Value], kind: String
    ) -> String? {
        // The coding path starts at the envelope, so `features[0]` is dropped.
        func name(_ path: [any CodingKey]) -> String {
            "feature"
                + path.dropFirst(2).map { key in
                    key.intValue.map { "[\($0)]" } ?? ".\(key.stringValue)"
                }.joined()
        }
        func required(_ field: String) -> String {
            "apply_feature: `\(field)` is required for kind \"\(kind)\"."
        }
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            return required("\(name(context.codingPath)).\(key.stringValue)")
        case DecodingError.valueNotFound(_, let context):
            return required(name(context.codingPath))
        case DecodingError.typeMismatch(let type, let context):
            guard let sent = context.codingPath.last.flatMap({ fields[$0.stringValue] }) else {
                return nil
            }
            let refusal = DrawingReadTools.mismatch(
                name(context.codingPath), type == String.self ? "a string" : "a number",
                got: DrawingReadTools.typeName(sent))
            return "apply_feature: \(refusal)"
        default:
            return nil
        }
    }

    /// Refuse a point or direction of the wrong length before the reconstructor reads it.
    ///
    /// The kernel's JSON decoder indexes these arrays without checking their length, so a short
    /// one ends the process (SecondMouseAU/OCCTMCP#354, SecondMouseAU/OCCTSwift#3593). Only the
    /// fields it reads for this `kind` are checked. An absent one is left for it to report.
    private static func checkArrays(of feature: ToolArguments, kind: String) throws {
        let vectors: [String]
        switch kind {
        case "hole": vectors = ["axis_point", "axis_direction"]
        case "extrude": vectors = ["plane_origin", "plane_normal"]
        case "revolve": vectors = ["axis_origin", "axis_direction"]
        default: return
        }
        for key in vectors {
            _ = try feature.vector3(key)
        }
        guard kind != "hole" else { return }
        let point = "a point [x, y]"
        _ = try feature.items("profile_points_2d", expected: "an array of [x, y] points") {
            item, position in
            guard
                let pair = try DrawingReadTools.optionalNumbers(
                    item, name: position, counts: 2...2, expected: point)
            else {
                throw DrawingReadTools.mismatch(position, point, got: "null")
            }
            return pair
        }
    }

    public static func applyFeature(
        bodyId: String,
        feature: Value,
        outputBodyId: String? = nil,
        store: ManifestStore = ManifestStore(),
        history: SceneHistory = .shared
    ) async -> ToolText {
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

        guard var fields = feature.objectValue, let kind = fields["kind"]?.stringValue else {
            return .init(
                "`feature.kind` is required: one of \(featureKindList).", isError: true)
        }
        do {
            try checkArrays(of: ToolArguments(fields, in: "feature"), kind: kind)
        } catch {
            return .init("apply_feature: \(error)", isError: true)
        }
        if fields["id"]?.isNull ?? true { fields["id"] = .string(anonymousFeatureID) }
        let envelope: Value = .object([
            "features": .array([.object(fields)])
        ])
        let envelopeData: Data
        do {
            envelopeData = try JSONEncoder().encode(envelope)
        } catch {
            return .init(
                "Failed to encode feature spec: \(error.localizedDescription)", isError: true)
        }

        let result: FeatureReconstructor.BuildResult
        do {
            result = try FeatureReconstructor.buildJSON(envelopeData, inputBody: inputShape)
        } catch {
            return .init(
                fieldRefusal(for: error, in: fields, kind: kind)
                    ?? "FeatureReconstructor failed: \(error.localizedDescription)",
                isError: true)
        }
        // One feature was submitted, so a skip means nothing was done: nothing is written.
        if let skip = result.skipped.first {
            return .init(refusal(for: skip, kind: kind), isError: true)
        }
        guard let outputShape = result.shape else {
            return .init("FeatureReconstructor produced no shape.", isError: true)
        }

        if !isInPlace, let id = outputBodyId, manifest.bodies.contains(where: { $0.id == id }) {
            return .init("Output body id \"\(id)\" already exists.", isError: true)
        }
        let outputPath =
            isInPlace
            ? inputPath
            : "\(outputDir)/applied-\(outputBodyId!)-\(ConstructionTools.shortUUID()).brep"
        // A new body's file goes again if the call fails from here on (#374). In place,
        // `outputPath` is the source's file.
        var kept = isInPlace
        defer { if !kept { try? FileManager.default.removeItem(atPath: outputPath) } }
        do {
            try Exporter.writeBREP(
                shape: outputShape, to: URL(fileURLWithPath: edit?.staged ?? outputPath))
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

        // Per-feature history (#90/#93): absorb into the source body's
        // retained graph. Only one feature is submitted per apply_feature
        // call (`features: [feature]` above), so result.histories almost
        // always has at most one entry; the rare multi-entry case chains
        // each absorb against the previous one's resulting root.
        //
        // Absorb ONCE per graph object and write ONLY mutatedBodyId's
        // entry: when it differs from bodyId (a new output body), bodyId's
        // own entry already shares the SAME graph object (BRepGraph is
        // a reference type) and sees the absorbed history for free.
        // Writing a second entry for it would overwrite its liveShape/
        // fingerprint with the output and corrupt the next read of the
        // source body, which is exactly the double-absorb-into-one-graph
        // hazard retention introduces (harmless when each side built its
        // own disposable graph, as it did pre-retention).
        let mutatedBodyId = (isInPlace || outputBodyId == nil) ? bodyId : outputBodyId!
        let refs = result.histories.sorted { $0.key < $1.key }.map(\.value)
        let fingerprint = published ?? HistoryRegistry.fingerprint(atPath: outputPath)
        if refs.isEmpty {
            await HistoryRegistry.shared.commit(
                bodyId: mutatedBodyId, fingerprint: fingerprint, output: outputShape,
                ref: nil, from: nil, operationName: "apply_feature"
            )
        } else {
            var chain: (graph: BRepGraph, root: BRepGraph.NodeRef)? = (lineage.graph, lineage.root)
            for ref in refs.dropLast() {
                guard let current = chain,
                    let newRoot = await HistoryRegistry.shared.absorb(
                        into: current.graph, root: current.root, output: outputShape,
                        ref: ref, operationName: "apply_feature"
                    )
                else {
                    chain = nil
                    break
                }
                chain = (current.graph, newRoot)
            }
            await HistoryRegistry.shared.commit(
                bodyId: mutatedBodyId, fingerprint: fingerprint, output: outputShape,
                ref: refs.last, from: chain, operationName: "apply_feature"
            )
        }
        if let unrecorded { return .manifestFailure(unrecorded, afterRewriting: bodyId) }

        return IntrospectionTools.encode(
            ApplyReport(
                outputPath: outputPath,
                inPlace: isInPlace,
                bodyId: bodyId,
                outputBodyId: outputBodyId,
                fulfilled: result.fulfilled,
                skipped: result.skipped.map {
                    .init(id: $0.featureID, stage: "\($0.stage)", reason: "\($0.reason)")
                },
                annotations: result.annotations.map {
                    .init(id: $0.featureID, kind: "\($0.kind)")
                }
            ))
    }
}
