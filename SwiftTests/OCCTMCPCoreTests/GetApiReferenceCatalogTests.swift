// get_api_reference(category: "mcp_tools") answers the tool catalog as compact JSON
// (SecondMouseAU/OCCTMCP#317). It was pretty-printed, 130,101 bytes for 83 tools, and a client with
// an output cap saved it to a file. These tests hold the encoding and the size: the answer has no
// indentation, it decodes to the same content the pretty form carried, and it stays under a
// byte limit that a later description or schema cannot cross without someone choosing to.

import Foundation
import MCP
@testable import OCCTMCPCore
import Testing

@Suite("get_api_reference mcp_tools catalog (SecondMouseAU/OCCTMCP#317)", .serialized)
struct GetApiReferenceCatalogTests {

    /// The most bytes the whole-catalog answer may take.
    ///
    /// The compact answer is 97,347 bytes for 83 tools; the pretty-printed one it replaced was
    /// 130,101, so this limit also fails a return to indentation. It leaves about 12,000 bytes
    /// for descriptions and parameters to grow, which is a few tools' worth: past it, shorten
    /// something or ask for the limit to move, knowing the answer is what a client may refuse.
    static let catalogLimitBytes = 110_000

    /// The fewest bytes the whole-catalog answer can take and still be the catalog.
    static let catalogFloorBytes = 80_000

    static func text(_ result: CallTool.Result) throws -> String {
        guard case .text(let text, _, _) = try #require(result.content.first) else {
            Issue.record("expected a text content block")
            return ""
        }
        return text
    }

    static func catalogAnswer() async throws -> String {
        let result = await dispatch(callName: "get_api_reference", arguments: [:])
        #expect(result.isError != true)
        return try text(result)
    }

    /// The catalog the way the answer encoded it before SecondMouseAU/OCCTMCP#317.
    static func prettyReference() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let tools = catalogTools()
        return try encoder.encode(ToolCatalog(tools: tools, count: tools.count))
    }

    // MARK: - encoding

    @Test("the whole-catalog answer has no indentation or line breaks")
    func answerIsCompact() async throws {
        let text = try await Self.catalogAnswer()
        // A line break inside a JSON string is the two characters \n, so a raw one is layout.
        #expect(!text.contains("\n"), "the answer is pretty-printed")

        // The control: the same catalog pretty-printed has line breaks and indentation, so the
        // check can fail.
        let pretty = try #require(String(data: try Self.prettyReference(), encoding: .utf8))
        #expect(pretty.contains("\n  \""))
        #expect(pretty.utf8.count > text.utf8.count)
    }

    @Test("the answer is no larger than the compact encoding of what it decodes to")
    func answerIsNoLargerThanCompact() async throws {
        let text = try await Self.catalogAnswer()
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let compact = try JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        #expect(
            text.utf8.count <= compact.count,
            "the answer is \(text.utf8.count) bytes, its compact form \(compact.count)")
    }

    @Test("the compact answer carries every tool, description and schema the pretty one did")
    func compactAnswerLosesNothing() async throws {
        let text = try await Self.catalogAnswer()
        let answer = try #require(
            try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary)
        let reference = try #require(
            try JSONSerialization.jsonObject(with: try Self.prettyReference()) as? NSDictionary)
        #expect(answer == reference)

        // The control for the comparison: a catalog that lost one schema is not equal to it.
        let tools = try #require(answer["tools"] as? [NSDictionary])
        #expect(tools.count == catalogTools().count)
        #expect(answer["count"] as? Int == tools.count)
        let shortened = NSMutableDictionary(dictionary: answer)
        shortened["tools"] = Array(tools.dropLast())
        #expect(shortened != reference)
        for tool in tools {
            #expect(tool["name"] is String)
            #expect(tool["description"] is String)
            #expect(tool["inputSchema"] is NSDictionary)
        }
    }

    // MARK: - size

    @Test("the whole-catalog answer stays under the size limit")
    func catalogStaysUnderTheLimit() async throws {
        let size = try await Self.catalogAnswer().utf8.count
        #expect(size >= Self.catalogFloorBytes, "an answer this short is not the catalog (\(size))")
        #expect(
            size <= Self.catalogLimitBytes,
            "the catalog answer is \(size) bytes, over \(Self.catalogLimitBytes)")
    }
}
