// IntrospectionTools: pure-read tools backed by direct OCCTSwift calls
// (no occtkit subprocess). Phase 5.3a covers compute_metrics,
// query_topology, measure_distance. Each resolves a bodyId against the
// scene manifest, loads the body through BodyLoader (the host's shape when it
// supplies one, else the file read by the manifest's `format`), and runs the
// OCCT query in-process.

import Foundation
import OCCTSwift
import ScriptHarness

public enum IntrospectionTools {

    // ── shared body resolver ────────────────────────────────────────────

    /// Resolve `bodyId` to its manifest entry and file path without reading the file.
    ///
    /// For a tool that goes on to read the body through the retained lineage, where parsing the
    /// file here as well would read a large STEP assembly twice.
    static func resolveBody(
        bodyId: String,
        store: ManifestStore
    ) throws -> (manifest: ScriptManifest, body: BodyDescriptor, path: String) {
        let manifest: ScriptManifest
        do {
            manifest = try store.requireScene()
        } catch ManifestError.noScene {
            throw ToolError.noScene
        }
        guard let body = manifest.body(withId: bodyId) else {
            throw ToolError.bodyNotFound(bodyId)
        }
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let path = "\(outputDir)/\(body.file)"
        guard FileManager.default.fileExists(atPath: path) else {
            throw IOTools.ImportFormat(spelling: body.format) == .brep
                ? ToolError.brepMissing(path) : ToolError.bodyFileMissing(path, format: body.format)
        }
        return (manifest, body, path)
    }

    /// Resolve `bodyId` and read its shape.
    ///
    /// A reading tool takes the embedding host's shape when it supplies one, else the file read by
    /// the body's format. `forEditing` is for a tool that writes the body back: it refuses a body
    /// that is not `brep` and reads the file, never the host's shape, since the file is what the
    /// tool goes on to overwrite.
    static func loadShape(
        bodyId: String,
        store: ManifestStore,
        forEditing: Bool = false
    ) throws -> (manifest: ScriptManifest, body: BodyDescriptor, shape: Shape, path: String) {
        let (manifest, body, path) = try resolveBody(bodyId: bodyId, store: store)
        let outputDir = (store.path as NSString).deletingLastPathComponent
        let shape: Shape
        if forEditing {
            try BodyLoader.requireEditable(body)
            shape = try BodyLoader.loadFromFile(body: body, outputDir: outputDir)
        } else {
            shape = try BodyLoader.loadShape(body: body, outputDir: outputDir)
        }
        return (manifest, body, shape, path)
    }

    public enum ToolError: Error, CustomStringConvertible {
        case noScene
        case bodyNotFound(String)
        case brepMissing(String)
        /// The file of a body whose manifest `format` is not `brep` is missing.
        case bodyFileMissing(String, format: String)

        public var description: String {
            switch self {
            case .noScene:
                return "No scene loaded. Run execute_script first."
            case .bodyNotFound(let id):
                return "Body not found: \(id)"
            case .brepMissing(let path):
                return "BREP file missing: \(path)"
            case .bodyFileMissing(let path, let format):
                return "\(format.uppercased()) file missing: \(path)"
            }
        }
    }

    // ── compute_metrics ────────────────────────────────────────────────

    public struct MetricsReport: Encodable {
        public var volume: Double?
        public var surfaceArea: Double?
        public var centerOfMass: [Double]?
        public var boundingBox: BBox?
        public var boundingBoxOptimal: BBox?
        public var principalAxes: PrincipalAxes?

        public struct BBox: Encodable {
            public let min: [Double]
            public let max: [Double]
        }
        public struct PrincipalAxes: Encodable {
            public let axes: [[Double]]
            public let moments: [Double]
        }
    }

