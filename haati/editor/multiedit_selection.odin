package editor

// Thin re-exports of the canonical scene multi-edit helpers that live in
// `haati/editor/inspector/multiedit.odin` so both `haati/editor` and child
// panel packages (like `haati/editor/inspector_panel`) share one implementation.

import "inspector"

Multi_Component          :: inspector.Multi_Component
multi_common_components  :: inspector.multi_common_components
multi_transform_peers    :: inspector.multi_transform_peers
multi_selection_editable :: inspector.multi_selection_editable
