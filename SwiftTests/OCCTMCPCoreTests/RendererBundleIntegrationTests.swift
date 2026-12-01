// A real occtmcp-server started without its shader bundle (SecondMouseAU/OCCTMCP#311).
//
// Before the fix, `render_preview` ended the server process with a `fatalError` from SwiftPM's
// generated `Bundle.module` when the binary had been copied away from the build directory.
// These tests copy the built binary into an empty directory, once alone and once with the bundle
// beside it, and drive it over stdio.
//
// Slow, and needs the binary built first (`swift build`), like `IntegrationTests`.
// `.serialized` because the harness points OCCTMCP_OUTPUT_DIR at a tempdir.

import Foundation
import MCP
@testable import OCCTMCPCore
import OCCTSwift
import ScriptHarness
import Testing

@Suite("renderer bundle (stdio)", .serialized)
struct RendererBundleIntegrationTests {

    /// The binary copied into an empty directory, and the scene it serves.
    private struct Setup {
        let root: URL
        let copiedBinary: URL
        let scene: String

        /// Copies the bundle from the build directory next to the copied binary.
        func addBundle(from buildDirectory: URL) throws {
            try FileManager.default.copyItem(
                at: buildDirectory.appendingPathComponent(RendererAccess.bundleName),
                to: root.appendingPathComponent(RendererAccess.bundleName))
        }
    }

    private static func makeSetup(binary: URL) throws -> Setup {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("occtmcp-it-bundle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let copied = root.appendingPathComponent("occtmcp-server")
        try FileManager.default.copyItem(at: binary, to: copied)

        let scene = root.appendingPathComponent("scene").path
        try FileManager.default.createDirectory(atPath: scene, withIntermediateDirectories: true)
        let cylinder = try #require(Shape.cylinder(radius: 10, height: 20))
        try Exporter.writeBREP(shape: cylinder, to: URL(fileURLWithPath: "\(scene)/cyl.brep"))
        try ManifestStore(path: "\(scene)/manifest.json").write(
            ScriptManifest(
                description: "Renderer bundle test scene",
                bodies: [BodyDescriptor(id: "cyl", file: "cyl.brep", color: [0.8, 0.7, 0.3, 1])]
            ))
        return Setup(root: root, copiedBinary: copied, scene: scene)
    }

    /// Sends `render_preview` for the scene's body and returns the response.
    private static func render(_ harness: Harness, to png: String, id: Int) throws -> [String:
        Value]
    {
        try harness.send(
            .init(
                id: id, method: "tools/call",
                params: .object([
                    "name": .string("render_preview"),
                    "arguments": .object([
                        "outputPath": .string(png),
                        "options": .object(["width": .int(320), "height": .int(240)]),
                    ]),
                ])))
        return try harness.recv(timeout: 30)
    }

    @Test("a server without the bundle answers render_preview with an error and keeps serving")
    func aloneKeepsServing() throws {
        guard let binary = IntegrationTests.binaryURL else {
            Issue.record("Binary not built; run `swift build` first.")
            return
        }
        let setup = try Self.makeSetup(binary: binary)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let harness = try Harness(
            binary: setup.copiedBinary, extraEnv: ["OCCTMCP_OUTPUT_DIR": setup.scene])
        defer { harness.terminate() }
        try harness.handshake()

        let png = "\(setup.scene)/render.png"
        let response = try Self.render(harness, to: png, id: 10)
        guard case .object(let result)? = response["result"],
            case .array(let content)? = result["content"],
            case .object(let first)? = content.first,
            let text = first["text"]?.stringValue
        else {
            Issue.record("render_preview gave no result object: \(response)")
            return
        }
        #expect(result["isError"] == .bool(true), "expected a tool error, got: \(text)")
        #expect(
            text.contains(RendererAccess.bundleName), "the error should name the bundle: \(text)")
        #expect(!FileManager.default.fileExists(atPath: png))

        // The server is still alive: a later request is answered.
        try harness.send(.init(id: 11, method: "tools/list", params: .object([:])))
        let list = try harness.recv(timeout: 10)
        guard case .object(let listResult)? = list["result"],
            case .array(let tools)? = listResult["tools"]
        else {
            Issue.record("tools/list after the failed render was not answered: \(list)")
            return
        }
        #expect(!tools.isEmpty)
    }

    @Test("the same server with the bundle beside it renders")
    func withBundleRenders() throws {
        guard let binary = IntegrationTests.binaryURL else {
            Issue.record("Binary not built; run `swift build` first.")
            return
        }
        let buildDirectory = binary.deletingLastPathComponent()
        guard
            FileManager.default.fileExists(
                atPath: buildDirectory.appendingPathComponent(RendererAccess.bundleName).path)
        else {
            Issue.record("No \(RendererAccess.bundleName) in \(buildDirectory.path).")
            return
        }
        let setup = try Self.makeSetup(binary: binary)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        try setup.addBundle(from: buildDirectory)
        let harness = try Harness(
            binary: setup.copiedBinary, extraEnv: ["OCCTMCP_OUTPUT_DIR": setup.scene])
        defer { harness.terminate() }
        try harness.handshake()

        let png = "\(setup.scene)/render.png"
        let response = try Self.render(harness, to: png, id: 20)
        guard case .object(let result)? = response["result"] else {
            Issue.record("render_preview gave no result object: \(response)")
            return
        }
        #expect(result["isError"] != .bool(true), "render_preview failed: \(response)")
        let size =
            (try? FileManager.default.attributesOfItem(atPath: png)[.size] as? Int) ?? 0
        #expect(size > 1_000, "the PNG was \(size) bytes")
    }
}