    public static func computeMetrics(
        bodyId: String,
        metrics: Set<String>? = nil,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let loaded: (manifest: ScriptManifest, body: BodyDescriptor, shape: Shape, path: String)
        do {
            loaded = try loadShape(bodyId: bodyId, store: store)
        } catch {
            return .init("compute_metrics: \(error)", isError: true)
        }
        let shape = loaded.shape

        func wants(_ name: String) -> Bool {
            return metrics == nil || metrics!.contains(name)
        }

        var report = MetricsReport()
        let inertia =
            (wants("volume") || wants("centerOfMass") || wants("principalAxes"))
            ? shape.volumeInertia : nil

        if wants("volume") { report.volume = inertia?.volume }
        if wants("surfaceArea") { report.surfaceArea = shape.surfaceArea }
        if wants("centerOfMass"), let i = inertia {
            report.centerOfMass = [i.centerOfMass.x, i.centerOfMass.y, i.centerOfMass.z]
        }
        // A body with no bounding box at all leaves `boundingBox` absent rather
        // than reporting a zero-sized box at the origin (OCCTSwift #943), the
        // same shape the `boundingBoxOptimal` branch below already had.
        if wants("boundingBox"), let b = shape.bounds {
            // Default Bnd_Box: for B-spline / curved faces this is the
            // control-point hull and over-reports the true extent
            // (OCCTSwift #232 / #213). Use boundingBoxOptimal for a tight box.
            report.boundingBox = .init(
                min: [b.min.x, b.min.y, b.min.z],
                max: [b.max.x, b.max.y, b.max.z]
            )
        }
        // Opt-in only (not part of default-all): AddOptimal is costlier than
        // the Bnd_Box, and most callers want the cheap footprint.
        if metrics?.contains("boundingBoxOptimal") == true, let o = shape.boundingBoxOptimal() {
            // BRepBndLib::AddOptimal, tight extent that matches the exact
            // surface (and the mesh) for curved geometry; equal to the
            // Bnd_Box for planar bodies. Needed for extent-vs-mesh
            // reconstruction verification (#44).
            report.boundingBoxOptimal = .init(
                min: [o.min.x, o.min.y, o.min.z],
                max: [o.max.x, o.max.y, o.max.z]
            )
        }
        if wants("principalAxes"), let i = inertia {
            report.principalAxes = .init(
                axes: [
                    [i.principalAxes.0.x, i.principalAxes.0.y, i.principalAxes.0.z],
                    [i.principalAxes.1.x, i.principalAxes.1.y, i.principalAxes.1.z],
                    [i.principalAxes.2.x, i.principalAxes.2.y, i.principalAxes.2.z],
                ],
                moments: [i.principalMoments.x, i.principalMoments.y, i.principalMoments.z]
            )
        }
        return encode(report)
    }

    // ── query_topology ─────────────────────────────────────────────────

    public struct QueryReport: Encodable {
        public let entity: String
        public let results: [Result]
        public let total: Int
        /// How many entities passed the filter, counted before `limit` applies.
        ///
        /// With no filter it equals `total`; for an `index` / `indices` read it is the number of
        /// rows listed.
        public let matched: Int
        public let truncated: Bool

        public struct Result: Encodable {
            public let id: String
            /// Enumeration index of the entity, the `N` in `id`.
            ///
            /// This is the position in `Shape.faces()/.edges()/.vertices()` order and the
            /// `index` `get_selection` returns for the same entity. It is NOT the index
            /// embedded in a `selectionId` (a BRepGraph node index, which only coincides
            /// for faces); use `select_topology` to mint one (#197).
            public let index: Int?
            public let surfaceType: String?
            public let curveType: String?
            public let area: Double?
            public let boundingBox: MetricsReport.BBox?
            /// Face point at the surface's UV midpoint (same point `select_topology`
            /// anchors use; may lie off a heavily trimmed face). nil for non-faces (#197).
            public let center: [Double]?
            /// Face normal at `center`. nil for non-faces or when it can't be evaluated (#197).
            public let normal: [Double]?
            /// Edge start/end points (`[start, end]`, world coordinates). nil
            /// for faces/vertices (#119).
            public let endpoints: [[Double]]?
            /// Unit tangent direction.
            ///
            /// Populated for LINE edges only (#119).
            public let direction: [Double]?
            /// Geometric centre of a circular edge (centre of curvature).
            ///
            /// Populated for circular edges only (#119).
            public let circleCenter: [Double]?
            /// Circle radius for a circular edge (#119); radius of a cylinder or sphere face (#249).
            public let radius: Double?
            /// Unit normal of a circular edge's plane (#119); unit axis of a cylinder face (#249).
            public let axis: [Double]?
            /// A point on a cylinder face's axis, paired with `axis` (#249).
            public let axisPoint: [Double]?
            /// Centre of a sphere face (#249).
            public let sphereCenter: [Double]?
            public let startAngle: Double?
            public let endAngle: Double?
            /// Adjacent faces in `faces()` index order, capped at `neighborLimit` (#199).
            public let neighbors: [FaceAdjacency.Neighbour]?
            /// True neighbour count, before any `neighborLimit` cap (#199).
            public let neighborCount: Int?
            /// True when `neighbors` was cut short by `neighborLimit` (#199).
            public let neighborsTruncated: Bool?
            /// Nearest overlapping anti-parallel planar face behind this one (#199).
            public let oppositeFace: OppositeFaces.Hit?
            /// A vertex's point as `[x, y, z]`, nil for faces and edges (SecondMouseAU/OCCTMCP#316).
            public let position: [Double]?

