// ModelUnits: the one statement of what unit the scene's numbers are in
// (SecondMouseAU/OCCTMCP#299), shared by the tool descriptions that report a length, an area or
// a volume so they cannot drift apart.
//
// The evidence behind the wording: a scene body is a BREP or a mesh, neither of which stores a
// unit, and no tool here converts or labels one. The one place a unit is set is a STEP read,
// which asks OCCT for a 1 mm target unit whatever unit the file declares (`IOTools.loadShape`,
// used by `import_file` and by a step-format body alike). A script body is whatever unit its
// script drew in; the examples in docs/ draw in millimetres. An IGES, STL or OBJ file is taken
// as its reader returns it, which these descriptions do not claim to know, so they say "the unit
// the body was made or read in".

/// The units sentences the measuring tools' descriptions carry.
enum ModelUnits {
    /// What a length is in.
    static let lengths =
        "Lengths are in model units (millimetres for a body that came from STEP, which is read "
        + "at 1 mm; otherwise the unit the body was made or read in; nothing is converted or "
        + "labelled after that)."

    /// What a length, an area and a volume are in.
    static let lengthsAreasVolumes =
        lengths + " Areas are in the square of that unit and volumes in its cube."
}
