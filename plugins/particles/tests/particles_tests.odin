package particles_tests

import "core:testing"
import "haati:engine"
import common "haati:tests/common"

// Edit-mode preview holds owner transform HANDLE, never a ^ParticleSystem:
// pool slots recycle by address, while handles carry a generation.
@(test)
test_component_pointer_aliases_after_recycle :: proc(t: ^testing.T) {
	tc := new(common.TestCtx)
	defer free(tc)
	common.setup(tc)
	context.user_ptr = &tc.uc
	defer common.teardown(tc)

	a := engine.transform_new("A")
	owned_a, raw_a := engine.transform_add_comp(a, .ParticleSystem)
	testing.expect(t, raw_a != nil, "first system created")

	engine.transform_destroy(a)
	b := engine.transform_new("B")
	owned_b, raw_b := engine.transform_add_comp(b, .ParticleSystem)
	testing.expect(t, raw_b != nil, "second system created")

	testing.expect(t, raw_a == raw_b,
		"pool slots recycle by address — a cached ^ParticleSystem would now alias a different system")
	testing.expect(t, owned_a.handle != owned_b.handle,
		"handles carry a generation, so they stay distinct across recycling")

	w := engine.ctx_world()
	testing.expect(t, !engine.world_pool_valid(w, owned_a.handle), "the recycled handle is dead")
	testing.expect(t, engine.world_pool_valid(w, owned_b.handle), "the live handle resolves")
}
