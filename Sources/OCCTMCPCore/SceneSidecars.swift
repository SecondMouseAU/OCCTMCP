// What a removed body leaves behind in the scene's sidecars, and the one rule that drops it
// (SecondMouseAU/OCCTMCP#393, #395). `remove_body` and `clear_scene` call this once the manifest,
// which is the scene, has changed. The Node server's `src/scene-sidecars.ts` keeps the same rule,
// and tests/fixtures/removed-body-sidecars.json holds the two to it.
//
// - `provenance.json`: the record kept under the body's id. `clear_scene` deletes the file.
// - `zones.json`: every zone of the body. `clear_scene` empties the list.
// - `annotations.json`: every dimension with an anchor on the body, `sel:<id>#...` or `pick:<id>#...`.
//   `clear_scene` drops every dimension. Primitives belong to no body and stay: they are removed with
//   `remove_scene_annotation`.
//
// Each file is changed under its own lock, one after the other and never with the manifest's, and a
// file that is there and cannot be read is left as it is (`SidecarFile`). A failure to clean one file
// is a warning on the reply and does not stop the other two: the manifest is already changed (#236).

import Foundation

enum SceneSidecars {

    /// Drops the records of the body `bodyId`, or of every body when it is nil, from the three
    /// sidecars of `outputDir`.
    ///
    /// Answers one warning for each file that could not be changed, to end the tool's reply, and an
    /// empty string when every file is clean. A file that is not there is not made, and no lock file
    /// is made for it.
    static func dropRecords(
        of bodyId: String?, outputDir: String, zones: ZoneRegistry = .shared,
        provenance: ProvenanceStore = .shared
    ) async -> String {
        let verb = bodyId == nil ? "clear" : "update"
        func warning(_ sidecar: String, _ error: Error) -> String {
            " Warning: failed to \(verb) \(sidecar).json: \(error.localizedDescription)"
        }
        var warnings = ""

        do {
            if let bodyId {
                try await provenance.remove(bodyId: bodyId, outputDir: outputDir)
            } else {
                try await provenance.clear(outputDir: outputDir)
            }
        } catch {
            warnings += warning("provenance", error)
        }

        let zonesStore = ZonesStore(outputDir: outputDir)
        if FileManager.default.fileExists(atPath: zonesStore.path) {
            do {
                try await zones.clear(bodyId: bodyId, store: zonesStore)
            } catch {
                warnings += warning("zones", error)
            }
        }

        let annotations = AnnotationsStore(outputDir: outputDir)
        if FileManager.default.fileExists(atPath: annotations.path) {
            do {
                try annotations.update { sidecar in
                    sidecar.dimensions.removeAll { dimension in
                        guard let bodyId else { return true }
                        return dimension.anchors.values.contains { Self.anchor($0, names: bodyId) }
                    }
                }
            } catch {
                warnings += warning("annotations", error)
            }
        }
        return warnings
    }

    /// Whether `anchor` is a selection or a picked point of the body `bodyId`.
    ///
    /// A selection is `sel:<id>#body` or `sel:<id>#face[3]` (and `edge`, `vertex`), a picked point
    /// `pick:<id>#<tag>`. The id is what lies between the prefix and the `#` that ends it, so `a`
    /// does not own `sel:a#b#face[1]`, which belongs to a body called `a#b`.
    static func anchor(_ anchor: String, names bodyId: String) -> Bool {
        let selection = "sel:\(bodyId)#"
        if anchor.hasPrefix(selection) {
            // Only what a selection id ends with, which `TopologyAnchor` reads.
            return TopologyAnchor.parse("sel:x#\(anchor.dropFirst(selection.count))") != nil
        }
        let pick = "pick:\(bodyId)#"
        if anchor.hasPrefix(pick) {
            let tag = anchor.dropFirst(pick.count)
            return !tag.isEmpty && !tag.contains("#")
        }
        return false
    }
}