            public init(
                id: String, index: Int? = nil, surfaceType: String? = nil, curveType: String? = nil,
                area: Double? = nil, boundingBox: MetricsReport.BBox? = nil,
                center: [Double]? = nil, normal: [Double]? = nil,
                endpoints: [[Double]]? = nil, direction: [Double]? = nil,
                circleCenter: [Double]? = nil, radius: Double? = nil, axis: [Double]? = nil,
                axisPoint: [Double]? = nil, sphereCenter: [Double]? = nil,
                startAngle: Double? = nil, endAngle: Double? = nil,
                neighbors: [FaceAdjacency.Neighbour]? = nil, neighborCount: Int? = nil,
                neighborsTruncated: Bool? = nil, oppositeFace: OppositeFaces.Hit? = nil,
                position: [Double]? = nil
            ) {
                self.id = id
                self.index = index
                self.center = center
                self.normal = normal
                self.surfaceType = surfaceType
                self.curveType = curveType
                self.area = area
                self.boundingBox = boundingBox
                self.endpoints = endpoints
                self.direction = direction
                self.circleCenter = circleCenter
                self.radius = radius
                self.axis = axis
                self.axisPoint = axisPoint
                self.sphereCenter = sphereCenter
                self.startAngle = startAngle
                self.endAngle = endAngle
                self.neighbors = neighbors
                self.neighborCount = neighborCount
                self.neighborsTruncated = neighborsTruncated
                self.oppositeFace = oppositeFace
                self.position = position
            }
        }

        /// Set when an `exact` opposite-face request had to use the box test for some pairs.
        public let warnings: [String]?

        public init(
            entity: String, results: [Result], total: Int, matched: Int, truncated: Bool,
            warnings: [String]? = nil
        ) {
            self.entity = entity
            self.results = results
            self.total = total
            self.matched = matched
            self.truncated = truncated
            self.warnings = warnings
        }
    }

    /// Optional face-relation outputs of `query_topology` (#199).
    public struct FaceRelations {
        public var includeNeighbors = false
        public var neighborLimit = 16
        public var oppositeFaces = false
        public var oppositeMethod = "exact"
        /// Face count above which neighbours/opposites need a `limit` or a `filter`.
        public var maxUnlimitedFaces = 200
        public init() {}
    }

    /// The filter `query_topology` takes, which is the one `select_topology` takes.
    public typealias TopologyFilter = SelectionTools.Filter

