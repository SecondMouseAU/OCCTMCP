// RendererAccess (SecondMouseAU/OCCTMCP#311): a missing shader bundle is a tool error, never a
// dead server.
//
// OCCTSwiftViewport's `Bundle.module` accessor is a `fatalError` when its resource bundle is not
// beside the executable, so the check has to happen before the renderer is built. These tests
// cover the check itself and that every tool goes through it. The case that matters most, a real
// server binary started without the bundle, is in `RendererBundleIntegrationTests`.

import Foundation
@testable import OCCTMCPCore
import Testing

@Suite("RendererAccess")
struct RendererAccessTests {

    /// A fresh temporary directory, removed by the caller's `defer`.
    private func scratchDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("renderer-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("a directory that holds the bundle is accepted")
    func bundlePresent() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent(RendererAccess.bundleName),
            withIntermediateDirectories: true)

        #expect(RendererAccess.missingBundleMessage(searching: [directory]) == nil)
    }

    @Test("a directory without the bundle gives an error that names the bundle and the directory")
    func bundleMissing() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let message = try #require(RendererAccess.missingBundleMessage(searching: [directory]))
        #expect(message.contains(RendererAccess.bundleName))
        #expect(message.contains(directory.path))
        #expect(message.contains("scripts/install-server.sh"))
    }

    @Test("a directory that does not exist counts as missing")
    func directoryMissing() {
        let nowhere = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")
        #expect(RendererAccess.missingBundleMessage(searching: [nowhere]) != nil)
    }

    @Test("a plain file with the bundle's name is not a bundle")
    func fileIsNotABundle() throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent(RendererAccess.bundleName))

        #expect(RendererAccess.missingBundleMessage(searching: [directory]) != nil)
    }

    @Test("the bundle in any one of several directories is enough")
    func anyDirectoryWillDo() throws {
        let empty = try scratchDirectory()
        let holder = try scratchDirectory()
        defer {
            try? FileManager.default.removeItem(at: empty)
            try? FileManager.default.removeItem(at: holder)
        }
        try FileManager.default.createDirectory(
            at: holder.appendingPathComponent(RendererAccess.bundleName),
            withIntermediateDirectories: true)

        #expect(RendererAccess.missingBundleMessage(searching: [empty, holder]) == nil)
    }

    @Test("the search directories have no repeats and include the executable's directory")
    func searchDirectoriesAreDistinct() {
        let directories = RendererAccess.searchDirectories()
        #expect(!directories.isEmpty)
        #expect(Set(directories.map(\.path)).count == directories.count)
        #expect(directories.contains(Bundle.main.bundleURL.standardizedFileURL))
    }

    #if DEBUG
        @Test("a debug build also searches the directory PACKAGE_RESOURCE_BUNDLE_PATH names")
        func debugOverrideIsSearched() throws {
            let holder = try scratchDirectory()
            defer { try? FileManager.default.removeItem(at: holder) }
            try FileManager.default.createDirectory(
                at: holder.appendingPathComponent(RendererAccess.bundleName),
                withIntermediateDirectories: true)

            let directories = RendererAccess.searchDirectories(
                environment: ["PACKAGE_RESOURCE_BUNDLE_PATH": holder.path])
            #expect(directories.first?.path == holder.standardizedFileURL.path)
            #expect(RendererAccess.missingBundleMessage(searching: directories) == nil)
        }
    #endif

    @Test("under swift test the real search finds the bundle SwiftPM built beside the tests")
    func realSearchFindsTheBuiltBundle() {
        // If this fails, the directories above no longer match where SwiftPM's generated accessor
        // looks, and every renderer tool would answer "cannot render" on a machine that can.
        #expect(RendererAccess.missingBundleMessage() == nil)
    }

    @Test("the failure message is the bundle's when it is missing, the Metal device's otherwise")
    func failureMessageNamesTheCause() {
        let message = RendererAccess.failureMessage()
        if RendererAccess.missingBundleMessage() == nil {
            #expect(message.contains("no Metal device"))
        } else {
            #expect(message.contains(RendererAccess.bundleName))
        }
    }

    @Test("no tool builds the renderer except through RendererAccess")
    func onlyRendererAccessConstructsTheRenderer() throws {
        // Constructing `OffscreenRenderer` anywhere else skips the bundle check and puts the
        // process back one `fatalError` from dying on a binary installed without its bundle.
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/OCCTMCPCore")
        let enumerator = try #require(
            FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var offenders: [String] = []
        var scanned = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            scanned += 1
            guard file.lastPathComponent != "RendererAccess.swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for (number, line) in text.split(
                separator: "\n", omittingEmptySubsequences: false
            ).enumerated() where line.contains("OffscreenRenderer(") {
                offenders.append("\(file.lastPathComponent):\(number + 1)")
            }
        }
        #expect(scanned > 50, "the scan found only \(scanned) source files; is the path right?")
        #expect(
            offenders.isEmpty, "construct the renderer through RendererAccess.make(): \(offenders)")
    }
}
