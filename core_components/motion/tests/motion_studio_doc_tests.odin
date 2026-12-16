package motion_tests

import "core:math"
import "core:mem"
import "core:os"
import "core:testing"

import "haati:engine"
import motion "haati:packages/motion"
import motion_editor "haati:packages/motion/editor"
import common "haati:tests/common"

@(test)
test_phase4_motion_doc_edit_undo_redo_and_htmot001_roundtrip :: proc(t: ^testing.T) {
	fix_dir :: "haati/tests/fixtures/_phase4_motion_doc"
	_ = os.make_directory(fix_dir)
	defer common.remove_tree(fix_dir)
	out_path :: fix_dir + "/edited_rig.motion"

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	prev_alloc := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	defer {
		context.allocator = prev_alloc
		testing.expectf(t, len(track.allocation_map) == 0, "motion_doc leaked %d allocations", len(track.allocation_map))
		testing.expectf(t, len(track.bad_free_array) == 0, "motion_doc had %d bad frees", len(track.bad_free_array))
		mem.tracking_allocator_destroy(&track)
	}

	doc: motion_editor.Motion_Edit_Doc
	motion_editor.motion_doc_init(&doc, context.allocator)
	defer motion_editor.motion_doc_destroy(&doc)

	motion_editor.motion_doc_new_control_rig_sequence(&doc, "Phase4_Test", duration = 1.5, sample_rate = 30.0)
	testing.expect(t, doc.loaded && doc.kind == .Control_Rig_Sequence && len(doc.tracks) > 0)

	// Customize UI flags on track 0 and verify undo/redo preserves them
	doc.tracks[0].visible = false
	doc.tracks[0].muted = true
	doc.tracks[0].locked = true

	// Record Left_Hand_Rot + Left_Hand_Pos at t=0.0 (+q) and t=0.5 (-q) -> must flip -q into positive hemisphere!
	ids := [7]u16{
		u16(motion.Control_Channel_ID.Left_Hand_Pos_X),
		u16(motion.Control_Channel_ID.Left_Hand_Pos_Y),
		u16(motion.Control_Channel_ID.Left_Hand_Pos_Z),
		u16(motion.Control_Channel_ID.Left_Hand_Rot_X),
		u16(motion.Control_Channel_ID.Left_Hand_Rot_Y),
		u16(motion.Control_Channel_ID.Left_Hand_Rot_Z),
		u16(motion.Control_Channel_ID.Left_Hand_Rot_W),
	}
	v0 := [7]f32{0.35, 1.15, 0.25, 0.0, 0.0, 0.0, 1.0}
	v1_neg_q := [7]f32{0.45, 1.35, 0.40, 0.0, -0.3826834, 0.0, -0.9238795} // -q in opposite hemisphere!

	rec0 := motion_editor.motion_doc_record_control_channels(&doc, 0.0, ids[:], v0[:], push_undo = true)
	rec1 := motion_editor.motion_doc_record_control_channels(&doc, 0.5, ids[:], v1_neg_q[:], push_undo = true)
	testing.expect_value(t, rec0, 7)
	testing.expect_value(t, rec1, 7)

	// Find Left_Hand_Rot_W and confirm key at t=0.5 was flipped to +0.9238795
	found_rot_w := false
	for &tr in doc.tracks {
		if tr.channel_id == u16(motion.Control_Channel_ID.Left_Hand_Rot_W) {
			found_rot_w = true
			w_val := engine.fcurve_eval(&tr.curve, 0.5)
			testing.expectf(t, w_val > 0.9, "quaternion hemisphere continuity must keep W positive (>0.9), got %f", w_val)
		}
	}
	testing.expect(t, found_rot_w, "Left_Hand_Rot_W track must exist")

	// Event add / remove
	testing.expect(t, motion_editor.motion_doc_add_event(&doc, "SFX.Swing", 0.25, payload_f32 = 2.0, push_undo = true))
	testing.expect_value(t, len(doc.events), 1)

	// Undo removes SFX.Swing while keeping track UI flags on Pelvis_Pos_X
	testing.expect(t, motion_editor.motion_doc_undo(&doc))
	testing.expect_value(t, len(doc.events), 0)
	testing.expect(t, !doc.tracks[0].visible && doc.tracks[0].muted && doc.tracks[0].locked, "undo must preserve track UI flags")

	// Redo brings SFX.Swing back
	testing.expect(t, motion_editor.motion_doc_redo(&doc))
	testing.expect_value(t, len(doc.events), 1)

	// Save atomic HTMOT001 .motion file and reload cleanly
	testing.expect(t, motion_editor.motion_doc_save_to_file(&doc, out_path))
	testing.expect(t, !doc.dirty)

	doc2: motion_editor.Motion_Edit_Doc
	motion_editor.motion_doc_init(&doc2, context.allocator)
	defer motion_editor.motion_doc_destroy(&doc2)
	testing.expect(t, motion_editor.motion_doc_load_from_file(&doc2, out_path))
	testing.expect_value(t, doc2.kind, motion.Motion_Clip_Kind.Control_Rig_Sequence)
	testing.expect_value(t, len(doc2.events), 1)

	mid_y: f32 = 0
	for &tr in doc2.tracks {
		if tr.channel_id == u16(motion.Control_Channel_ID.Left_Hand_Pos_Y) {
			mid_y = engine.fcurve_eval(&tr.curve, 0.25)
		}
	}
	testing.expectf(t, math.abs(mid_y - 1.25) < 0.05, "reloaded Left_Hand_Pos_Y @ 0.25s expected ~1.25, got %f", mid_y)
}
