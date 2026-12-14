// apply_feature names a field that was left out, sent as null or of the wrong type
// (SecondMouseAU/OCCTMCP#357).
//
// tests/fixtures/apply-feature-fields.json lists what FeatureReconstructor reads for each kind.
// These tests hold it to the kernel, and tests/unit/apply-feature.test.mjs holds the Node server's
// copy of it to the same file.

import Foundation
import MCP
@testable import OCCTMCPCore
import Testing

extension FeatureToolsErrorPathTests {

    /// Every field the reconstructor reads for one kind, and which of them it can do without.
    struct KindFields: Decodable {
        let feature: [String: Value]
        let optional: [String]

        var required: [String] {
            feature.keys.filter { !optional.contains($0) }.sorted()
        }
    }

    static func fieldsByKind() throws -> [String: KindFields] {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../tests/fixtures/apply-feature-fields.json")
        let kinds = try JSONDecoder().decode(
            [String: KindFields].self, from: Data(contentsOf: url))
        try #require(kinds.keys.sorted() == FeatureTools.featureKinds.sorted())
        try #require(kinds.values.map(\.required.count).reduce(0, +) == 17)
        return kinds
    }

    /// Apply `fields` as a `kind`, and require that it is refused with `message` and writes nothing.
    func expectRefusal(
        _ kind: String, _ fields: [String: Value], _ message: String
    ) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        let history = SceneHistory()
        var feature = fields
        feature["kind"] = .string(kind)
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: .object(feature), store: store, history: history)
        #expect(result.isError, "\(kind) \(fields)")
        #expect(result.text == message, "\(kind) \(fields)")
        #expect(try sceneFiles(store) == before)
        #expect(await history.count() == 0)
    }

    @Test("apply_feature: a required field left out or null is an error that names it")
    func missingField() async throws {
        for (kind, fields) in try Self.fieldsByKind() {
            for key in fields.required {
                let message = "apply_feature: `feature.\(key)` is required for kind \"\(kind)\"."
                var sent = fields.feature
                sent[key] = nil
                try await expectRefusal(kind, sent, message)
                sent[key] = .null
                try await expectRefusal(kind, sent, message)
            }
        }
    }

    @Test("apply_feature: a number or string of the wrong type is an error that names it")
    func wrongTypeField() async throws {
        var checked = 0
        for (kind, fields) in try Self.fieldsByKind() {
            for (key, value) in fields.feature {
                let wrong: (Value, String)
                switch value {
                case .int, .double: wrong = (.string("2"), "a number, got a string")
                case .string: wrong = (.int(2), "a string, got a number")
                default: continue
                }
                var sent = fields.feature
                sent[key] = wrong.0
                try await expectRefusal(
                    kind, sent, "apply_feature: `feature.\(key)` must be \(wrong.1).")
                checked += 1
            }
        }
        #expect(checked == 12)
    }

    @Test(
        "apply_feature: what was sent is named, and so is a wrong `id`",
        arguments: [
            ("radius", "true", "radius` must be a number, got a boolean"),
            ("radius", "[2]", "radius` must be a number, got an array"),
            ("radius", "{}", "radius` must be a number, got an object"),
            ("id", "5", "id` must be a string, got a number"),
        ])
    func wrongTypeNamed(key: String, json: String, message: String) async throws {
        let value = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        var fields: [String: Value] = ["radius": .double(2)]
        fields[key] = value
        try await expectRefusal("fillet", fields, "apply_feature: `feature.\(message).")
    }

    @Test("apply_feature: with several fields missing, the first one read is named")
    func firstMissingField() async throws {
        try await expectRefusal(
            "hole", [:], "apply_feature: `feature.axis_point` is required for kind \"hole\".")
    }

    @Test("apply_feature: a full feature applies, with and without its optional fields")
    func optionalFields() async throws {
        for (kind, fields) in try Self.fieldsByKind() {
            var bare = fields.feature
            for key in fields.optional {
                bare[key] = nil
            }
            var nulled = bare
            for key in fields.optional {
                nulled[key] = .null
            }
            for sent in [fields.feature, bare, nulled] {
                let store = try freshScene()
                defer { cleanup(store) }
                var feature = sent
                feature["kind"] = .string(kind)
                let result = await FeatureTools.applyFeature(
                    bodyId: "a", feature: .object(feature), store: store, history: SceneHistory())
                #expect(!result.isError, "\(kind) \(sent): \(result.text)")
            }
        }
    }

    @Test(
        "apply_feature: an unknown kind or op is still reported as unknown, whatever is missing",
        arguments: [
            (#"{"kind": "drill"}"#, "Unknown feature kind \"drill\"."),
            (#"{"kind": "boolean", "op": "xor"}"#, "unknown JSON kind: boolean(op:xor)"),
        ])
    func unknownWithoutFields(json: String, message: String) async throws {
        let store = try freshScene()
        defer { cleanup(store) }
        let before = try sceneFiles(store)
        let feature = try JSONDecoder().decode(Value.self, from: Data(json.utf8))
        let result = await FeatureTools.applyFeature(
            bodyId: "a", feature: feature, store: store, history: SceneHistory())
        #expect(result.isError)
        #expect(result.text.contains(message), "\(result.text)")
        #expect(try sceneFiles(store) == before)
    }
}
