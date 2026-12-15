// A BREP that a tool writes where its caller said, which may be the file of a scene body
// (SecondMouseAU/OCCTMCP#377). A body's file is then replaced as an in-place edit replaces it
// (`BodyFileEdit`), and the manifest is written so that the viewport reloads.

import Foundation
import OCCTSwift
import ScriptHarness

struct NamedBREPOutput {
    private let path: String
    private let store: ManifestStore
    /// Set when `path` is a body's file.
    private let edit: BodyFileEdit?

    private var outputDir: String { (store.path as NSString).deletingLastPathComponent }

    /// Notes what `path` is now, and what it holds if it is a body's file.
    ///
    /// Make it before the input is read, so that a change between the two is caught. Throws for a
    /// body that no in-place edit would take, and for a path in the scene directory while the
    /// manifest cannot be parsed.
    init(path: String, store: ManifestStore) throws {
        self.path = path
        self.store = store
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let manifest: ScriptManifest?
        do {
            manifest = try store.requireSceneOrAbsent()
        } catch {
            // Without the manifest, no file in the scene directory is known to be safe to replace.
            guard !Self.isInside(path, outputDir) else { throw error }
            manifest = nil
        }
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

    /// Replaces a file that was no body's when the call began.
    private func replaceOtherFile(with shape: Shape) throws {
        try BodyFileEdit.replaceFile(atPath: path) { staged in
            try writeBREP(shape, to: staged)
        } publish: { rename in
            // In the scene directory, another call may have made it a body's file since.
            guard Self.isInside(path, outputDir) else { return try rename() }
            try store.locked { current in
                if let body = current?.bodies(writtenBy: path, outputDir: outputDir).first {
                    throw BodyFileError.claimed(path: path, bodyId: body.id ?? body.file)
                }
                try rename()
            }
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

    private static func isInside(_ path: String, _ directory: String) -> Bool {
        BodyFileEdit.storedPath(path).hasPrefix(BodyFileEdit.storedPath(directory) + "/")
    }
}
