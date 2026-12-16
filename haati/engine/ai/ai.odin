package ai

// =============================================================================
// NAVIGATION & EQS TACTICAL QUERY API (`import "haati:engine/ai"`)
// =============================================================================
// Slim L0 gameplay facade for NavMeshAgent pathfinding, steering velocity queries,
// and async Environment Query System (EQS) tactical scoring.

import hot "haati:engine/hot_api"

EQS_Query_Desc :: hot.Hot_EQS_Query_Desc
EQS_Result     :: hot.Hot_EQS_Result
EQS_Item_Kind  :: hot.Hot_EQS_Item_Kind

find_path_move_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, goal_pos: [3]f32, speed: f32 = -1.0) -> bool {
	if api == nil || api.ai_find_path_move == nil do return false
	return api.ai_find_path_move(self, goal_pos, speed)
}
find_path_move_ctx :: #force_inline proc(self: hot.Hot_Entity, goal_pos: [3]f32, speed: f32 = -1.0) -> bool {
	return find_path_move_api(hot.current_api(), self, goal_pos, speed)
}
// Requests a NavMesh path on `self`'s `NavMeshAgent` toward `goal_pos`.
find_path_move :: proc{find_path_move_api, find_path_move_ctx}

check_arrival_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity, goal_pos: [3]f32, accept_radius: f32 = 0.6) -> bool {
	if api == nil || api.ai_check_arrival == nil do return false
	return api.ai_check_arrival(self, goal_pos, accept_radius)
}
check_arrival_ctx :: #force_inline proc(self: hot.Hot_Entity, goal_pos: [3]f32, accept_radius: f32 = 0.6) -> bool {
	return check_arrival_api(hot.current_api(), self, goal_pos, accept_radius)
}
// Returns `true` when `self` is within `accept_radius` meters of `goal_pos`.
check_arrival :: proc{check_arrival_api, check_arrival_ctx}

get_desired_velocity_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, self: hot.Hot_Entity) -> (vel: [3]f32, has_path: bool) {
	if api == nil || api.ai_get_desired_velocity == nil do return {}, false
	has_path = api.ai_get_desired_velocity(self, &vel)
	return
}
get_desired_velocity_ctx :: #force_inline proc(self: hot.Hot_Entity) -> (vel: [3]f32, has_path: bool) {
	return get_desired_velocity_api(hot.current_api(), self)
}
// Reads the current `NavMeshAgent` steering velocity vector for `self` so any custom mover can follow paths without teleports.
get_desired_velocity :: proc{get_desired_velocity_api, get_desired_velocity_ctx}

eqs_run_query_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, desc: ^hot.Hot_EQS_Query_Desc) -> u64 {
	if api == nil || api.eqs_run_query == nil || desc == nil do return 0
	return api.eqs_run_query(desc)
}
eqs_run_query_ctx :: #force_inline proc(desc: ^hot.Hot_EQS_Query_Desc) -> u64 {
	return eqs_run_query_api(hot.current_api(), desc)
}
// Dispatches an async multi-core EQS tactical query and returns its handle (`0` on failure).
eqs_run_query :: proc{eqs_run_query_api, eqs_run_query_ctx}

eqs_get_result_api :: #force_inline proc "c" (api: ^hot.Engine_Hot_API, query_id: u64, out_res: ^hot.Hot_EQS_Result) -> bool {
	if api == nil || api.eqs_get_result == nil || out_res == nil do return false
	return api.eqs_get_result(query_id, out_res)
}
eqs_get_result_ctx :: #force_inline proc(query_id: u64, out_res: ^hot.Hot_EQS_Result) -> bool {
	return eqs_get_result_api(hot.current_api(), query_id, out_res)
}
// Polls a previously dispatched EQS query handle; returns `true` when scored results are ready in `out_res`.
eqs_get_result :: proc{eqs_get_result_api, eqs_get_result_ctx}

// Returns the candidate world positions slice from a completed `.Point_Vec3` EQS result.
eqs_result_points :: #force_inline proc "contextless" (r: ^hot.Hot_EQS_Result) -> [][3]f32 {
	if r == nil || r.items_ptr == nil || r.count <= 0 || r.kind != .Point_Vec3 do return nil
	return ([^][3]f32)(r.items_ptr)[:int(r.count)]
}

// Returns the normalized candidate scores slice from a completed EQS result.
eqs_result_scores :: #force_inline proc "contextless" (r: ^hot.Hot_EQS_Result) -> []f32 {
	if r == nil || r.scores_ptr == nil || r.count <= 0 do return nil
	return ([^]f32)(r.scores_ptr)[:int(r.count)]
}

// Safely views a `.Custom_POD` EQS result buffer as `[]T` after verifying element size & type tag.
eqs_result_cast_slice :: #force_inline proc "contextless" (r: ^hot.Hot_EQS_Result, $T: typeid, type_name: string = "") -> ([]T, bool) {
	if r == nil || r.items_ptr == nil || r.count <= 0 do return nil, false
	if r.elem_size != 0 && r.elem_size != u32(size_of(T)) do return nil, false
	expected_tag := hot.type_tag_hash(type_name)
	if expected_tag != 0 && r.type_tag != 0 && r.type_tag != expected_tag do return nil, false
	return ([^]T)(r.items_ptr)[:int(r.count)], true
}
