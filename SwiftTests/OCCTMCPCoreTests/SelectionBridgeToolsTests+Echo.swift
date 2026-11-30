// highlight_selection repeats the request it wrote (SecondMouseAU/OCCTMCP#299). The answer used
// to be {id, outcome, target} only, so a caller could not confirm which entity, and which label,
// the host had been asked to show. These tests play the host (hold host.lock, write
// handled/<id>.json by hand) as the rest of SelectionBridgeToolsTests does, and use its fixture
// scene and lock helpers.

import Foundation
import MCP
@testable import OCCTMCPCore
import Testing

extension SelectionBridgeToolsTests {

    /// The answer, decoded with the fields #299 added. A key the tool did not write decodes as nil.
    struct EchoMirror: Decodable {
        let id: String?
        let outcome: String
        let reason: String?
        let target: String?
        let bodyId: String?
        let kind: String?
        let index: Int?
        let scheme: String?
        let label: String?
    }

    /// The raw JSON keys of an answer, to tell an absent key from a null one.
    func answerKeys(_ result: ToolText) throws -> Set<String> {
        let raw = try #require(
            try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any])
        return Set(raw.keys)
    }

    /// Calls `highlight_selection` against a host that answers `handled`, and returns its answer.
    func callHighlightAnswered(
        bodyId: String, kind: String, index: Int, scheme: String,
        target: String = SelectionBridgeTools.defaultTarget, question: String? = nil,
        label: String? = nil, handled: SelectionBridgeTools.HandledOutcome
    ) async throws -> ToolText {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }

        async let resultTask = SelectionBridgeTools.highlightSelection(
            bodyId: bodyId, kind: kind, index: index, scheme: scheme, target: target,
            question: question, label: label, store: store,
            timeoutSeconds: 5.0, pollIntervalSeconds: 0.02)
        try await answerHandled(dir: dir, handled)
        return await resultTask
    }

    // MARK: - the echo

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): an applied answer repeats bodyId, kind, index, scheme and label, and keeps id, outcome and target"
    )
    func appliedAnswerRepeatsTheRequest() async throws {
        // Values no default could produce: a hard-coded echo cannot match all of them.
        let result = try await callHighlightAnswered(
            bodyId: "valve-body", kind: "edge", index: 7, scheme: "add", label: "seat edge",
            handled: .init(outcome: "applied", reason: nil, target: "attention"))
        #expect(!result.isError, "\(result.text)")
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(result.text.utf8))
        #expect(r.outcome == "applied")
        #expect(r.target == "attention", "the host's own target is still reported")
        #expect(r.id?.isEmpty == false, "the request id is still reported")
        #expect(r.bodyId == "valve-body")
        #expect(r.kind == "edge")
        #expect(r.index == 7)
        #expect(r.scheme == "add")
        #expect(r.label == "seat edge")
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): the echo is the request as written, so it matches the request file"
    )
    func echoMatchesTheWrittenRequest() async throws {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }

        let result = await SelectionBridgeTools.highlightSelection(
            bodyId: "does-not-exist", kind: "vertex", index: 999, scheme: "xor", label: "corner",
            store: store, timeoutSeconds: 0.1, pollIntervalSeconds: 0.02)
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(result.text.utf8))
        let id = try #require(r.id)
        let written = try JSONDecoder().decode(
            SelectionBridgeTools.HighlightRequest.self,
            from: Data(contentsOf: URL(fileURLWithPath: "\(dir)/highlight_requests/\(id).json")))
        #expect(r.bodyId == written.bodyId)
        #expect(r.kind == written.kind)
        #expect(r.index == written.index)
        #expect(r.scheme == written.scheme)
        #expect(r.label == written.label)
        #expect(r.label == "corner", "the written label was sent, so it is echoed")
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): the label echoed is the one written, so none under target selection or with a question"
    )
    func labelEchoedOnlyWhenWritten() async throws {
        let handled = SelectionBridgeTools.HandledOutcome(outcome: "applied", reason: nil)
        // Control: the same label sent under attention is echoed.
        let attention = try await callHighlightAnswered(
            bodyId: "box", kind: "face", index: 1, scheme: "replace", target: "attention",
            label: "top face", handled: handled)
        let attentionAnswer = try JSONDecoder().decode(
            EchoMirror.self, from: Data(attention.text.utf8))
        #expect(attentionAnswer.label == "top face", "the control: attention writes the label")

        let selection = try await callHighlightAnswered(
            bodyId: "box", kind: "face", index: 1, scheme: "replace", target: "selection",
            label: "top face", handled: handled)
        let selectionAnswer = try JSONDecoder().decode(
            EchoMirror.self, from: Data(selection.text.utf8))
        #expect(selectionAnswer.label == nil, "under selection the label is not written")
        #expect(try answerKeys(selection).contains("label") == false)
        #expect(selectionAnswer.kind == "face", "the rest of the request is still repeated")

        let asked = try await callHighlightAnswered(
            bodyId: "box", kind: "face", index: 1, scheme: "replace", target: "attention",
            question: "is this the right face?", label: "top face", handled: handled)
        let askedAnswer = try JSONDecoder().decode(EchoMirror.self, from: Data(asked.text.utf8))
        #expect(askedAnswer.label == nil, "a question makes the request select, with no label")
        #expect(askedAnswer.index == 1)
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): no label key when none was sent, and a timeout still repeats the request"
    )
    func timeoutRepeatsTheRequestWithoutALabel() async throws {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }

        let result = await SelectionBridgeTools.highlightSelection(
            bodyId: "plate", kind: "face", index: 3, scheme: "remove", store: store,
            timeoutSeconds: 0.1, pollIntervalSeconds: 0.02)
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(result.text.utf8))
        #expect(r.outcome == "timeout")
        #expect(r.bodyId == "plate")
        #expect(r.index == 3)
        #expect(r.scheme == "remove", "an applied remove clears the marker, so the scheme is shown")
        #expect(try answerKeys(result).contains("label") == false)
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): a rejected and an unreadable host answer repeat the request too"
    )
    func everyHostAnswerRepeatsTheRequest() async throws {
        let rejected = try await callHighlightAnswered(
            bodyId: "gone", kind: "face", index: 40, scheme: "replace",
            handled: .init(outcome: "rejected", reason: "bodyId not found in the live scene"))
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(rejected.text.utf8))
        #expect(r.outcome == "rejected")
        #expect(r.reason == "bodyId not found in the live scene")
        #expect(r.bodyId == "gone")
        #expect(r.index == 40)

        // A handled file that does not decode is the "error" outcome.
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }
        async let resultTask = SelectionBridgeTools.highlightSelection(
            bodyId: "gone", kind: "edge", index: 41, scheme: "add", store: store,
            timeoutSeconds: 5.0, pollIntervalSeconds: 0.02)
        let handledDir = "\(dir)/highlight_requests/handled"
        var requestId: String?
        for _ in 0..<200 {
            if let files = try? FileManager.default.contentsOfDirectory(
                atPath: "\(dir)/highlight_requests"),
                let match = files.first(where: { $0.hasSuffix(".json") })
            {
                requestId = String(match.dropLast(".json".count))
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let id = try #require(requestId, "highlight_selection never wrote a request file")
        try FileManager.default.createDirectory(
            atPath: handledDir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(
            to: URL(fileURLWithPath: "\(handledDir)/\(id).json"), options: .atomic)
        let broken = await resultTask
        let b = try JSONDecoder().decode(EchoMirror.self, from: Data(broken.text.utf8))
        #expect(b.outcome == "error")
        #expect(b.kind == "edge")
        #expect(b.index == 41)
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): a cancelled request repeats the request too"
    )
    func cancelledAnswerRepeatsTheRequest() async throws {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }

        let task = Task {
            await SelectionBridgeTools.highlightSelection(
                bodyId: "cancelled-body", kind: "face", index: 5, scheme: "add", label: "hole wall",
                store: store, timeoutSeconds: 30, pollIntervalSeconds: 0.02)
        }
        // Cancel once the request is on disk, so the poll is the thing that is interrupted.
        let requestsDir = "\(dir)/highlight_requests"
        var written = false
        for _ in 0..<200 {
            if let files = try? FileManager.default.contentsOfDirectory(atPath: requestsDir),
                files.contains(where: { $0.hasSuffix(".json") })
            {
                written = true
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try #require(written, "highlight_selection never wrote a request file")
        task.cancel()
        let result = await task.value
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(result.text.utf8))
        #expect(r.outcome == "cancelled")
        #expect(r.bodyId == "cancelled-body")
        #expect(r.kind == "face")
        #expect(r.index == 5)
        #expect(r.scheme == "add")
        #expect(r.label == "hole wall")
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): noHost repeats nothing, because no request was written"
    )
    func noHostRepeatsNothing() async throws {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let result = await SelectionBridgeTools.highlightSelection(
            bodyId: "box", kind: "face", index: 0, scheme: "replace", label: "top", store: store,
            timeoutSeconds: 0.1, pollIntervalSeconds: 0.02)
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(result.text.utf8))
        #expect(r.outcome == "noHost")
        let keys = try answerKeys(result)
        for key in ["bodyId", "kind", "index", "scheme", "label"] {
            #expect(!keys.contains(key), "noHost wrote no request, so it has no \(key)")
        }
        #expect(keys.contains("outcome"), "the control: the answer is not empty")
    }

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): the echo reaches the wire through the server"
    )
    func echoReachesTheWire() async throws {
        let store = try scene([])
        let dir = dirOf(store)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let lock = try #require(HeldLock(path: "\(dir)/host.lock"))
        defer { lock.release() }

        let (clientTransport, serverTransport) = await InMemoryTransport.createConnectedPair()
        let server = await makeOCCTMCPServer(outputDirectory: URL(fileURLWithPath: dir))
        try await server.start(transport: serverTransport)
        let client = Client(name: "test", version: "1")
        _ = try await client.connect(transport: clientTransport)

        let args: [String: Value] = [
            "bodyId": .string("manifold"), "kind": .string("face"), "index": .int(12),
            "scheme": .string("replace"), "label": .string("port face"),
            "timeoutSeconds": .double(0.2),
        ]
        let (content, isError) = try await client.callTool(
            name: "highlight_selection", arguments: args)
        #expect(isError != true)
        var text = ""
        if case .text(let t, _, _) = content.first { text = t }
        let r = try JSONDecoder().decode(EchoMirror.self, from: Data(text.utf8))
        #expect(r.bodyId == "manifold")
        #expect(r.index == 12)
        #expect(r.label == "port face")
    }

    // MARK: - the tool description

    @Test(
        "highlight_selection (SecondMouseAU/OCCTMCP#299): the description says the answer repeats the request and is not a read of the viewport"
    )
    func descriptionSaysWhatTheEchoIs() throws {
        let tool = try #require(catalogTools().first { $0.name == "highlight_selection" })
        let description = try #require(tool.description)
        #expect(description.contains("repeats the request as written"))
        #expect(description.contains("bodyId, kind, index, scheme, and label"))
        #expect(description.contains("not a read of the viewport"))
        #expect(description.contains("no tool reads the attention marker back"))
    }
}
