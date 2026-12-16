// What a body leaves behind in the scene's sidecars when it goes or is renamed, and the one rule
// for each (SecondMouseAU/OCCTMCP#393, #395, #399, #400). `remove_body`, `clear_scene`, `boolean_op`
// with `removeInputs` and the promotion of an `execute_script` run call `dropRecords` once the
// manifest, which is the scene, has changed; `rename_body` calls `renameRecords`. The Node server's
// `src/scene-sidecars.ts` keeps the same rules, and tests/fixtures/removed-body-sidecars.json holds
// the two to them.
//
// - `provenance.json`: the record kept under the body's id. `clear_scene` and a script's promotion
//   delete the file. A rename moves the record to the new id.
// - `zones.json`: every zone of the body. `clear_scene` and a promotion empty the list. A rename
//   gives the zones the new `bodyId` and, where it is the id a segmentation mints, the new `zoneId`.
// - `annotations.json`: every dimension with an anchor on the body, `sel:<id>#...` or `pick:<id>#...`.
//   `clear_scene` and a promotion drop every dimension. A rename writes the new id into those
//   anchors. Primitives belong to no body and stay: they are removed with `remove_scene_annotation`.
//
// Each file is changed under its own lock, one after the other and never with the manifest's, and a
// file that is there and cannot be read is left as it is (`SidecarFile`). A failure to clean one file
// is a warning on the reply and does not stop the other two: the manifest is already changed (#236).

import Foundation

enum SceneSidecars {

    /// A sidecar whose records follow the bodies.
    enum File: CaseIterable {
        case provenance, zones, annotations
    }

    /// Drops the records of each of the bodies `bodyIds`, or of every body when it is nil, from the
    /// three sidecars of `outputDir`.
    ///
    /// Answers one warning for each file that could not be changed, to end the tool's reply, and an
    /// empty string when every file is clean. A file that is not there is not made, and no lock file
    /// is made for it. Each file is read and written once, whatever the number of bodies.
    static func dropRecords(
        of bodyIds: [String]?, outputDir: String, zones: ZoneRegistry = .shared,
        provenance: ProvenanceStore = .shared
    ) async -> String {
        await dropWarnings(of: bodyIds, outputDir: outputDir, zones: zones, provenance: provenance)
            .map { " Warning: " + $0 }.joined()
    }

    /// The warnings of `dropRecords`, one for each file that could not be changed, as a sentence
    /// that starts with `failed to` and has no `Warning:` before it: for a tool that lists its warnings.
    ///
    /// Only the sidecars in `files` are changed, for a tool that has dealt with one of them.
    static func dropWarnings(
        of bodyIds: [String]?, files: Set<File> = Set(File.allCases), outputDir: String,
        zones: ZoneRegistry = .shared, provenance: ProvenanceStore = .shared
    ) async -> [String] {
        let verb = bodyIds == nil ? "clear" : "update"
        var warnings: [String] = []

        if files.contains(.provenance) {
            do {
                if let bodyIds {
                    try await provenance.remove(bodyIds: bodyIds, outputDir: outputDir)
                } else {
                    try await provenance.clear(outputDir: outputDir)
                }
            } catch {
                warnings.append(warning(verb, "provenance", error))
            }
        }

        let zonesStore = ZonesStore(outputDir: outputDir)
        if files.contains(.zones), FileManager.default.fileExists(atPath: zonesStore.path) {
            do {
                try await zones.clear(bodyIds: bodyIds, store: zonesStore)
            } catch {
                warnings.append(warning(verb, "zones", error))
            }
        }

        let annotations = AnnotationsStore(outputDir: outputDir)
        if files.contains(.annotations), FileManager.default.fileExists(atPath: annotations.path) {
            do {
                try annotations.update { sidecar in
                    sidecar.dimensions.removeAll { dimension in
                        guard let bodyIds else { return true }
                        return dimension.anchors.values.contains { anchor in
                            bodyIds.contains { Self.anchor(anchor, names: $0) }
                        }
                    }
                }
            } catch {
                warnings.append(warning(verb, "annotations", error))
            }
        }
        return warnings
    }

