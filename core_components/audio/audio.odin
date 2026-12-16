package audio

// Audio import settings + PCM codec utilities (decode to float32, WAV
// write). The importer registration and run proc live editor-side
// (editor/audio_importer.odin); the settings type stays here so the catalog
// pipeline materializes settings in game binaries too. Scene/meta records
// key on the type guid below — never change it.

import "base:runtime"
import "core:math"
import "core:strings"
import sdl "vendor:sdl3"
import mix "vendor:sdl3/mixer"
import engine "haati:engine"

@(typ_guid={guid="ec017cc2-7267-45b4-ae80-d6861094d27a"})
AudioSettings :: struct {
	// Gain baked into the artifact's PCM at import (1 = unchanged). Mastering
	// knob — per-instance mixing volume lives on AudioSource.
	volume: f32,
	// Scale the decoded PCM so its peak hits 1 BEFORE volume applies.
	normalize: bool,
	// Stream directly from disk instead of predecoding the entire clip into RAM on the main thread.
	stream_from_disk: bool,
}

reset_AudioSettings :: proc(p: ^AudioSettings) {
	p.volume = 1.0
}

// Decode any supported source into interleaved float32 PCM at its native
// channel count and sample rate. The caller owns the returned slice.
decode_file_f32 :: proc(path: string, allocator := context.allocator) -> (pcm: []f32, spec: sdl.AudioSpec, ok: bool) {
	_mix_lib_ensure()
	cpath := strings.clone_to_cstring(path, context.temp_allocator)

	// Fast/accurate path for WAV files: SDL_LoadWAV parses RIFF/fmt/data chunks
	// directly, avoiding SDL3_mixer's MIX_DecodeAudio WAV offset bug (which reads
	// from byte 0 of the file, including the RIFF header).
	wav_spec: sdl.AudioSpec
	wav_buf: [^]u8
	wav_len: u32
	if sdl.LoadWAV(cpath, &wav_spec, &wav_buf, &wav_len) {
		defer sdl.free(wav_buf)
		if wav_spec.channels > 0 && wav_spec.freq > 0 {
			spec = sdl.AudioSpec{format = .F32, channels = wav_spec.channels, freq = wav_spec.freq}
			if wav_spec.format == .F32 {
				count := int(wav_len) / size_of(f32)
				out := make([]f32, count, allocator)
				if count > 0 {
					copy(out, (cast([^]f32)wav_buf)[:count])
				}
				return out, spec, true
			}
			dst_buf: [^]u8
			dst_len: i32
			if sdl.ConvertAudioSamples(&wav_spec, wav_buf, i32(wav_len), &spec, &dst_buf, &dst_len) {
				defer sdl.free(dst_buf)
				count := int(dst_len) / size_of(f32)
				out := make([]f32, count, allocator)
				if count > 0 {
					copy(out, (cast([^]f32)dst_buf)[:count])
				}
				return out, spec, true
			}
		}
	}

	dec := mix.CreateAudioDecoder(cpath, 0)
	if dec == nil do return
	defer mix.DestroyAudioDecoder(dec)

	native: sdl.AudioSpec
	if !mix.GetAudioDecoderFormat(dec, &native) || native.channels <= 0 || native.freq <= 0 do return
	spec = sdl.AudioSpec{format = .F32, channels = native.channels, freq = native.freq}

	buf := make([dynamic]f32, allocator)
	chunk: [16384]f32
	for {
		n := mix.DecodeAudio(dec, raw_data(chunk[:]), i32(size_of(chunk)), spec)
		if n < 0 {
			delete(buf)
			return nil, {}, false
		}
		if n == 0 do break
		append(&buf, ..chunk[:int(n) / size_of(f32)])
	}
	return buf[:], spec, true
}

Audio_File_Probe :: struct {
	duration_sec: f32,
	sample_rate:  int,
	channels:     int,
	waveform:     [32]f32,
	ok:           bool,
}

