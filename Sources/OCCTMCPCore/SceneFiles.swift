// Which files of the scene directory belong to the scene (SecondMouseAU/OCCTMCP#384, #385).
//
// A file the manifest names is never overwritten or deleted by anything but the edit rules, so every
// tool that writes to a caller's path (`CallerOutput`), and every delete of a body's file
// (`ManifestStore.deleteUnnamed`), asks here. Paths are compared by where they really are: links
// followed, the volume's spelling of a name, and a second name of the same file. The Node server's
// `src/scene-files.ts` holds the same two rules.
//
// May a write land on `path`? Not if the file it ends at is a body's, a graph's or a sidecar's
// file, or another name of one of them (`claim(on:in:outputDir:hardLinks:)`).
//
// May the file `f` be deleted? Not if a body reads through it: `f` is the body's file, or a link on
// the way to it, or the file it ends at (`readLocations(of:outputDir:)`). A link that no body reads
// through can go, and leaves what it points at. Nor if it is not inside the scene directory, or is
// one of the files the scene keeps (`whyKept(_:inScene:)`, SecondMouseAU/OCCTMCP#391): a manifest
// another program wrote can name either as a body's file.

import Foundation
import ScriptHarness

enum SceneFiles {
    /// The files OCCTMCP and an embedding host keep in the scene directory, in lower case.
    ///
    /// The match ignores case because the scene may sit on a volume that does, where
    /// `Annotations.json` is `annotations.json`. The Node server's `SCENE_SIDECARS`, which a test
    /// holds equal.
    static let sidecars: Set<String> = [
        "annotations.json", "annotations.lock", "zones.json", "zones.lock", "provenance.json",
        "provenance.lock", "selection.json", "host.lock", "host.json", "manifest.json",
        "manifest.lock",
    ]

    /// Directories of the scene directory that a viewport host reads: nothing is written inside.
    static let hostDirectories: [String] = ["highlight_requests"]

    /// What a write to a path would land on.
    enum Claim {
        case body(BodyDescriptor)
        case graph(GraphDescriptor)
        case sidecar(String)
        case host(String)

        /// How a refusal names it.
        var phrase: String {
            switch self {
            case .body(let body): return "the file of body \"\(body.id ?? body.file)\""
            case .graph(let graph): return "the file of graph \"\(graph.id)\""
            case .sidecar(let name): return "\(name), a file the scene keeps"
            case .host(let directory): return "inside \(directory)/, which the viewport host reads"
            }
        }
    }

    // MARK: Writes

    /// What a write to `path` would land on in the scene, nil when it is none of the scene's files.
    ///
    /// A body's, a graph's (and the SQLite export beside it) or a sidecar's file, by the file it ends
    /// at or, with `hardLinks`, by another name of one of them, and anything inside a host's
    /// directory. `manifest` is nil when there is none, which leaves the sidecars and the host's
    /// directories.
    static func claim(
        on path: String, in manifest: ScriptManifest?, outputDir: String, hardLinks: Bool = true
    ) -> Claim? {
        let written = BodyFileEdit.storedPath(path)
        let inode = hardLinks ? Self.inode(path) : nil
        for body in manifest?.bodies ?? []
        where names(body.file, outputDir: outputDir, written: written, inode: inode) {
            return .body(body)
        }
        for graph in manifest?.graphs ?? [] {
            if names(graph.file, outputDir: outputDir, written: written, inode: inode)
                || names(
                    companionOf(graph.file), outputDir: outputDir, written: written, inode: inode)
            {
                return .graph(graph)
            }
        }
        let directory = BodyFileEdit.storedPath(outputDir)
        let prefix = directory.lowercased() + "/"
        let lowered = written.lowercased()
        if lowered.hasPrefix(prefix) {
            let parts = lowered.dropFirst(prefix.count).split(separator: "/").map(String.init)
            if parts.count == 1, sidecars.contains(parts[0]) { return .sidecar(parts[0]) }
            if parts.count > 1, hostDirectories.contains(parts[0]) { return .host(parts[0]) }
        }
        if let inode {
            for name in sidecars.sorted() where Self.inode("\(directory)/\(name)") == inode {
                return .sidecar(name)
            }
        }
        return nil
    }

    /// Whether the scene's file `file` is the one at `written` (a stored path), or with `inode`,
    /// another name of it.
    static func names(_ file: String, outputDir: String, written: String, inode: [UInt64]?)
        -> Bool
    {
        let path = "\(outputDir)/\(file)"
        let stored = BodyFileEdit.storedPath(path)
        guard FileManager.default.fileExists(atPath: path) else {
            // A missing file is matched without case: the volume cannot be asked.
            return stored.lowercased() == written.lowercased()
        }
        return stored == written || (inode != nil && Self.inode(path) == inode)
    }

    /// The device and file number of `path`, nil when it is not there.
    static func inode(_ path: String) -> [UInt64]? {
        var status = stat()
        guard stat(path, &status) == 0 else { return nil }
        return [UInt64(status.st_dev), UInt64(status.st_ino)]
    }

    // MARK: Deletes

    /// The longest chain of links followed, as the kernel's own limit.
    private static let maxLinks = 40

    /// The SQLite export beside a graph's file, which belongs to the graph.
    static func companionOf(_ file: String) -> String {
        (file as NSString).deletingPathExtension + ".sqlite"
    }

