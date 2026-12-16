package audio_tests

import "core:testing"
import audio "haati:packages/audio"

@(test)
test_r2_5_atomic_biquad_reset_does_not_mutate_audio_thread_delay_lines :: proc(t: ^testing.T) {
	bq: audio.Audio_Atomic_Biquad
	coeffs := audio.audio_biquad_lowpass_coeffs(1000.0, 44100.0)
	audio.audio_biquad_publish(&bq, true, coeffs)

	// Audio thread processes one block, seeding non-zero z1/z2 delay lines.
	pcm := [8]f32{1.0, 1.0, 0.5, 0.5, -0.5, -0.5, 0.25, 0.25}
	audio.audio_biquad_process(&bq, pcm[:], 2)
	z1_before := bq.z1
	testing.expect(t, z1_before[0] != 0.0 || bq.z2[0] != 0.0, "Active biquad should populate audio-thread delay lines")

	// Main thread calls audio_biquad_reset: must signal via reset_gen rather than directly racing on z1/z2!
	audio.audio_biquad_reset(&bq)
	testing.expect(t, bq.z1 == z1_before, "Main-thread reset must not directly write audio-thread-owned z1")
	testing.expect(t, bq.reset_gen == 1, "Main-thread reset must bump atomic reset_gen")

	// Next audio-thread callback consumes reset_gen and clears z1/z2 safely on the audio thread.
	audio.audio_biquad_process(&bq, pcm[:], 2)
	testing.expect(t, bq.z1 == {} && bq.z2 == {}, "Audio thread must clear delay lines upon observing reset_gen")
	testing.expect(t, bq.last_reset_gen == 1, "Audio thread must sync last_reset_gen")
}