// Streams an audio file in fixed-size chunks (zero large heap allocations; thread-safe for
// background worker jobs) to measure exact duration, sample rate, channels, and a real 32-bar peak envelope.
probe_file_summary :: proc(path: string) -> Audio_File_Probe {
	out: Audio_File_Probe
	if len(path) == 0 do return out
	_mix_lib_ensure()
	cpath := strings.clone_to_cstring(path, context.temp_allocator)

	// Accurate fast-path for WAV files (avoids SDL3_mixer RIFF header offset quirk).
	wav_spec: sdl.AudioSpec
	wav_buf: [^]u8
	wav_len: u32
	if sdl.LoadWAV(cpath, &wav_spec, &wav_buf, &wav_len) {
		defer sdl.free(wav_buf)
		if wav_spec.channels > 0 && wav_spec.freq > 0 {
			f32_spec := sdl.AudioSpec{format = .F32, channels = wav_spec.channels, freq = wav_spec.freq}
			pcm: []f32
			dst_buf: [^]u8
			dst_len: i32
			converted := false
			if wav_spec.format == .F32 {
				pcm = (cast([^]f32)wav_buf)[:int(wav_len) / size_of(f32)]
			} else if sdl.ConvertAudioSamples(&wav_spec, wav_buf, i32(wav_len), &f32_spec, &dst_buf, &dst_len) {
				converted = true
				pcm = (cast([^]f32)dst_buf)[:int(dst_len) / size_of(f32)]
			}
			defer if converted && dst_buf != nil do sdl.free(dst_buf)
			ch := max(int(wav_spec.channels), 1)
			frames := len(pcm) / ch
			if frames > 0 {
				out.sample_rate  = int(wav_spec.freq)
				out.channels     = ch
				out.duration_sec = f32(f64(frames) / f64(wav_spec.freq))
				global_peak: f32 = 1e-4
				for bi in 0 ..< 32 {
					lo := bi * frames / 32
					hi := max((bi + 1) * frames / 32, lo + 1)
					pk: f32 = 0
					stride := max((hi - lo) / 256, 1)
					for f := lo; f < min(hi, frames); f += stride {
						for c in 0 ..< ch {
							a := math.abs(pcm[f * ch + c])
							if a > pk do pk = a
						}
					}
					out.waveform[bi] = pk
					if pk > global_peak do global_peak = pk
				}
				inv_pk := 1.0 / max(global_peak, 0.05)
				for bi in 0 ..< 32 {
					out.waveform[bi] = clamp(out.waveform[bi] * inv_pk, 0.06, 1.0)
				}
				out.ok = true
				return out
			}
		}
	}

	dec := mix.CreateAudioDecoder(cpath, 0)
	if dec == nil do return out
	defer mix.DestroyAudioDecoder(dec)

	native: sdl.AudioSpec
	if !mix.GetAudioDecoderFormat(dec, &native) || native.channels <= 0 || native.freq <= 0 do return out
	spec := sdl.AudioSpec{format = .F32, channels = native.channels, freq = native.freq}
	ch := max(int(spec.channels), 1)

	// Uniform-time fixed-memory streaming peak pyramid (2048 coarse buckets -> coalesced 2:1 when full,
	// doubling `stride` so every bucket always spans an identical number of decoded chunks).
	PEAK_CAP :: 2048
	peaks: [PEAK_CAP]f32
	peak_count := 0
	stride     := 1
	cur_pk: f32 = 0
	cur_cnt    := 0
	total_frames: i64 = 0
	chunk: [8192]f32

	for {
		n := mix.DecodeAudio(dec, raw_data(chunk[:]), i32(size_of(chunk)), spec)
		if n < 0 do return out
		if n == 0 do break
		sample_cnt := int(n) / size_of(f32)
		frame_cnt  := sample_cnt / ch
		total_frames += i64(frame_cnt)

		pk: f32 = 0
		for i := 0; i < sample_cnt; i += 1 {
			a := math.abs(chunk[i])
			if a > pk do pk = a
		}
		if pk > cur_pk do cur_pk = pk
		cur_cnt += 1
		if cur_cnt >= stride {
			if peak_count >= PEAK_CAP {
				half := PEAK_CAP / 2
				for i in 0 ..< half {
					peaks[i] = max(peaks[i * 2], peaks[i * 2 + 1])
				}
				peak_count = half
				stride *= 2
				continue
			}
			peaks[peak_count] = cur_pk
			peak_count += 1
			cur_pk  = 0
			cur_cnt = 0
		}
	}
	if cur_cnt > 0 {
		if peak_count >= PEAK_CAP {
			half := PEAK_CAP / 2
			for i in 0 ..< half {
				peaks[i] = max(peaks[i * 2], peaks[i * 2 + 1])
			}
			peak_count = half
		}
		peaks[peak_count] = cur_pk
		peak_count += 1
	}
	if total_frames <= 0 do return out

	out.sample_rate  = int(native.freq)
	out.channels     = ch
	out.duration_sec = f32(f64(total_frames) / f64(native.freq))
	global_peak: f32 = 1e-4
	if peak_count > 0 {
		for bi in 0 ..< 32 {
			lo := bi * peak_count / 32
			hi := max((bi + 1) * peak_count / 32, lo + 1)
			pk: f32 = 0
			for j in lo ..< min(hi, peak_count) {
				if peaks[j] > pk do pk = peaks[j]
			}
			out.waveform[bi] = pk
			if pk > global_peak do global_peak = pk
		}
		inv_pk := 1.0 / max(global_peak, 0.05)
		for bi in 0 ..< 32 {
			out.waveform[bi] = clamp(out.waveform[bi] * inv_pk, 0.06, 1.0)
		}
	}
	out.ok = true
	return out
}

