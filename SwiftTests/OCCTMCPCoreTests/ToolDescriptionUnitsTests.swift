// The measuring tools say what unit their numbers are in (SecondMouseAU/OCCTMCP#299).
// measure_distance and get_scene stated none, so an agent took the unit from the producer's own
// tool. The sentence is one constant (ModelUnits) shared by the descriptions, and it says only
// what the code supports: a STEP read is scaled into millimetres, and nothing else here converts
// or labels a unit.

import Foundation
import OCCTSwift
import Testing

@testable import OCCTMCPCore

@Suite("tool descriptions state the unit (SecondMouseAU/OCCTMCP#299)", .serialized)
struct ToolDescriptionUnitsTests {

    /// Tools that report a length, an area and a volume: the full sentence.
    static let lengthsAreasVolumes = [
        "get_scene", "compute_metrics", "symmetric_difference_volume",
    ]

    /// Tools that report a length only: the length sentence.
    static let lengthsOnly = [
        "measure_distance", "measure_deviation", "deviation_histogram",
        "signed_deviation_heatmap", "measure_vertex_fit", "show_bounding_box",
        "check_thickness", "analyze_clearance",
    ]

    func description(_ name: String) throws -> String {
        let tool = try #require(catalogTools().first { $0.name == name }, "\(name)")
        return try #require(tool.description, "\(name) has no description")
    }

    @Test("the tool lists are the ones the issue named, so the loops below cannot shrink unseen")
    func listMembership() {
        #expect(Self.lengthsAreasVolumes.count == 3)
        #expect(Self.lengthsOnly.count == 8)
        let all = Self.lengthsAreasVolumes + Self.lengthsOnly
        #expect(Set(all).count == all.count, "a tool is listed twice")
        #expect(all.contains("measure_distance"))
        #expect(all.contains("get_scene"))
    }

    @Test("every measuring tool's description carries the unit sentence")
    func measuringToolsStateTheUnit() throws {
        for name in Self.lengthsAreasVolumes {
            let text = try description(name)
            #expect(text.contains(ModelUnits.lengthsAreasVolumes), "\(name) states no unit")
        }
        for name in Self.lengthsOnly {
            let text = try description(name)
            #expect(text.contains(ModelUnits.lengths), "\(name) states no unit")
        }
    }

    @Test("the sentence says millimetres only for STEP, and the area and volume units")
    func sentenceSaysOnlyWhatIsKnown() {
        let lengths = ModelUnits.lengths
        #expect(lengths.contains("model units"))
        #expect(lengths.contains("millimetres for a body that came from STEP"))
        #expect(lengths.contains("read at 1 mm"))
        #expect(lengths.contains("otherwise the unit the body was made or read in"))
        #expect(lengths.contains("nothing is converted or labelled after that"))
        #expect(!lengths.contains("square"), "a length sentence says nothing about areas")
        let full = ModelUnits.lengthsAreasVolumes
        #expect(full.hasPrefix(lengths), "the full sentence extends the length one")
        #expect(full.contains("square of that unit"))
        #expect(full.contains("its cube"))
    }

    @Test("import_file's description says a STEP file is read at 1 mm and nothing else is converted")
    func importFileSaysWhatASTEPReadDoes() throws {
        let text = try description("import_file")
        #expect(text.contains("A STEP file is read at a 1 mm target unit whatever unit it declares"))
        #expect(text.contains("no unit conversion to the other formats"))
    }

    @Test("a STEP file that declares metres is read into millimetres, as the sentence says")
    func aStepInMetresIsReadAsMillimetres() throws {
        // The claim "whatever unit the file declares" is measured here, not assumed: a 10 unit
        // box is written as STEP, the length unit its header declares is changed from millimetre
        // to metre, and the file is read the way import_file and a step-format body read it.
        let dir = NSTemporaryDirectory() + "occtmcp-units-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let box = try #require(Shape.box(width: 10, height: 10, depth: 10))
        let mm = "\(dir)/mm.step"
        try Exporter.writeSTEP(shape: box, to: URL(fileURLWithPath: mm))
        let original = try String(contentsOfFile: mm, encoding: .utf8)
        let milli = ".MILLI.,.METRE."
        try #require(original.contains(milli), "the written STEP declares no millimetre unit")

        func extent(_ path: String) throws -> Double {
            let shape = try IOTools.loadShape(fromPath: path, as: .step)
            let bounds = try #require(shape.bounds)
            return bounds.max.x - bounds.min.x
        }
        // Control: the millimetre file reads as 10 mm.
        let millimetreExtent = try extent(mm)
        #expect(abs(millimetreExtent - 10) < 1e-6, "\(millimetreExtent)")

        let metres = "\(dir)/metres.step"
        try original.replacingOccurrences(of: milli, with: "$,.METRE.")
            .write(toFile: metres, atomically: true, encoding: .utf8)
        // 10 m is 10_000 mm: the reader scales the declared unit into the 1 mm target.
        let metreExtent = try extent(metres)
        #expect(abs(metreExtent - 10_000) < 1e-3, "\(metreExtent)")
    }
}
