// RendererAccess: the one place the offscreen renderer is built (SecondMouseAU/OCCTMCP#311).
//
// OCCTSwiftViewport reads its shaders from a SwiftPM resource bundle, found through
// `Bundle.module`. The accessor SwiftPM generates for that is a `fatalError` when the bundle is
// not found, so a server binary copied away from its build directory is killed by the first
// renderer it builds, and nothing in a tool can catch it. The renderer's `init?()` returns `nil`
// for a missing Metal device, never for this. Checking for the bundle first turns the crash into
// a tool error. The real fix is OCCTSwiftViewport's (SecondMouseAU/OCCTSwiftViewport#276).

import Foundation
import OCCTSwiftViewport

/// Builds the offscreen renderer, and says why when it cannot.
///
/// Every tool that renders goes through `make()`, so the bundle check cannot be skipped by a
/// new call site: a test scans the sources for a direct `OffscreenRenderer` construction.
enum RendererAccess {

    /// The resource bundle OCCTSwiftViewport reads its shaders from.
    static let bundleName = "OCCTSwiftViewport_OCCTSwiftViewport.bundle"

    /// The directories SwiftPM's generated accessor looks in for the bundle, without repeats.
    ///
    /// Read from the accessor SwiftPM generated for OCCTSwiftViewport: the app resources
    /// directory, the directory of the image the code is linked into, and the executable's
    /// directory, which for a command-line tool are all the directory the binary is in. A debug
    /// build tries a directory named by `PACKAGE_RESOURCE_BUNDLE_PATH` (or the older
    /// `PACKAGE_RESOURCE_BUNDLE_URL`) first, and so does this.
    ///
    /// That is the accessor the toolchain here generates, the one that ended the process in #311
    /// with the build directory still on disk. SwiftPM's native build system generates a
    /// different one, which also falls back to the absolute path of the build directory. This
    /// does not mirror that path, so on such a toolchain a binary copied away while its `.build`
    /// still exists is refused here although the accessor would have found the bundle. That errs
    /// toward refusing, and the error says how to install.
    static func searchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var candidates: [URL?] = []
        #if DEBUG
            if let override = environment["PACKAGE_RESOURCE_BUNDLE_PATH"]
                ?? environment["PACKAGE_RESOURCE_BUNDLE_URL"]
            {
                candidates.append(URL(fileURLWithPath: override))
            }
        #endif
        candidates += [
            Bundle.main.resourceURL,
            Bundle(for: BundleLocator.self).resourceURL,
            Bundle.main.bundleURL,
        ]
        var seen = Set<String>()
        return candidates.compactMap { $0?.standardizedFileURL }.filter {
            seen.insert($0.path).inserted
        }
    }

    /// An error that names the missing bundle, or `nil` when one of `directories` holds it.
    static func missingBundleMessage(
        searching directories: [URL] = searchDirectories()
    ) -> String? {
        let fileManager = FileManager.default
        for directory in directories {
            var isDirectory: ObjCBool = false
            let path = directory.appendingPathComponent(bundleName).path
            if fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                isDirectory.boolValue
            {
                return nil
            }
        }
        let looked = directories.map(\.path).joined(separator: ", ")
        return
            "Cannot render: the shader bundle \(bundleName) is not beside the server binary "
            + "(looked in \(looked)). Install the server with scripts/install-server.sh, or copy "
            + "the bundle from the build directory (.build/release) into the directory that "
            + "holds occtmcp-server."
    }

    /// A renderer, or `nil` when the shader bundle is missing or there is no Metal device.
    ///
    /// On the main actor, as `OffscreenRenderer.init()` is and as every tool that renders is.
    @MainActor
    static func make() -> OffscreenRenderer? {
        guard missingBundleMessage() == nil else { return nil }
        return OffscreenRenderer()
    }

    /// What to tell the caller after `make()` returned `nil`.
    static func failureMessage() -> String {
        missingBundleMessage() ?? "OffscreenRenderer init failed (no Metal device available)."
    }

    /// A class for `Bundle(for:)` to find the image this code is linked into.
    private final class BundleLocator {}
}
