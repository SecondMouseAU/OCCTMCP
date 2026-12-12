// AnnotationsTools+Arguments: the types of the members of `add_scene_primitive`'s `params`
// (SecondMouseAU/OCCTMCP#346). The tool stores them as given and `render_preview` reads them
// later, where a member of the wrong type is read as not set, so they are checked on the way in.

import MCP

extension AnnotationsTools {

    /// Refuse a member that the renderer of a `kind` primitive would read as not set.
    ///
    /// The members and their shapes are the ones `AnnotationsRenderer` reads.
    static func checkParams(_ params: ToolArguments, kind: PrimitiveKind) throws {
        switch kind {
        case .trihedron:
            _ = try params.vector3("origin")
            _ = try params.number("axisLength")
        case .workPlane:
            _ = try params.vector3("origin")
            _ = try params.vector3("normal")
            _ = try params.number("size")
            _ = try params.vector4("color")
        case .axis:
            _ = try params.vector3("from")
            _ = try params.vector3("to")
            _ = try params.number("radius")
            _ = try params.vector3("color")
        case .pointCloud:
            _ = try params.points("points")
            _ = try params.items("colors", expected: "an array of colours") { colour, position in
                try checkColour(colour, name: position)
            }
            _ = try params.number("pointRadius")
            _ = try params.vector4("defaultColor")
        }
    }

    /// One entry of a point cloud's `colors`: at least red, green and blue, every one a number.
    ///
    /// The renderer takes a fourth as the alpha when there are exactly four.
    private static func checkColour(_ value: Value, name: String) throws {
        let expected = "an array of three or more numbers"
        let numbers = try DrawingReadTools.optionalNumbers(
            value, name: name, counts: 3...Int.max, expected: expected)
        guard numbers != nil else {
            throw DrawingReadTools.mismatch(name, expected, got: "null")
        }
    }
}
