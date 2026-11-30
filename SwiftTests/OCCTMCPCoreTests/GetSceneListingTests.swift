// get_scene labels the directory listing as the directory's, not the scene's
// (SecondMouseAU/OCCTMCP#299). It used to print "Output files:" straight after the manifest, so
// after a replace the earlier scene's body file and manifest.json.prev read as scene contents.
// Only the manifest is the scene.

import Foundation
import ScriptHarness
import Testing

@testable import OCCTMCPCore

@Suite("get_scene directory listing (SecondMouseAU/OCCTMCP#299)", .serialized)
struct GetSceneListingTests {

    /// A scene directory holding `manifest` and a file for each of `files`.
    func directory(manifest: ScriptManifest, files: [String]) throws -> ManifestStore {
        let dir = NSTemporaryDirectory() + "occtmcp-getscene-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let store = ManifestStore(path: "\(dir)/manifest.json")
        try store.write(manifest)
        for file in files {
            try Data("x".utf8).write(to: URL(fileURLWithPath: "\(dir)/\(file)"))
        }
        return store
    }

    func manifest(
        bodies: [String], graphs: [GraphDescriptor]? = nil
    ) -> ScriptManifest {
        ScriptManifest(
            version: 1, timestamp: Date(), description: "listing",
            bodies: bodies.map { BodyDescriptor(id: $0, file: "\($0).brep", color: [1, 0, 0, 1]) },
            graphs: graphs)
    }

    /// The line that starts with `prefix`, or nil.
    func line(starting prefix: String, in text: String) -> String? {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init).first { $0.hasPrefix(prefix) }
    }

    /// The file names after the last "): " of a listing line.
    ///
    /// Compared by item, not by substring: "manifest.json" is a prefix of "manifest.json.prev".
    func items(of line: String) -> [String] {
        guard let range = line.range(of: "): ", options: .backwards) else { return [] }
        return line[range.upperBound...].components(separatedBy: ", ")
    }

    @Test("the list is labelled as the directory's contents, and says only the manifest is the scene")
    func listIsLabelledAsTheDirectorys() async throws {
        let store = try directory(
            manifest: manifest(bodies: ["current"]),
            files: ["current.brep", "earlier.brep", "manifest.json.prev"])
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let text = await CoreTools.getScene(store: store).text
        #expect(!text.contains("Output files:"), "the unlabelled list is back")
        let listing = try #require(line(starting: "Output directory contents", in: text), "\(text)")
        #expect(listing.contains("not the scene"))
        #expect(listing.contains("only the manifest above is the scene"))
        #expect(listing.contains("manifest.json.prev"), "the label names the usual leftover")
        // The list itself is still the whole directory, sorted, with the manifest in it.
        #expect(
            listing.hasSuffix(
                ": current.brep, earlier.brep, manifest.json, manifest.json.prev"), "\(listing)")
        // The manifest comes first, above the list, and the scene's body is in it.
        let manifestAt = try #require(text.range(of: "\"current\""), "\(text)")
        let listingAt = try #require(text.range(of: "Output directory contents"), "\(text)")
        #expect(manifestAt.lowerBound < listingAt.lowerBound)
    }

    @Test("files the manifest does not name are listed apart, and the ones it names are not")
    func unnamedFilesAreListedApart() async throws {
        let graph = GraphDescriptor(id: "g", file: "graph-0.json")
        let store = try directory(
            manifest: manifest(bodies: ["current"], graphs: [graph]),
            files: [
                "current.brep", "graph-0.json", "graph-0.sqlite", "output.step", "earlier.brep",
                "manifest.json.prev", "annotations.json",
            ])
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let text = await CoreTools.getScene(store: store).text
        let unnamed = try #require(line(starting: "Not named by the manifest", in: text), "\(text)")
        // output.step and a graph's .sqlite are the run's own companion files, not named by the
        // manifest either (the default promotion copies them in): the line lists them by name
        // and its label says what they are, so it does not call them leftovers alone.
        #expect(
            unnamed.hasSuffix(
                ": annotations.json, earlier.brep, graph-0.sqlite, manifest.json.prev, output.step"),
            "\(unnamed)")
        #expect(unnamed.contains("companion files such as output.step"), "\(unnamed)")
        // The positive control for the negatives: the named files and the manifest are in the
        // full list, and not in this one.
        let listing = try #require(line(starting: "Output directory contents", in: text), "\(text)")
        let listed = items(of: listing)
        let apart = items(of: unnamed)
        for named in ["current.brep", "graph-0.json", "manifest.json"] {
            #expect(listed.contains(named), "\(named) is missing from the full list")
            #expect(!apart.contains(named), "\(named) is named by the manifest")
        }
    }

    @Test("when the manifest names every file there is no second line")
    func noSecondLineWhenAllNamed() async throws {
        let store = try directory(
            manifest: manifest(bodies: ["only"]), files: ["only.brep"])
        defer { try? FileManager.default.removeItem(atPath: (store.path as NSString).deletingLastPathComponent) }

        let text = await CoreTools.getScene(store: store).text
        #expect(line(starting: "Output directory contents", in: text) != nil, "\(text)")
        #expect(!text.contains("Not named by the manifest"), "\(text)")
    }

    @Test("the get_scene description says what the list is and that the scene has no unit")
    func descriptionSaysWhatTheListIs() throws {
        let tool = try #require(catalogTools().first { $0.name == "get_scene" })
        let description = try #require(tool.description)
        #expect(description.contains("output directory's contents, which are not the scene"))
        #expect(description.contains("only the manifest is"))
        #expect(description.contains("a host's own replace can leave an earlier scene's files"))
        #expect(description.contains("The scene has no unit of its own."))
        #expect(description.contains(ModelUnits.lengthsAreasVolumes))
    }
}