// Minimal WAVE_FORMAT_IEEE_FLOAT writer (fmt + fact + data chunks).
_write_wav_f32 :: proc(path: string, pcm: []f32, spec: sdl.AudioSpec) -> bool {
	if spec.channels <= 0 || spec.channels > 64 || spec.freq <= 0 do return false
	data_bytes := u64(len(pcm)) * u64(size_of(f32))
	if data_bytes > u64(max(u32) - 64) do return false

	channels := u16(spec.channels)
	rate := u32(spec.freq)
	block_align := u32(channels) * size_of(f32)
	if block_align == 0 do return false
	data_size := u32(data_bytes)

	out := make([dynamic]u8, 0, int(data_size) + 64, runtime.default_allocator())
	defer delete(out)
	w_bytes :: proc(out: ^[dynamic]u8, s: string) { append(out, s) }
	w_u16 :: proc(out: ^[dynamic]u8, v: u16) { append(out, u8(v), u8(v >> 8)) }
	w_u32 :: proc(out: ^[dynamic]u8, v: u32) {
		append(out, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
	}

	w_bytes(&out, "RIFF")
	w_u32(&out, 4 + (8 + 18) + (8 + 4) + (8 + data_size))
	w_bytes(&out, "WAVE")

	w_bytes(&out, "fmt ")
	w_u32(&out, 18)
	w_u16(&out, 3) // WAVE_FORMAT_IEEE_FLOAT
	w_u16(&out, channels)
	w_u32(&out, rate)
	w_u32(&out, rate * block_align)
	w_u16(&out, u16(block_align))
	w_u16(&out, 32) // bits per sample
	w_u16(&out, 0)  // cbSize

	w_bytes(&out, "fact")
	w_u32(&out, 4)
	w_u32(&out, data_size / block_align) // frame count

	w_bytes(&out, "data")
	w_u32(&out, data_size)
	if len(pcm) > 0 {
		append(&out, ..(cast([^]u8)raw_data(pcm))[:data_size])
	}

	return engine.os_write_file_atomic(path, out[:])
}
