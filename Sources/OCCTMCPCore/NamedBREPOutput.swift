// A BREP that a tool writes where its caller said, which may be the file of a scene body
// (SecondMouseAU/OCCTMCP#377). A body's file is then replaced as an in-place edit replaces it
// (`BodyFileEdit`), and the manifest is written so that the viewport reloads. Any other file of the
// scene is refused, and a path that is none of them is written as every caller's path is
// (`CallerOutput`, SecondMouseAU/OCCTMCP#384).

import Foundation
import OCCTSwift
import ScriptHarness

struct NamedBREPOutput {
    private let path: String
    private let store: ManifestStore
    private let caller: CallerOutput
    /// Set when `path` is a body's file.
    private let edit: BodyFileEdit?

    private var outputDir: String { (store.path as NSString).deletingLastPathComponent }

    /// Notes what `path` is now, and what it holds if it is a body's file.
    ///
    /// Make it before the input is read, so that a change between the two is caught. Throws for a
    /// path that is a file of the scene other than a body's, for a body that no in-place edit would
    /// take, and for a path in the scene directory while the manifest cannot be parsed.
    init(path: String, tool: String, store: ManifestStore) throws {
        self.path = path
        self.store = store
        caller = try CallerOutput(
            path: path, tool: tool, argument: "output_path", editsBody: true, store: store)
        let outputDir = (store.path as NSString).deletingLastPathComponent
        // The caller's claim has read it: it parses, or the path is outside the scene directory.
        let manifest = try? store.requireSceneOrAbsent()
        let bodies = manifest?.bodies(writtenBy: path, outputDir: outputDir) ?? []
        for body in bodies { try BodyLoader.requireEditable(body) }
        guard let body = bodies.first else {
            edit = nil
            return
        }
        guard let bodyId = body.id else { throw BodyFileError.noId(path: path) }
        do {
            edit = try BodyFileEdit(bodyId: bodyId, file: body.file, outputDir: outputDir)
        } catch {
            throw BodyFileError.unreadable(path: path, reason: error.localizedDescription)
        }
    }

    /// Writes `shape` to the path, replacing what is there whole.
    ///
    /// - Returns: nil, or the error result for a body's file that was replaced when the manifest
    ///   write that follows failed.
    func write(_ shape: Shape, history: SceneHistory) async throws -> ToolText? {
        guard let edit else {
            try replaceOtherFile(with: shape)
            return nil
        }
        defer { edit.discard() }
        try writeBREP(shape, to: edit.staged)
        await history.snapshot(store: store)
        var published = false
        do {
            // The manifest's content is unchanged: the write bumps the timestamp.
            try store.update { current in
                let current = try current.requiringScene()
                _ = try edit.publish(into: current)
                published = true
                return current
            }
        } catch {
            guard published else { throw error }
            return .manifestFailure(error, afterRewriting: edit.bodyId)
        }
        return nil
    }

    /// Replaces a file that was none of the scene's when the call began.
    private func replaceOtherFile(with shape: Shape) throws {
        do {
            try caller.write { staged in try writeBREP(shape, to: staged) }
        } catch BodyFileError.notWritten(let path, let reason) {
            throw BodyFileError.notReplaced(path: path, reason: reason)
        }
    }

    /// Writes `shape` to `staged`, and names `path`, not the staged file, when it cannot.
    private func writeBREP(_ shape: Shape, to staged: String) throws {
        do {
            try GraphIO.writeBREP(shape, to: staged)
        } catch {
            // The exporter's part of the message names the file alone.
            let name = (path as NSString).lastPathComponent
            throw ScriptError.message(
                error.localizedDescription
                    .replacingOccurrences(of: staged, with: path)
                    .replacingOccurrences(of: (staged as NSString).lastPathComponent, with: name))
        }
    }
}
