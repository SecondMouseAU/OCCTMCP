// IDArguments: the argument that gives an id to the body a tool is to make. The Node server's
// `src/id-arguments.ts`.

import Foundation

/// The refusal for an id argument that cannot be honoured, and the sentence several tools share.
enum IDArguments {
    /// What to do instead, for the tools that replace the source body when `outputBodyId` is left
    /// out.
    static let replaceOrAdd =
        "To replace the source body, leave `outputBodyId` out. To keep it and add the result as "
        + "a new body, give it an id."

    /// The longest id, in UTF-8 bytes: a file name holds 255 and the tools add up to 24 around an id.
    static let maxIDBytes = 200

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

    /// Why `id` cannot be a body's id, or nil when it can (#382).
    ///
    /// An id names the body's file (`<id>.brep`) and is the stem of the files and ids a tool makes
    /// from it, so one that is a path, or that no file system takes the same way everywhere, is
    /// refused. The first reason in this order is the one given, and the Node server's
    /// `unusableIdReason` gives the same reasons in the same order for the same ids
    /// (`tests/fixtures/body-ids.json`).
    static func unusableReason(_ id: String) -> String? {
        // By scalar, not by `Character`: "/" followed by a combining mark is one `Character` that
        // is not "/", and the file name still holds a "/".
        let scalars = id.unicodeScalars
        if scalars.isEmpty { return "it is empty" }
        if scalars.allSatisfy({ $0.properties.isWhitespace }) { return "it is blank" }
        if scalars.first == "." { return "it starts with a dot" }
        let separators: [Unicode.Scalar] = ["/", "\\", ":"]
        if let separator = separators.first(where: { scalars.contains($0) }) {
            return "it contains \"\(separator)\""
        }
        if scalars.contains(where: { $0.properties.generalCategory == .control }) {
            return "it contains a control character"
        }
        if id.utf8.count > maxIDBytes { return "it is longer than \(maxIDBytes) bytes" }
        return nil
    }

    /// What an id has to be, said after the reason an id is refused.
    static var idRules: String {
        "An id names the body's file, so it must not be blank, start with a dot, contain \"/\", "
            + "\"\\\" or \":\", contain a control character, or be longer than \(maxIDBytes) bytes."
    }

    /// The description of an id that is not usable as the file a body is kept in, or nil when it is.
    ///
    /// For an id the tool was not sent, such as one made from a file's name.
    static func invalidMessage(_ id: String) -> String? {
        guard let reason = unusableReason(id) else { return nil }
        return "Invalid body id \"\(id)\": \(reason). \(idRules)"
    }

    /// The refusal of the id a tool made for itself because it was given none, or nil when it can be
    /// used (#392).
    ///
    /// It is the rule an id the tool is given is held to (`unusableReason`), with the same reasons
    /// in the same order. The ids it is made from are ids the scene already has, so each can be as
    /// long as the rule allows and two joined can be more than a file name holds (`boolean_op`'s
    /// `<op>-<aBodyId>-<bBodyId>`), and a tool that waited for the file system to say so failed
    /// after its work, with an error about the file. The Node server's `derivedIdRefusal`, with the
    /// same words. The id is not repeated: it can be 400 bytes, or hold a control character.
    ///
    /// `made` says what the id is made from, up to the point where the answer says it cannot be
    /// used, and `instead` says what to give, so that the caller is told which argument decides it.
    static func derivedRefusal(
        _ id: String, tool: String, made: String, instead: String
    ) -> ToolText? {
        guard let reason = unusableReason(id) else { return nil }
        return ToolText(
            "\(tool): \(made) cannot be used as an id: \(reason). \(idRules) \(instead) "
                + "Nothing was written.",
            isError: true)
    }

    /// The refusal of `id`, the argument `argument` of `tool`, or nil when it was left out or can be
    /// used: an empty string (#373), or one that cannot be a body's file (#382).
    ///
    /// Every tool that takes an id for a body it makes calls this before it reads the scene, so a
    /// refused id writes nothing, in either server. The id is not repeated in the answer, so one that
    /// holds a control character reads the same in both.
    static func refusal(
        _ id: String?, tool: String, argument: String, instead: String
    ) -> ToolText? {
        if let empty = emptyRefusal(id, tool: tool, argument: argument, instead: instead) {
            return empty
        }
        guard let id, let reason = unusableReason(id) else { return nil }
        return ToolText(
            "\(tool): `\(argument)` cannot be used as an id: \(reason). \(idRules)", isError: true)
    }

    /// The one value of an argument that has an older spelling, or the error for two that differ.
    ///
    /// Sending both is allowed when they agree, as `mirror_or_pattern`'s `outputBodyId` and
    /// `outputBodyIdPrefix`, and neither wins silently when they do not (#387).
    static func oneSpelling(
        _ value: String?, _ olderValue: String?, argument: String, olderArgument: String
    ) throws -> String? {
        if let value, let olderValue, value != olderValue {
            throw DrawingReadTools.ArgumentError(
                description:
                    "`\(argument)` and `\(olderArgument)` are two names for one argument, and the "
                    + "two differ. Send `\(argument)` only.")
        }
        return value ?? olderValue
    }
}
