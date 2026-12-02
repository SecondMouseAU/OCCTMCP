// ToolFamilies: which family each built-in tool belongs to, for get_api_reference's `family`
// argument (SecondMouseAU/OCCTMCP#317). A family is a page of docs/reference/ and holds the tools
// that page documents, so a caller who knows the docs knows the names. A test holds this table to
// the pages and to the catalog in both directions, so a tool added to either without the other
// fails it.

enum ToolFamilies {

    /// Each family's tools, keyed by the file name of its page in docs/reference/.
    static let tools: [String: [String]] = [
        "annotations": [
            "add_dimension", "add_scene_primitive", "auto_dimension", "show_bounding_box",
            "diff_overlay", "remove_scene_annotation", "list_annotations",
        ],
        "construction": ["apply_feature", "transform_body", "boolean_op", "mirror_or_pattern"],
        "core": [
            "execute_script", "get_script", "get_scene", "export_model", "get_api_reference",
            "ping",
        ],
        "drawing-read": [
            "read_drawing", "list_drawing_entities", "list_drawing_dimensions", "measure_drawing",
        ],
        "engineering": ["check_thickness", "analyze_clearance", "heal_shape"],
        "introspection": [
            "validate_geometry", "compute_metrics", "query_topology", "measure_distance",
            "measure_deviation", "measure_vertex_fit", "deviation_histogram",
            "cross_section_compare", "symmetric_difference_volume", "recognize_features",
            "inspect_assembly",
        ],
        "io": ["read_brep", "import_file", "export_scene", "set_assembly_metadata"],
        "mesh-analysis": [
            "segment_mesh_zones", "zone_continuity_sweep", "list_zones", "clear_zones",
            "mesh_diagnose", "mesh_thickness", "detect_symmetry", "align_bodies",
            "mesh_curvature", "detect_mesh_features", "fit_edge_chain", "fit_primitives",
        ],
        "mesh-visualization": [
            "generate_mesh", "simplify_mesh", "render_preview", "signed_deviation_heatmap",
            "overlay_render", "pick_surface_point", "generate_drawing",
        ],
        "reconstruction": [
            "reconstruct_get_graph", "reconstruct_set_decision", "reconstruct_force_fit",
            "reconstruct_confirm_instances", "reconstruct_export_session",
            "reconstruct_import_session",
        ],
        "scene-mutation": [
            "remove_body", "clear_scene", "rename_body", "set_appearance", "compare_versions",
        ],
        "selection": [
            "select_topology", "remap_selection", "find_correspondences", "select_by_feature",
            "list_selections", "clear_selections", "get_selection", "highlight_selection",
        ],
        "topology-graph": [
            "graph_validate", "graph_compact", "graph_dedup", "graph_ml", "graph_select",
            "feature_recognize",
        ],
    ]

    /// The family names, in alphabetical order.
    static var names: [String] { tools.keys.sorted() }
}
