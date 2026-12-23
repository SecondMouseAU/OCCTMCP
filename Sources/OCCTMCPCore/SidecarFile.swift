// How `zones.json` and `provenance.json` are read and changed (SecondMouseAU/OCCTMCP#383).
//
// Every change is read, made and written under a lock file beside the sidecar, so overlapping calls,
// in this process or another, each take effect, and a file that is there and cannot be read is
// reported and left as it is: a write never replaces what it could not read. The lock is only ever
// taken last: nothing that holds it takes `manifest.lock`, so the two cannot wait for each other.
// `AnnotationsStore` keeps `annotations.json` the same way, through this type.

import Foundation

/// Why a sidecar could not be read or locked.
///
/// The file was not modified.
public enum SidecarError: Error, LocalizedError, CustomStringConvertible, Equatable {
    /// `sidecar` is the name the messages use for the file: `zones` or `provenance`.
    case unreadable(sidecar: String, path: String, reason: String)
    case lockTimeout(sidecar: String, path: String)
    case lockFailed(path: String, errno: Int32)

    public var description: String {
        switch self {
        case .unreadable(let sidecar, let path, let reason):
            return "The \(sidecar) file \(path) exists but could not be read (\(reason)). "
                + "It was not modified. Fix or delete the file to go on."
        case .lockTimeout(let sidecar, let path):
            return "Timed out waiting for the \(sidecar) lock \(path)."
        case .lockFailed(let path, let code):
            return "Could not lock \(path): \(String(cString: strerror(code)))."
        }
    }

    public var errorDescription: String? { description }
}

/// A JSON sidecar of the scene directory, `<name>.json`, changed only under `<name>.lock`.
struct SidecarFile<Document: Codable> {
    /// The sidecar's name without its extension: it names the lock and the file in messages.
    let name: String
    let path: String
    let lockTimeout: TimeInterval
    /// What the file holds when it is absent.
    let empty: Document

    /// Path of the advisory lock file, next to the sidecar.
    ///
    /// It is a separate file because the atomic write replaces the sidecar's inode, which would drop
    /// a lock held on the sidecar itself.
    var lockPath: String {
        Self.lockPath(name: name, forSidecarAt: path)
    }

    static func lockPath(name: String, forSidecarAt path: String) -> String {
        URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(
            "\(name).lock"
        ).path
    }

    /// The document, `empty` when the file is absent.
    ///
    /// Throws `SidecarError.unreadable` when the file is there and cannot be read or decoded,
    /// including a file that may not be opened.
    func load() throws -> Document {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return try JSONDecoder().decode(Document.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return empty
        } catch {
            throw SidecarError.unreadable(
                sidecar: name, path: path, reason: error.localizedDescription)
        }
    }

    /// Replaces the document, under the lock.
    ///
    /// A file that cannot be read is not replaced: it throws `SidecarError.unreadable`.
    func write(_ document: Document) throws {
        try withLock {
            _ = try load()
            try commit(try encoded(document))
        }
    }

    /// Reads the document, has `change` alter it and writes it back, all under the lock.
    ///
    /// Nothing is written when `change` leaves the document as it was, or when it throws. A file
    /// that cannot be read throws `SidecarError.unreadable` and is left as it is. `change` must not
    /// take any other lock of the scene directory.
    @discardableResult
    func update<T>(_ change: (inout Document) throws -> T) throws -> T {
        try withLock {
            var document = try load()
            let before = try encoded(document)
            let result = try change(&document)
            let after = try encoded(document)
            if after != before { try commit(after) }
            return result
        }
    }

    /// Reads the document and has `change` alter it, then deletes the file when `isEmpty` says
    /// nothing is left in it and writes it back otherwise, all under the lock.
    ///
    /// Nothing is written when `change` leaves a document that is not empty as it was, or when it
    /// throws. A file that cannot be read throws `SidecarError.unreadable` and is left as it is. A
    /// file another process has deleted meanwhile is gone, which is what was asked. `change` must
    /// not take any other lock of the scene directory.
    func update(
        _ change: (inout Document) throws -> Void, removingWhen isEmpty: (Document) -> Bool
    ) throws {
        try withLock {
            var document = try load()
            let before = try encoded(document)
            try change(&document)
            guard isEmpty(document) else {
                let after = try encoded(document)
                if after != before { try commit(after) }
                return
            }
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
        }
    }

    /// Deletes the file, under the lock, once it has been read.
    ///
    /// A file that cannot be read is not deleted: it throws `SidecarError.unreadable`. A file
    /// another process has deleted meanwhile is gone, which is what was asked.
    func remove() throws {
        try withLock {
            _ = try load()
            do {
                try FileManager.default.removeItem(atPath: path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
        }
    }

    private func encoded(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(document)
    }

    private func commit(_ data: Data) throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.holding(
            lockPath, timeout: lockTimeout,
            failure: { code in
                guard let code else {
                    return SidecarError.lockTimeout(sidecar: name, path: lockPath)
                }
                return SidecarError.lockFailed(path: lockPath, errno: code)
            }, body)
    }
}
