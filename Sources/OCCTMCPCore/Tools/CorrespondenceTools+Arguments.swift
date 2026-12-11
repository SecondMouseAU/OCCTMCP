// CorrespondenceTools+Arguments: the types of the members of `find_correspondences`'s `transform`
// (SecondMouseAU/OCCTMCP#346). Decoding a `TransformHint` skips the members its `kind` does not
// use and reports a wrong type without naming it, so each is checked first.

import MCP

extension CorrespondenceTools {

    /// Refuse a member of `transform` of the wrong type, whichever `kind` it is given with.
    static func checkTransform(_ transform: ToolArguments) throws {
        _ = try transform.string("kind")
        for key in ["offset", "planeOrigin", "planeNormal", "axisOrigin", "axisDirection"] {
            _ = try transform.vector3(key)
        }
        _ = try transform.number("angleDeg")
        _ = try transform.items("steps", expected: "an array of transform objects") {
            step, position in
            guard let members = try DrawingReadTools.optionalObject(step, name: position) else {
                throw DrawingReadTools.mismatch(position, "an object", got: "null")
            }
            try checkTransform(ToolArguments(members, in: position))
        }
    }
}
