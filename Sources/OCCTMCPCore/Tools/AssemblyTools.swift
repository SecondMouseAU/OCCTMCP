// AssemblyTools: inspect_assembly walks an XCAF Document tree.
// set_assembly_metadata is intentionally deferred to a follow-up: the
// Document API in OCCTSwift v0.165 has setColor/setMaterial but no
// comprehensive metadata-write surface yet.

import Foundation
import OCCTSwift
import ScriptHarness

public enum AssemblyTools {

    public struct InspectReport: Encodable {
        public let root: Node?
        public let totalComponents: Int
        public let totalInstances: Int
        public let totalReferences: Int

        public struct Node: Encodable {
            public let id: String
            public let name: String?
            public let isAssembly: Bool
            public let transform: [Float]
            public let color: [Float]?
            public let children: [Node]
            public let referredTo: ReferredTo?
        }
        public struct ReferredTo: Encodable {
            public let labelId: String
            public let name: String?
        }
    }

    public static func inspectAssembly(
        bodyId: String? = nil,
        inputPath: String? = nil,
        depth: Int? = nil,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        // Neither wins silently (#373).
        if bodyId != nil, inputPath != nil {
            return .init(
                "inspect_assembly: `bodyId` and `inputPath` do not go together. To inspect a "
                    + "scene body's own file, leave `inputPath` out. To inspect a file on disk, "
                    + "leave `bodyId` out.",
                isError: true)
        }
        let path: String
        if let p = inputPath {
            guard FileManager.default.fileExists(atPath: p) else {
                return .init("File not found: \(p)", isError: true)
            }
            path = p
        } else if let id = bodyId {
            let manifest: ScriptManifest
            do { manifest = try store.requireScene() } catch { return .manifestFailure(error) }
            guard let body = manifest.body(withId: id) else {
                return .init("Body not found: \(id)", isError: true)
            }
            let outputDir = (store.path as NSString).deletingLastPathComponent
            path = "\(outputDir)/\(body.file)"
        } else {
            return .init("inspect_assembly requires either bodyId or inputPath.", isError: true)
        }

        let ext = (path as NSString).pathExtension.lowercased()
        // BREP files carry no XCAF metadata; return a degenerate
        // single-node response so callers don't have to special-case.
        if ext == "brep" {
            return IntrospectionTools.encode(
                InspectReport(
                    root: .init(
                        id: "label_0",
                        name: (path as NSString).lastPathComponent,
                        isAssembly: false,
                        transform: identityTransform(),
                        color: nil,
                        children: [],
                        referredTo: nil
                    ),
                    totalComponents: 1,
                    totalInstances: 0,
                    totalReferences: 0
                ))
        }

        let document: Document
        switch ext {
        case "step", "stp":
            guard
                let d = Document.loadSTEP(
                    from: URL(fileURLWithPath: path), modes: STEPReaderModes())
            else {
                return .init("Failed to load STEP at \(path).", isError: true)
            }
            document = d
        case "xbf":
            switch loadXBF(at: path) {
            case .success(let d): document = d
            case .failure(let message): return .init(message, isError: true)
            }
        default:
            return .init("Unsupported extension '\(ext)' for inspect_assembly.", isError: true)
        }

        var components = 0
        var instances = 0
        var references = 0
        let roots = document.rootNodes
        let nodes = roots.map {
            walk(
                $0, currentDepth: 0, maxDepth: depth, components: &components,
                instances: &instances, references: &references)
        }

        let root: InspectReport.Node?
        if nodes.count == 1 {
            root = nodes[0]
        } else if !nodes.isEmpty {
            // Synthetic root that wraps multiple top-level nodes.
            root = .init(
                id: "label_0",
                name: (path as NSString).lastPathComponent,
                isAssembly: true,
                transform: identityTransform(),
                color: nil,
                children: nodes,
                referredTo: nil
            )
        } else {
            root = nil
        }
        return IntrospectionTools.encode(
            InspectReport(
                root: root,
                totalComponents: components,
                totalInstances: instances,
                totalReferences: references
            ))
    }

    enum XBFLoadResult {
        case success(Document)
        case failure(String)
    }

    /// Load a binary OCAF (.xbf) file with the OCAF reader, not the STEP reader.
    ///
    /// OCCT's `Open` segfaults on an empty file or one that is not OCAF at all, so the binary
    /// OCAF magic is checked first and anything else is refused before the reader sees it.
    static func loadXBF(at path: String) -> XBFLoadResult {
        let magic = Data("BINFILE".utf8)
        let head = FileHandle(forReadingAtPath: path).flatMap { handle -> Data? in
            defer { try? handle.close() }
            return try? handle.read(upToCount: magic.count)
        }
        guard head == magic else {
            return .failure(
                "Failed to load XBF at \(path): not a binary OCAF file (no BINFILE header).")
        }
        let loaded = Document.loadOCAF(from: path)
        guard let document = loaded.document, loaded.status == .ok else {
            return .failure("Failed to load XBF at \(path): reader status \(loaded.status).")
        }
        return .success(document)
    }