    /// Lists the faces, edges or vertices of a body, or just the ones named by `indices`.
    ///
    /// `indices` are positions in the same `Shape.faces()` / `.edges()` / `.vertices()` order the
    /// rows' own `index` shows, and the answer holds one row per entry, in the order given, built
    /// by the same code as a row of the full query (SecondMouseAU/OCCTMCP#298). They select
    /// entities directly, so they cannot be combined with `filter` or `limit`, and the
    /// `maxUnlimitedFaces` guard counts the listed rows, repeats included.
    public static func queryTopology(
        bodyId: String,
        entity: String,
        filter: TopologyFilter = .init(),
        limit: Int? = nil,
        relations: FaceRelations = .init(),
        indices: [Int]? = nil,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        guard let method = OppositeFaces.Method(rawValue: relations.oppositeMethod) else {
            return .init("`oppositeMethod` must be exact or bbox.", isError: true)
        }
        guard relations.neighborLimit >= 1, relations.maxUnlimitedFaces >= 0 else {
            return .init(
                "`neighborLimit` must be >= 1 and `maxUnlimitedFaces` >= 0.", isError: true)
        }
        let wantsRelations = relations.includeNeighbors || relations.oppositeFaces
        if wantsRelations && entity != "face" {
            return .init(
                "includeNeighbors and oppositeFaces apply to entity \"face\" only.", isError: true)
        }
        if indices != nil, filter != TopologyFilter() || limit != nil {
            return .init(
                "query_topology: \(TopologyIndexSelection.conflictDescription)", isError: true)
        }
        let loaded: (manifest: ScriptManifest, body: BodyDescriptor, shape: Shape, path: String)
        do {
            loaded = try loadShape(bodyId: bodyId, store: store)
        } catch {
            return .init("query_topology: \(error)", isError: true)
        }
        let shape = loaded.shape
        var warnings: [String] = []

        var results: [QueryReport.Result] = []
        var totalScanned = 0
        var totalResultsBeforeLimit: Int?

        switch entity {
        case "face":
            let allFaces = shape.faces()
            if let indices,
                let error = TopologyIndexSelection.rangeError(
                    indices, entity: entity, count: allFaces.count)
            {
                return .init("query_topology: \(error)", isError: true)
            }
            let adjacency =
                relations.includeNeighbors ? FaceAdjacency.faceAdjacency(shape: shape) : nil
            let finder =
                relations.oppositeFaces
                ? OppositeFaces.Finder(faces: allFaces, method: method) : nil
            var rows: [(index: Int, face: Face, kind: String, area: Double)] = []
            for (i, face) in candidates(allFaces, at: indices) {
                let kind = String(describing: face.surfaceType)
                lazy var area = face.area()
                lazy var normal = SelectionTools.faceCenterAndNormal(face: face).1
                guard filter.matchesFace(surfaceType: kind, area: area, normal: normal) else {
                    continue
                }
                rows.append((i, face, kind, area))
            }
            // Only guard unbounded work: an explicit `limit` is the caller's consent to the cost.
            if wantsRelations, limit == nil, rows.count > relations.maxUnlimitedFaces {
                let remedy = indices == nil ? "a `limit` or a `filter`" : "fewer `indices`"
                return .init(
                    "includeNeighbors/oppositeFaces on \(rows.count) faces needs \(remedy)"
                        + " (or raise `maxUnlimitedFaces`, now \(relations.maxUnlimitedFaces)).",
                    isError: true)
            }
            // Relations are only worth computing for rows that survive the limit.
            let kept = limit.map { Array(rows.prefix($0)) } ?? rows
            for row in kept {
                let (center, normal) = SelectionTools.faceCenterAndNormal(face: row.face)
                let hasPoint = row.face.uvBounds != nil
                var neighbors: [FaceAdjacency.Neighbour]?
                var neighborCount: Int?
                var neighborsTruncated: Bool?
                if let adjacency {
                    let all = adjacency.neighbours[row.index] ?? []
                    neighbors = Array(all.prefix(relations.neighborLimit))
                    neighborCount = all.count
                    neighborsTruncated = all.count > relations.neighborLimit
                }
                let faceGeom = SelectionTools.faceGeometryFields(
                    face: row.face, surfaceType: row.kind)
                results.append(
                    .init(
                        id: "face[\(row.index)]",
                        index: row.index,
                        surfaceType: row.kind,
                        curveType: nil,
                        area: row.area,
                        boundingBox: nil,
                        center: hasPoint ? [center.x, center.y, center.z] : nil,
                        normal: normal.map { [$0.x, $0.y, $0.z] },
                        radius: faceGeom.radius,
                        axis: faceGeom.axis,
                        axisPoint: faceGeom.axisPoint,
                        sphereCenter: faceGeom.sphereCenter,
                        neighbors: neighbors,
                        neighborCount: neighborCount,
                        neighborsTruncated: neighborsTruncated,
                        oppositeFace: finder?.opposite(of: row.index)
                    ))
            }
            if let finder, finder.fallbackCount > 0 {
                warnings.append(
                    "oppositeMethod exact could not trace an outline for \(finder.fallbackCount) reported oppositeFace hit(s); the bbox test decided those (see oppositeFace.method)."
                )
            }
            totalScanned = allFaces.count
            totalResultsBeforeLimit = rows.count
        case "edge":
            let allEdges = shape.edges()
            if let indices,
                let error = TopologyIndexSelection.rangeError(
                    indices, entity: entity, count: allEdges.count)
            {
                return .init("query_topology: \(error)", isError: true)
            }
            totalScanned = allEdges.count
            for (i, edge) in candidates(allEdges, at: indices) {
                let kind = String(describing: edge.curveType)
                guard filter.matchesEdge(curveType: kind, length: edge.length) else { continue }
                let geom = SelectionTools.edgeGeometryFields(edge: edge)
                results.append(
                    .init(
                        id: "edge[\(i)]",
                        index: i,
                        curveType: kind,
                        endpoints: geom.endpoints,
                        direction: geom.direction,
                        circleCenter: geom.circleCenter,
                        radius: geom.radius,
                        axis: geom.axis,
                        startAngle: geom.startAngle,
                        endAngle: geom.endAngle
                    ))
            }
        case "vertex":
            let allVertices = shape.vertices()
            if let indices,
                let error = TopologyIndexSelection.rangeError(
                    indices, entity: entity, count: allVertices.count)
            {
                return .init("query_topology: \(error)", isError: true)
            }
            totalScanned = allVertices.count
            for (i, point) in candidates(allVertices, at: indices) {
                results.append(
                    .init(
                        id: "vertex[\(i)]",
                        index: i,
                        surfaceType: nil,
                        curveType: nil,
                        area: nil,
                        boundingBox: nil,
                        position: position(of: point)
                    ))
            }
        default:
            return .init(
                "Unknown entity '\(entity)'. Expected one of: face, edge, vertex.", isError: true)
        }

        let matched = totalResultsBeforeLimit ?? results.count
        let truncated = limit.map { matched > $0 } ?? false
        if totalResultsBeforeLimit == nil, let n = limit { results = Array(results.prefix(n)) }

        return encode(
            QueryReport(
                entity: entity,
                results: results,
                total: totalScanned,
                matched: matched,
                truncated: truncated,
                warnings: warnings.isEmpty ? nil : warnings
            ))
    }

