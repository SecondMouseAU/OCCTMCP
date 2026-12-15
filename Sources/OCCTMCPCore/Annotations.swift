// Annotations: sidecar JSON next to manifest.json carrying the
// scene-level dimensions and standard scene primitives that the v0.4
// AIS-shaped tools produce. Manifest schema is left untouched so this
// is a contained extension; render_preview reads the sidecar if
// present, OCCTSwiftViewport could later opt-in too.
//
// A change is read, made and written under `annotations.lock` beside it (`AnnotationsStore.update`),
// so overlapping calls, in this process or another, each take effect. That lock is only ever taken
// last: nothing holding it takes `manifest.lock`, so the two cannot wait for each other.
//
// File layout: <output_dir>/annotations.json
//
// {
//   "version": 1,
//   "dimensions": [
//     { "id": "dim_overall", "kind": "linear",
//       "anchors": { "from": "sel:cyl#vertex[0]", "to": "sel:cyl#vertex[1]" },
//       "value": 50.2, "label": null }
//   ],
//   "primitives": [
//     { "id": "wp_sketch", "kind": "workPlane",
//       "params": { "origin": [0,0,0], "normal": [0,0,1], "size": 100,
//                   "color": [0.5, 0.6, 0.85, 0.25] } }
//   ]
// }

import Foundation

public struct AnnotationsSidecar: Codable, Sendable {
    public var version: Int
    public var dimensions: [DimensionAnnotation]
    public var primitives: [PrimitiveAnnotation]

    public init(
        version: Int = 1,
        dimensions: [DimensionAnnotation] = [],
        primitives: [PrimitiveAnnotation] = []
    ) {
        self.version = version
        self.dimensions = dimensions
        self.primitives = primitives
    }
}

public struct DimensionAnnotation: Codable, Sendable {
    public let id: String
    public let kind: String  // "linear" | "angular" | "radial"
    public let anchors: [String: String]  // role → selectionId
    public var value: Double?  // computed at write-time
    public var label: String?
    public var anchorPoints: [[Double]]?  // resolved at write-time
    public init(
        id: String,
        kind: String,
        anchors: [String: String],
        value: Double? = nil,
        label: String? = nil,
        anchorPoints: [[Double]]? = nil
    ) {
        self.id = id
        self.kind = kind
        self.anchors = anchors
        self.value = value
        self.label = label
        self.anchorPoints = anchorPoints
    }
}

public struct PrimitiveAnnotation: Codable, Sendable {
    public let id: String
    public let kind: String  // "trihedron" | "workPlane" | "axis" | "pointCloud"
    public let params: [String: AnyCodable]
    public init(id: String, kind: String, params: [String: AnyCodable]) {
        self.id = id
        self.kind = kind
        self.params = params
    }
}

/// Tiny JSON value type so PrimitiveAnnotation.params can carry the
/// per-kind shape without proliferating concrete structs.
public enum AnyCodable: Codable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AnyCodable])
    case object([String: AnyCodable])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
            return
        }
        if let v = try? c.decode(Bool.self) {
            self = .bool(v)
            return
        }
        if let v = try? c.decode(Double.self) {
            self = .number(v)
            return
        }
        if let v = try? c.decode(String.self) {
            self = .string(v)
            return
        }
        if let v = try? c.decode([AnyCodable].self) {
            self = .array(v)
            return
        }
        if let v = try? c.decode([String: AnyCodable].self) {
            self = .object(v)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: c, debugDescription: "Unsupported JSON value"
        )
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

public struct AnnotationsStore: Sendable {
    public let path: String

    /// How long `update` and `write` wait for another writer's lock before throwing.
    public let lockTimeout: TimeInterval

    public init(outputDir: String = OCCTMCPPaths.outputDir(), lockTimeout: TimeInterval = 30) {
        self.path = "\(outputDir)/annotations.json"
        self.lockTimeout = lockTimeout
    }
    public init(path: String, lockTimeout: TimeInterval = 30) {
        self.path = path
        self.lockTimeout = lockTimeout
    }

    /// Path of the advisory lock file, next to the sidecar.
    public var lockPath: String {
        URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(
            "annotations.lock"
        ).path
    }

    /// The sidecar, empty when the file is absent or cannot be read.
    ///
    /// Use `load()` to tell those two apart, and `update(_:)` to change it.
    public func read() -> AnnotationsSidecar {
        (try? load()) ?? AnnotationsSidecar()
    }

    /// The sidecar, empty when the file is absent.
    ///
    /// Throws `AnnotationsError.unreadable` when the file is there and cannot be read or decoded.
    public func load() throws -> AnnotationsSidecar {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            return try JSONDecoder().decode(AnnotationsSidecar.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return AnnotationsSidecar()
        } catch {
            throw AnnotationsError.unreadable(path: path, reason: error.localizedDescription)
        }
    }

    /// Replaces the sidecar, under the annotations lock.
    ///
    /// A file that cannot be read is not replaced: it throws `AnnotationsError.unreadable`.
    public func write(_ sidecar: AnnotationsSidecar) throws {
        try withLock {
            _ = try load()
            try commit(try encoded(sidecar))
        }
    }

    /// Reads the sidecar, has `change` alter it and writes it back, all under the annotations lock.
    ///
    /// Nothing is written when `change` leaves the sidecar as it was, or when it throws. A file that
    /// cannot be read throws `AnnotationsError.unreadable` and is left as it is. `change` must not
    /// write the manifest or this sidecar.
    @discardableResult
    public func update<T>(_ change: (inout AnnotationsSidecar) throws -> T) throws -> T {
        try withLock {
            var sidecar = try load()
            let before = try encoded(sidecar)
            let result = try change(&sidecar)
            let after = try encoded(sidecar)
            if after != before { try commit(after) }
            return result
        }
    }

    private func encoded(_ sidecar: AnnotationsSidecar) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(sidecar)
    }

    private func commit(_ data: Data) throws {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.holding(
            lockPath, timeout: lockTimeout,
            failure: { code in
                guard let code else { return AnnotationsError.lockTimeout(path: lockPath) }
                return AnnotationsError.lockFailed(path: lockPath, errno: code)
            }, body)
    }
}

/// Why the annotations sidecar could not be read or locked.
///
/// The file was not modified.
public enum AnnotationsError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case unreadable(path: String, reason: String)
    case lockTimeout(path: String)
    case lockFailed(path: String, errno: Int32)

    public var description: String {
        switch self {
        case .unreadable(let path, let reason):
            return "Annotations file \(path) exists but could not be read (\(reason)). "
                + "It was not modified."
        case .lockTimeout(let path):
            return "Timed out waiting for the annotations lock \(path)."
        case .lockFailed(let path, let code):
            return "Could not lock \(path): \(String(cString: strerror(code)))."
        }
    }

    public var errorDescription: String? { description }
}