    /// Moves the records of the body `bodyId` to its new id `newBodyId` in the three sidecars of
    /// `outputDir`, which is what `rename_body` does once the manifest has the new id.
    ///
    /// Answers one warning for each file that could not be changed, to end the tool's reply, and an
    /// empty string when every file is clean. A file that is not there is not made, and no lock file
    /// is made for it. A record, zone or dimension already under `newBodyId` is of a body that is
    /// gone (the rename is refused while the id is in use) and is dropped first, so that the body
    /// has the records it had, or none, and two zones do not share an id.
    static func renameRecords(
        from bodyId: String, to newBodyId: String, outputDir: String,
        zones: ZoneRegistry = .shared, provenance: ProvenanceStore = .shared
    ) async -> String {
        var warnings: [String] = []

        do {
            try await provenance.rename(bodyId: bodyId, to: newBodyId, outputDir: outputDir)
        } catch {
            warnings.append(warning("update", "provenance", error))
        }

        let zonesStore = ZonesStore(outputDir: outputDir)
        if FileManager.default.fileExists(atPath: zonesStore.path) {
            do {
                try await zones.rename(bodyId: bodyId, to: newBodyId, store: zonesStore)
            } catch {
                warnings.append(warning("update", "zones", error))
            }
        }

        let annotations = AnnotationsStore(outputDir: outputDir)
        if FileManager.default.fileExists(atPath: annotations.path) {
            do {
                try annotations.update { sidecar in
                    sidecar.dimensions.removeAll { dimension in
                        dimension.anchors.values.contains { Self.anchor($0, names: newBodyId) }
                    }
                    sidecar.dimensions = sidecar.dimensions.map { dimension in
                        let anchors = dimension.anchors.mapValues {
                            Self.anchor($0, renamedFrom: bodyId, to: newBodyId) ?? $0
                        }
                        guard anchors != dimension.anchors else { return dimension }
                        return DimensionAnnotation(
                            id: dimension.id, kind: dimension.kind, anchors: anchors,
                            value: dimension.value, label: dimension.label,
                            anchorPoints: dimension.anchorPoints)
                    }
                }
            } catch {
                warnings.append(warning("update", "annotations", error))
            }
        }
        return warnings.map { " Warning: " + $0 }.joined()
    }

    private static func warning(_ verb: String, _ sidecar: String, _ error: Error) -> String {
        "failed to \(verb) \(sidecar).json: \(error.localizedDescription)"
    }

    /// Whether `anchor` is a selection or a picked point of the body `bodyId`.
    ///
    /// A selection is `sel:<id>#body` or `sel:<id>#face[3]` (and `edge`, `vertex`), a picked point
    /// `pick:<id>#<tag>`. The id is what lies between the prefix and the `#` that ends it, so `a`
    /// does not own `sel:a#b#face[1]`, which belongs to a body called `a#b`.
    static func anchor(_ anchor: String, names bodyId: String) -> Bool {
        tail(of: anchor, in: bodyId) != nil
    }

    /// `anchor` with the body `bodyId` called `newBodyId`, or nil when it names another body.
    ///
    /// Only the id changes: `sel:a#face[1]` becomes `sel:b#face[1]` and `pick:a#1a2b3c4d` becomes
    /// `pick:b#1a2b3c4d`.
    static func anchor(_ anchor: String, renamedFrom bodyId: String, to newBodyId: String)
        -> String?
    {
        guard let (kind, rest) = tail(of: anchor, in: bodyId) else { return nil }
        return "\(kind):\(newBodyId)#\(rest)"
    }

    /// The kind of anchor (`sel` or `pick`) and what follows the `#` after the id, when `anchor`
    /// names the body `bodyId`.
    private static func tail(of anchor: String, in bodyId: String) -> (
        kind: String, rest: Substring
    )? {
        let selection = "sel:\(bodyId)#"
        if anchor.hasPrefix(selection) {
            // Only what a selection id ends with, which `TopologyAnchor` reads.
            let rest = anchor.dropFirst(selection.count)
            return TopologyAnchor.parse("sel:x#\(rest)") != nil ? ("sel", rest) : nil
        }
        let pick = "pick:\(bodyId)#"
        if anchor.hasPrefix(pick) {
            let tag = anchor.dropFirst(pick.count)
            return !tag.isEmpty && !tag.contains("#") ? ("pick", tag) : nil
        }
        return nil
    }
}