    /// The place a directory entry is: its directory looked up as the kernel does, links followed
    /// and a `..` after a link the parent of what the link points at, and its own name left as it is.
    ///
    /// `path` is not tidied first, since `a/link/../x` is not `a/x`. Nil when the directory is not
    /// there.
    static func entry(_ path: String) -> String? {
        var whole = path
        while whole.count > 1, whole.hasSuffix("/") { whole.removeLast() }
        let name = (whole as NSString).lastPathComponent
        let directory = (whole as NSString).deletingLastPathComponent
        guard let resolved = realpath(directory, nil) else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            // It cannot be looked up for another reason: whatever is done to the entry says why.
            return "\(BodyFileEdit.storedPath(directory))/\(name)"
        }
        defer { free(resolved) }
        let stored = BodyFileEdit.storedPath(String(cString: resolved))
        return stored.hasSuffix("/") ? stored + name : "\(stored)/\(name)"
    }

    /// What places are compared by: in lower case.
    ///
    /// Swift compares strings by canonical equivalence, so the two spellings of `é` that a volume
    /// holds as one name are one key already. The Node server's `keyOf` normalises to say the same.
    static func key(_ place: String) -> String {
        place.lowercased()
    }

    /// Every place that reading `path` goes through, in lower case: its own, each symlink it passes
    /// through and the file it ends at.
    static func placesRead(_ path: String) -> [String] {
        var places: [String] = []
        var current = path
        for _ in 0..<maxLinks {
            guard let place = entry(current) else { break }
            places.append(key(place))
            guard
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: place)
            else { break }
            current =
                target.hasPrefix("/")
                ? target : "\((place as NSString).deletingLastPathComponent)/\(target)"
        }
        return places
    }

    /// A file that `ManifestStore.deleteUnnamed` did not delete, and why.
    typealias Leftover = (file: String, reason: String)

    /// Why a file outside the scene directory is not deleted.
    ///
    /// The Node server's `LEFT_OUTSIDE`, which a test holds equal.
    static let outsideReason = "it is not inside the scene directory, so it was left alone"

    /// Why a file the scene keeps is not deleted.
    ///
    /// The Node server's `LEFT_SIDECAR`, which a test holds equal.
    static let sidecarReason = "it is a file the scene keeps, so it was left alone"

    /// The sentence that says a file stayed, for a tool to put in its answer.
    ///
    /// `owner` says whose file it is: "a removed body". The Node server's `leftoverNote`, which says
    /// the same.
    static func sentence(_ left: Leftover, of owner: String) -> String {
        "Could not remove \(left.file.isEmpty ? "\"\"" : left.file), a file of \(owner): \(left.reason)."
    }

    /// The sentences of `left`, each led by a space so that they follow a tool's answer.
    static func leftoverNote(_ left: [Leftover], of owner: String) -> String {
        left.map { " " + sentence($0, of: owner) }.joined()
    }

    /// Whether anything is at the directory entry `place`, a link counting as what it is.
    static func isThere(_ place: String) -> Bool {
        var status = stat()
        if lstat(place, &status) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }

    /// The device and file number of the directory entry `path`, a link counting as what it is.
    static func entryInode(_ path: String) -> [UInt64]? {
        var status = stat()
        guard lstat(path, &status) == 0 else { return nil }
        return [UInt64(status.st_dev), UInt64(status.st_ino)]
    }

    /// Why the entry at `place` (as `entry(_:)` gives it) is not to be deleted, nil when it may be.
    ///
    /// It is kept if it is not inside `scene` (the scene directory, as `BodyFileEdit.storedPath` gives
    /// it), by the directory it is in with its links followed and not by its name: a link in the scene
    /// to a file outside is an entry of the scene, and goes. A name that is the directory itself, or
    /// its parent, is not a file inside it. It is also kept if it is a file the scene keeps: a
    /// sidecar, by its name or, where the volume gives one file more names than that, by being the
    /// same entry; or anything inside a directory that a viewport host reads. These are the files
    /// that a write refuses (`claim(on:in:outputDir:hardLinks:)`).
    static func whyKept(_ place: String, inScene scene: String) -> String? {
        let name = (place as NSString).lastPathComponent
        let directory = (place as NSString).deletingLastPathComponent
        let inside = directory == scene || directory.hasPrefix(scene + "/")
        if ["", ".", ".."].contains(name) || !inside { return outsideReason }
        if directory == scene {
            if sidecars.contains(name.lowercased()) { return sidecarReason }
            if let own = entryInode(place),
                sidecars.contains(where: { entryInode("\(scene)/\($0)") == own })
            {
                return sidecarReason
            }
        } else {
            let top = directory.dropFirst(scene.count + 1).split(separator: "/").first
            if let top, hostDirectories.contains(top.lowercased()) { return sidecarReason }
        }
        return nil
    }

    /// Every place that a body or graph of `manifest` reads through, in lower case.
    ///
    /// A file of the scene directory is deleted only if its own place (`entry(_:)`, in lower case) is
    /// not in this set. Its own place and not where it leads: deleting a link leaves what it points
    /// at, and a file that a link reads through is the body's. The set holds the links on the way
    /// as well as the file at the end, so a chain of two links is covered.
    static func readLocations(of manifest: ScriptManifest, outputDir: String) -> Set<String> {
        // A graph's SQLite export is the graph's, as a write to it is refused.
        let graphs = (manifest.graphs ?? []).flatMap { [$0.file, companionOf($0.file)] }
        let files = manifest.bodies.map(\.file) + graphs
        return Set(files.flatMap { placesRead("\(outputDir)/\($0)") })
    }
}