    static func walk(
        _ node: AssemblyNode,
        currentDepth: Int,
        maxDepth: Int?,
        components: inout Int,
        instances: inout Int,
        references: inout Int
    ) -> InspectReport.Node {
        components += 1
        if node.isReference { references += 1 }
        if !node.isAssembly { instances += 1 }

        let nextDepth = currentDepth + 1
        let children: [InspectReport.Node]
        if let m = maxDepth, currentDepth >= m {
            children = []
        } else {
            children = node.children.map {
                walk(
                    $0, currentDepth: nextDepth, maxDepth: maxDepth, components: &components,
                    instances: &instances, references: &references)
            }
        }

        let referredTo: InspectReport.ReferredTo? = node.referredNode.map {
            .init(labelId: "label_\($0.labelId)", name: $0.name)
        }
        let colorArr: [Float]? = node.color.map {
            [Float($0.red), Float($0.green), Float($0.blue), Float($0.alpha)]
        }
        return .init(
            id: "label_\(node.labelId)",
            name: node.name,
            isAssembly: node.isAssembly,
            transform: flatten(node.transform),
            color: colorArr,
            children: children,
            referredTo: referredTo
        )
    }

    static func flatten(_ m: Matrix4x4F) -> [Float] {
        m.columnMajorElements
    }

    static func identityTransform() -> [Float] {
        return [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    }
}

// MARK: - set_assembly_metadata

extension AssemblyTools {

    public struct MetadataReport: Encodable {
        public let outputPath: String
        public let applied: [String: String]
    }

    public enum MetadataScope: String {
        case document, component
    }

    public struct AssemblyMetadata {
        public var title: String?
        public var drawnBy: String?
        public var material: String?
        public var weight: Double?
        public var revision: String?
        public var partNumber: String?
        public var customAttrs: [String: String]
        public init(
            title: String? = nil,
            drawnBy: String? = nil,
            material: String? = nil,
            weight: Double? = nil,
            revision: String? = nil,
            partNumber: String? = nil,
            customAttrs: [String: String] = [:]
        ) {
            self.title = title
            self.drawnBy = drawnBy
            self.material = material
            self.weight = weight
            self.revision = revision
            self.partNumber = partNumber
            self.customAttrs = customAttrs
        }
    }

    /// Write XCAF metadata onto a Document, save as OCAF binary (.xbf).
    ///
    /// Mirrors `occtkit set-metadata`: same TDataStd_NamedData key set,
    /// same BinXCAF storage format.
    public static func setAssemblyMetadata(
        inputPath: String,
        outputPath: String,
        scope: MetadataScope = .document,
        componentId: Int64? = nil,
        metadata: AssemblyMetadata,
        store: ManifestStore = ManifestStore()
    ) async -> ToolText {
        let output: CallerOutput
        do {
            output = try CallerOutput(
                path: outputPath, tool: "set_assembly_metadata", argument: "outputPath",
                store: store)
        } catch {
            return .manifestFailure(error)
        }
        guard FileManager.default.fileExists(atPath: inputPath) else {
            return .init("File not found: \(inputPath)", isError: true)
        }
        let ext = (inputPath as NSString).pathExtension.lowercased()
        let document: Document
        switch ext {
        case "step", "stp":
            guard
                let d = Document.loadSTEP(
                    from: URL(fileURLWithPath: inputPath),
                    modes: STEPReaderModes()
                )
            else {
                return .init("Failed to load STEP at \(inputPath).", isError: true)
            }
            document = d
        case "xbf":
            switch loadXBF(at: inputPath) {
            case .success(let d): document = d
            case .failure(let message): return .init(message, isError: true)
            }
        default:
            return .init("Unsupported extension '.\(ext)'. Pass STEP or XBF.", isError: true)
        }

        let target: AssemblyNode
        switch scope {
        case .document:
            guard let main = document.mainLabel ?? document.rootNodes.first else {
                return .init(
                    "Document has no main / root label to attach metadata to.", isError: true)
            }
            target = main
        case .component:
            guard let id = componentId else {
                return .init("componentId is required when scope=component.", isError: true)
            }
            guard let node = document.node(at: id) else {
                return .init("No component with labelId \(id) in document.", isError: true)
            }
            target = node
        }

        var applied: [String: String] = [:]
        if let v = metadata.title {
            _ = target.setNamedString("title", value: v)
            applied["title"] = v
        }
        if let v = metadata.drawnBy {
            _ = target.setNamedString("drawnBy", value: v)
            applied["drawnBy"] = v
        }
        if let v = metadata.material {
            _ = target.setNamedString("material", value: v)
            applied["material"] = v
        }
        if let v = metadata.weight {
            _ = target.setNamedReal("weight", value: v)
            applied["weight"] = "\(v)"
        }
        if let v = metadata.revision {
            _ = target.setNamedString("revision", value: v)
            applied["revision"] = v
        }
        if let v = metadata.partNumber {
            _ = target.setNamedString("partNumber", value: v)
            applied["partNumber"] = v
        }
        if scope == .component, let v = metadata.title { _ = target.setName(v) }

        for (k, v) in metadata.customAttrs {
            _ = target.setNamedString(k, value: v)
            applied[k] = v
        }

        document.defineAllFormats()
        _ = document.setStorageFormat("BinXCAF")
        do {
            try output.write(createsDirectory: true) { staged in
                let status = document.saveOCAF(to: staged)
                guard status == .ok else { throw SaveFailure(status: "\(status)") }
            }
        } catch let error as SaveFailure {
            return .init(
                "Failed to save OCAF document at \(outputPath): \(error.status)", isError: true)
        } catch let error as ManifestError {
            return .manifestFailure(error)
        } catch let error as BodyFileError {
            return .manifestFailure(error)
        } catch {
            return .init(
                "Failed to save OCAF document at \(outputPath): \(error.localizedDescription)",
                isError: true)
        }

        return IntrospectionTools.encode(
            MetadataReport(
                outputPath: outputPath,
                applied: applied
            ))
    }
}

/// An OCAF save that did not answer `ok`.
private struct SaveFailure: Error {
    let status: String
}