    /// The sentence the `query_topology` description uses to say what a vertex row carries.
    static let vertexFieldsSentence =
        "Vertex results carry `position` ([x, y, z]), the vertex's point in the same coordinates"
        + " as a face's `center` and an edge's `endpoints`."

    /// A vertex's point as the `position` of its row, with a negative zero written as zero.
    static func position(of point: SIMD3<Double>) -> [Double] {
        let p = SelectionTools.centerOrZero(point)
        return [p.x, p.y, p.z]
    }

    /// Pairs each entity with its enumeration index: all of them, or only the ones at `indices`.
    ///
    /// `indices` must already be checked against `all.count`, as `rangeError` does, and the pairs
    /// follow `indices` order, repeats included.
    private static func candidates<Element>(
        _ all: [Element], at indices: [Int]?
    ) -> [(offset: Int, element: Element)] {
        guard let indices else { return Array(all.enumerated()) }
        return indices.map { ($0, all[$0]) }
    }

    // ── measure_distance ───────────────────────────────────────────────

    public struct DistanceReport: Encodable {
        public let minDistance: Double
        /// Whether the two ends are parallel planar faces, or nil (the key is omitted) where
        /// that is not defined.
        public let isParallel: Bool?
        public let contacts: [Contact]

        public struct Contact: Encodable {
            public let fromPoint: [Double]
            public let toPoint: [Double]
            public let distance: Double
        }
    }

