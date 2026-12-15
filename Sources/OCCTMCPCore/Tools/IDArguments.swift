// IDArguments: the argument that gives an id to the body a tool is to make. The Node server's
// `src/id-arguments.ts`.

/// The refusal for an id argument that cannot be honoured, and the sentence several tools share.
enum IDArguments {
    /// What to do instead, for the tools that replace the source body when `outputBodyId` is left
    /// out.
    static let replaceOrAdd =
        "To replace the source body, leave `outputBodyId` out. To keep it and add the result as "
        + "a new body, give it an id."

    /// The refusal of an id sent as an empty string, or nil when it was left out or holds
    /// something.
    ///
    /// An empty string is not a way to leave the argument out: the servers took it two ways, one
    /// editing the source body in place and one adding a body whose id was "" (#373).
    static func emptyRefusal(
        _ id: String?, tool: String, argument: String, instead: String
    ) -> ToolText? {
        guard id == "" else { return nil }
        return ToolText("\(tool): `\(argument)` must not be empty. \(instead)", isError: true)
    }
}
