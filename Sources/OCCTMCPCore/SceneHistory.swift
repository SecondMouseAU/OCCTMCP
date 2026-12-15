// SceneHistory: in-memory ring buffer of recent manifest snapshots.
// `compare_versions` reads from it. Every scene-mutating tool records the
// manifest it replaced, once its write has succeeded (a refused or failed
// call records nothing), so the next compare can diff current vs prior.
//
// Singleton wrapped in an actor so it's safe to call from any
// concurrent tool handler.

import Foundation
import ScriptHarness

public actor SceneHistory {
    private static let scope = DirectoryScoped<SceneHistory> { SceneHistory() }
    public static var shared: SceneHistory { scope.current }

    public static let maxSnapshots = 10

    public init() {}

    private var snapshots: [ScriptManifest] = []

    /// Capture the current manifest into the ring.
    ///
    /// No-op if the
    /// manifest doesn't exist or fails to parse.
    public func snapshot(store: ManifestStore = ManifestStore()) async {
        guard let manifest = try? store.read() else { return }
        snapshots.append(manifest)
        if snapshots.count > Self.maxSnapshots {
            snapshots.removeFirst()
        }
    }

    /// Push a manifest the caller already holds, for a writer that learns the previous state under
    /// the manifest lock and records it once its write has succeeded.
    func record(_ manifest: ScriptManifest) {
        snapshots.append(manifest)
        if snapshots.count > Self.maxSnapshots {
            snapshots.removeFirst()
        }
    }

    public func count() -> Int { snapshots.count }

    public func clear() { snapshots.removeAll() }

    /// Return the snapshot from `since` runs back, or nil when the
    /// history is shallower than that.
    public func snapshot(since: Int) -> ScriptManifest? {
        // Bounded before subtracting: `count - Int.min` overflows.
        guard since >= 1, since <= snapshots.count else { return nil }
        return snapshots[snapshots.count - since]
    }
}