    /// The angle in radians within which two planar faces' normals count as parallel.
    ///
    /// It is OCCTSwift's own default for `Face.isParallel(to:toleranceRadians:)` (0.0057
    /// degrees) and the bound `Face.isCoplanar(with:tolerance:)` applies to its normals, so
    /// this tool and the kernel's face predicates agree on which pairs are parallel.
    static let parallelToleranceRadians = 1e-4

    /// Whether two measured shapes are parallel planar faces, or nil where that is undefined.
    ///
    /// Parallel means the normals are parallel or antiparallel within
    /// `parallelToleranceRadians`, so coplanar faces count. Anything but a pair of single
    /// planar faces (a body, an edge, a vertex, a cylinder or any other curved face) has no
    /// one normal to compare and answers nil. It never answers false there: false says the
    /// shapes are not parallel, which cannot be said of them.
    static func planarFacesAreParallel(_ from: Shape, _ to: Shape) -> Bool? {
        guard let fromFace = Face(from), let toFace = Face(to),
            fromFace.surfaceType == .plane, toFace.surfaceType == .plane
        else { return nil }
        return fromFace.isParallel(to: toFace, toleranceRadians: parallelToleranceRadians)
    }

    /// Minimum distance between two bodies, or between sub-shapes of them (#249).
    ///
    /// `from` / `to` each take a selectionId or a `kind[index]` reference (see
    /// `resolveDistanceTarget`); left nil, the whole body named by
    /// `fromBodyId` / `toBodyId` is measured.
    public static func measureDistance(
        fromBodyId: String? = nil,
        toBodyId: String? = nil,
        from fromRef: String? = nil,
        to toRef: String? = nil,
        computeContacts: Bool = false,
        store: ManifestStore = ManifestStore(),
        registry: SelectionRegistry = .shared
    ) async -> ToolText {
        let fromShape: Shape
        let toShape: Shape
        do {
            let fromTarget = try await resolveDistanceTarget(
                ref: fromRef, bodyId: fromBodyId, fallbackBodyId: nil, role: "from",
                store: store, registry: registry)
            let toTarget = try await resolveDistanceTarget(
                ref: toRef, bodyId: toBodyId, fallbackBodyId: fromTarget.bodyId, role: "to",
                store: store, registry: registry)
            fromShape = fromTarget.shape
            toShape = toTarget.shape
        } catch {
            return .init("measure_distance: \(error)", isError: true)
        }

        let isParallel = planarFacesAreParallel(fromShape, toShape)
        if !computeContacts {
            guard let dist = fromShape.minDistance(to: toShape) else {
                return .init("Distance computation failed.", isError: true)
            }
            return encode(DistanceReport(minDistance: dist, isParallel: isParallel, contacts: []))
        }

        guard let solutions = fromShape.allDistanceSolutions(to: toShape, maxSolutions: 32) else {
            return .init("Distance computation failed.", isError: true)
        }
        let minD = solutions.map(\.distance).min() ?? .infinity
        let contacts = solutions.map {
            DistanceReport.Contact(
                fromPoint: [$0.point1.x, $0.point1.y, $0.point1.z],
                toPoint: [$0.point2.x, $0.point2.y, $0.point2.z],
                distance: $0.distance
            )
        }
        return encode(
            DistanceReport(minDistance: minD, isParallel: isParallel, contacts: contacts))
    }

    // ── shared encoder ─────────────────────────────────────────────────

    static func encode<T: Encodable>(
        _ value: T, formatting: JSONEncoder.OutputFormatting = [.prettyPrinted, .sortedKeys]
    ) -> ToolText {
        let encoder = JSONEncoder()
        encoder.outputFormatting = formatting
        do {
            let data = try encoder.encode(value)
            return .init(String(data: data, encoding: .utf8) ?? "{}")
        } catch {
            return .init("Failed to encode result: \(error.localizedDescription)", isError: true)
        }
    }
}

extension IntrospectionTools.ToolError: LocalizedError {
    /// So `error.localizedDescription` carries the message, as it does for `ManifestError`.
    public var errorDescription: String? { description }
}
