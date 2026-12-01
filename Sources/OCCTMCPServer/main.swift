// OCCTMCPServer: executable entry point. Builds the MCP server, binds it
// to stdio, and parks until the client disconnects.

import Foundation
import MCP
import OCCTMCPCore

@main
struct OCCTMCPServerMain {
    static func main() async throws {
        // A binary copied away from its build directory loses the shader bundle, and the first
        // render would end the process (SecondMouseAU/OCCTMCP#311). Check first and answer an error.
        await RendererAccess.requireShaderBundle()
        let server = await makeOCCTMCPServer()
        let transport = StdioTransport()
        try await server.start(transport: transport)
        await server.waitUntilCompleted()
    }
}
