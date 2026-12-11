// ToolCatalogSelection: the `tool` and `family` arguments of get_api_reference
// (SecondMouseAU/OCCTMCP#317). Which tools of the catalog an `mcp_tools` call asked for, so a
// caller who wants one schema is not handed all of them.

import MCP

enum ToolCatalogSelection {

    typealias ArgumentError = DrawingReadTools.ArgumentError

    /// True when the call gives `tool` or `family`; a JSON null counts as not given.
    static func isGiven(_ arguments: [String: Value]) -> Bool {
        DrawingReadTools.present(arguments["tool"]) != nil
            || DrawingReadTools.present(arguments["family"]) != nil
    }

    /// The tools of `catalog` the arguments ask for, in catalog order and each once.
    ///
    /// Neither argument is the whole catalog. A name the catalog lacks is an error that lists
    /// the valid ones, an empty list is an error and not the whole catalog, and `tool` with
    /// `family` is an error and not a guess at their union or their overlap.
    static func select(
        from catalog: [Tool], arguments: [String: Value]
    ) -> Result<[Tool], ArgumentError> {
        switch (
            DrawingReadTools.present(arguments["tool"]),
            DrawingReadTools.present(arguments["family"])
        ) {
        case (nil, nil):
            return .success(catalog)
        case (.some, .some):
            return .failure(ArgumentError(description: "pass `tool` or `family`, not both."))
        case (let tool?, nil):
            return named(tool, in: catalog)
        case (nil, let family?):
            return members(of: family, in: catalog)
        }
    }

    private static func named(_ value: Value, in catalog: [Tool]) -> Result<[Tool], ArgumentError> {
        let wanted: [String]
        if let one = value.stringValue {
            wanted = [one]
        } else if let items = value.arrayValue, items.allSatisfy({ $0.stringValue != nil }) {
            wanted = items.compactMap(\.stringValue)
        } else {
            let other = value.arrayValue?.first { $0.stringValue == nil }
            let got =
                other.map { "an array holding \(DrawingReadTools.typeName($0))" }
                ?? DrawingReadTools.typeName(value)
            return .failure(
                DrawingReadTools.mismatch(
                    "tool", "a tool name or an array of tool names", got: got))
        }
        guard !wanted.isEmpty else {
            return .failure(
                ArgumentError(
                    description:
                        "`tool` is an empty array: name at least one tool, or leave `tool` out"
                        + " for the whole catalog."))
        }
        let known = Set(catalog.map(\.name))
        var unknown: [String] = []
        for name in wanted where !known.contains(name) && !unknown.contains(name) {
            unknown.append(name)
        }
        guard unknown.isEmpty else {
            let quoted = unknown.map { "'\($0)'" }.joined(separator: ", ")
            return .failure(
                ArgumentError(
                    description:
                        "unknown tool\(unknown.count == 1 ? "" : "s") \(quoted). Expected one of: "
                        + catalog.map(\.name).sorted().joined(separator: ", ") + "."))
        }
        let asked = Set(wanted)
        return .success(catalog.filter { asked.contains($0.name) })
    }

    private static func members(
        of value: Value, in catalog: [Tool]
    ) -> Result<[Tool], ArgumentError> {
        guard let name = value.stringValue else {
            return .failure(
                DrawingReadTools.mismatch(
                    "family", "a family name", got: DrawingReadTools.typeName(value)))
        }
        guard let tools = ToolFamilies.tools[name] else {
            return .failure(
                ArgumentError(
                    description:
                        "unknown family '\(name)'. Expected one of: "
                        + ToolFamilies.names.joined(separator: ", ") + "."))
        }
        let inFamily = Set(tools)
        return .success(catalog.filter { inFamily.contains($0.name) })
    }
}
