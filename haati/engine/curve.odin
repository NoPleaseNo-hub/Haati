package engine

// Curve and Gradient — reusable authored-value types (Unity's AnimationCurve
// and Gradient reduced to piecewise-LINEAR segments; tangents and blend modes
// can come later without changing the data shape). Runtime evaluation lives
// here so game binaries evaluate what the editor authored; the drawers live
// in editor/inspector (property_drawer_curve.odin, property_drawer_gradient.odin)
// and apply to ANY component field of these types.

import "core:math"
import "core:math/ease"
import "core:slice"

Curve_Key :: struct {
    t:     f32, // 0..1
    value: f32,
}

// Keys sorted by t. An EMPTY curve evaluates to `empty_value` — over-lifetime
// modules pass 1, so no keys = the module off.
@(typ_guid={guid="8f2c5b1a-9d47-4e63-b8a1-3c50d7e94f26"})
Curve :: struct {
    keys: [dynamic]Curve_Key,
}

curve_eval :: proc(c: ^Curve, t: f32, empty_value: f32 = 1) -> f32 {
    n := len(c.keys)
    if n == 0 do return empty_value
    if t <= c.keys[0].t do return c.keys[0].value
    if t >= c.keys[n - 1].t do return c.keys[n - 1].value
    for i in 1 ..< n {
        k := c.keys[i]
        if t <= k.t {
            a := c.keys[i - 1]
            span := k.t - a.t
            if span <= 1e-6 do return k.value
            return math.lerp(a.value, k.value, (t - a.t) / span)
        }
    }
    return c.keys[n - 1].value
}

Gradient_Key :: struct {
    t:     f32, // 0..1
    color: [4]f32,
}

// Keys sorted by t, colors blend linearly between them. An EMPTY gradient
// evaluates white — over-lifetime modules multiply by it, so no keys = the
// module off.
@(typ_guid={guid="4d81f7c9-2a35-4b06-9e58-1c6a0d43e7b2"})
Gradient :: struct {
    keys: [dynamic]Gradient_Key,
}

gradient_eval :: proc(g: ^Gradient, t: f32) -> [4]f32 {
    n := len(g.keys)
    if n == 0 do return {1, 1, 1, 1}
    if t <= g.keys[0].t do return g.keys[0].color
    if t >= g.keys[n - 1].t do return g.keys[n - 1].color
    for i in 1 ..< n {
        k := g.keys[i]
        if t <= k.t {
            a := g.keys[i - 1]
            span := k.t - a.t
            if span <= 1e-6 do return k.color
            f := (t - a.t) / span
            return math.lerp(a.color, k.color, f)
        }
    }
    return g.keys[n - 1].color
}

// Unity's MinMaxCurve: one value authored as a constant, a random range, a
// curve over a normalized time, or a random range between two curves. The
// zero value is Constant 0.
MinMax_Mode :: enum u8 {
    Constant,             // value_min
    Random_Two_Constants, // between value_min and value_max
    Curve,                // curve_min at t (empty curve falls back to value_min)
    Random_Two_Curves,    // between curve_min and curve_max at t
}

@(typ_guid={guid="6b9e4d27-8c15-4f3a-b0d2-5a7c1e86f943"})
MinMax_Curve :: struct {
    mode:      MinMax_Mode,
    value_min: f32,
    value_max: f32,
    curve_min: Curve,
    curve_max: Curve,
}

minmax_constant :: proc(v: f32) -> MinMax_Curve {
    return {mode = .Constant, value_min = v}
}

minmax_range :: proc(lo, hi: f32) -> MinMax_Curve {
    return {mode = .Random_Two_Constants, value_min = lo, value_max = hi}
}

// `t` is the normalized curve time (a particle system passes cycle time /
// duration), `r` the caller's 0..1 random sample — passed in so the caller
// controls the random stream.
minmax_eval :: proc(mm: ^MinMax_Curve, t, r: f32) -> f32 {
    switch mm.mode {
    case .Constant:
        return mm.value_min
    case .Random_Two_Constants:
        return math.lerp(mm.value_min, mm.value_max, r)
    case .Curve:
        return curve_eval(&mm.curve_min, t, mm.value_min)
    case .Random_Two_Curves:
        return math.lerp(
            curve_eval(&mm.curve_min, t, mm.value_min),
            curve_eval(&mm.curve_max, t, mm.value_max), r)
    }
    return mm.value_min
}

minmax_cleanup :: proc(mm: ^MinMax_Curve) {
    delete(mm.curve_min.keys)
    delete(mm.curve_max.keys)
}

// Field cleanups for the override-revert walk (type_cleanup_by_typeid frees
// the live field before unmarshaling the baseline back in).
@(cleanup={type=Curve, priority=0})
type_cleanup_curve_field :: proc(c: ^Curve) {
    delete(c.keys)
}

@(cleanup={type=MinMax_Curve, priority=0})
type_cleanup_minmax_curve_field :: proc(mm: ^MinMax_Curve) {
    minmax_cleanup(mm)
}

@(cleanup={type=Gradient, priority=0})
type_cleanup_gradient_field :: proc(g: ^Gradient) {
    delete(g.keys)
}

// -----------------------------------------------------------------------------
// F_Curve: Production 1D Keyframe Animation Curve (Bezier / Hermite / Easing)
// -----------------------------------------------------------------------------
// Used by motion clips (HTMOT001), Control Rig Sequences, Graph/Curve Editor,
// and Sequencer tracks. Keys stay sorted ascending by `t` (seconds).

F_Curve_Interp :: enum u8 {
    Constant = 0, // held value until next key
    Linear   = 1, // piecewise linear lerp
    Bezier   = 2, // Blender-style 2D cubic Bezier handles (in_dt/in_dv, out_dt/out_dv)
    Hermite  = 3, // glTF CUBICSPLINE cubic Hermite (in_dt = in slope dv/dt, out_dt = out slope dv/dt)
    Ease     = 4, // core:math/ease easing curve ordinal stored in `ease_type`
}

F_Curve_Handle_Mode :: enum u8 {
    Auto_Clamped = 0, // monotonic overshoot-clamped smooth tangents
    Aligned      = 1, // collinear opposite handles preserving individual lengths
    Vector       = 2, // aim 1/3 toward neighboring keys
    Free         = 3, // broken independent handles
}

F_Curve_Extrap :: enum u8 {
    Hold      = 0, // clamp outside key range
    Loop      = 1, // repeat domain periodically
    Ping_Pong = 2, // mirror back and forth across domain
    Linear    = 3, // extend along boundary tangent slope
}

// 28 bytes packed so large baked motion clips stream tightly from single slabs.
F_Curve_Key :: struct #packed {
    t:           f32,                 // time in seconds
    value:       f32,                 // scalar value
    in_dt:       f32,                 // Bezier: dt <= 0 from t; Hermite: incoming slope dv/dt
    in_dv:       f32,                 // Bezier: dv offset from value; Hermite: unused (0)
    out_dt:      f32,                 // Bezier: dt >= 0 from t; Hermite: outgoing slope dv/dt
    out_dv:      f32,                 // Bezier: dv offset from value; Hermite: unused (0)
    interp:      F_Curve_Interp,
    handle_mode: F_Curve_Handle_Mode,
    ease_type:   u8,                  // ease.Ease ordinal when interp == .Ease
    flags:       u8,                  // bit 0 = editor selected; bits 1..7 reserved
}

#assert(size_of(F_Curve_Key) == 28)

@(typ_guid={guid="b4e38d12-71c4-49a5-8e1f-62a9d0b34c18"})
F_Curve :: struct {
    keys:        [dynamic]F_Curve_Key,
    pre_extrap:  F_Curve_Extrap,
    post_extrap: F_Curve_Extrap,
}

@(cleanup={type=F_Curve, priority=0})
type_cleanup_fcurve_field :: proc(c: ^F_Curve) {
    if c == nil do return
    delete(c.keys)
    c.keys = nil
}

@(private = "file")
_fcurve_monotone_bezier_offsets :: #force_inline proc(k0, k1: F_Curve_Key, span: f32) -> (dt0, dv0, dt1, dv1: f32) {
    dt0 = max(k0.out_dt, f32(0.0))
    dv0 = k0.out_dv
    dt1 = min(k1.in_dt, f32(0.0))
    dv1 = k1.in_dv
    hspan := dt0 - dt1
    if hspan > span && hspan > 1e-9 {
        s := span / hspan
        dt0 *= s
        dv0 *= s
        dt1 *= s
        dv1 *= s
    }
    return dt0, dv0, dt1, dv1
}

@(private = "file")
_fcurve_solve_bezier_u :: proc(dt0, dt1, span, x_rel: f32) -> f32 {
    if span <= 1e-9 do return 0
    if x_rel <= 0 do return 0
    if x_rel >= span do return 1

    p1x := dt0
    p2x := span + dt1
    cx := 3.0 * p1x
    bx := 3.0 * (p2x - p1x) - cx
    ax := span - cx - bx

    lo := f32(0.0)
    hi := f32(1.0)
    u := x_rel / span
    eps := 1e-6 * span

    for _ in 0 ..< 6 {
        val := ((ax * u + bx) * u + cx) * u - x_rel
        if abs(val) <= eps do return clamp(u, f32(0.0), f32(1.0))
        if val < 0 {
            lo = max(lo, u)
        } else {
            hi = min(hi, u)
        }
        deriv := (3.0 * ax * u + 2.0 * bx) * u + cx
        if deriv > eps {
            cand := u - val / deriv
            if cand > lo && cand < hi {
                u = cand
                continue
            }
        }
        u = 0.5 * (lo + hi)
    }

    for _ in 0 ..< 10 {
        val := ((ax * u + bx) * u + cx) * u - x_rel
        if abs(val) <= eps do break
        if val < 0 {
            lo = u
        } else {
            hi = u
        }
        u = 0.5 * (lo + hi)
    }
    return clamp(u, f32(0.0), f32(1.0))
}

@(private = "file")
_fcurve_eval_bezier_seg :: proc(k0, k1: F_Curve_Key, t: f32) -> f32 {
    span := k1.t - k0.t
    if span <= 1e-6 do return k1.value
    dt0, dv0, dt1, dv1 := _fcurve_monotone_bezier_offsets(k0, k1, span)
    u := _fcurve_solve_bezier_u(dt0, dt1, span, t - k0.t)
    p1y := dv0
    p3y := k1.value - k0.value
    p2y := p3y + dv1
    cy := 3.0 * p1y
    by := 3.0 * (p2y - p1y) - cy
    ay := p3y - cy - by
    return k0.value + ((ay * u + by) * u + cy) * u
}

@(private = "file")
_fcurve_fold_time :: proc(t, t0, t1: f32, ping_pong: bool) -> f32 {
    dur := t1 - t0
    if dur <= 1e-6 do return t0
    rel := t - t0
    if !ping_pong {
        m := math.mod(rel, dur)
        if m < 0 do m += dur
        return clamp(t0 + m, t0, t1)
    }
    period := 2.0 * dur
    m := math.mod(rel, period)
    if m < 0 do m += period
    if m <= dur {
        return clamp(t0 + m, t0, t1)
    }
    return clamp(t1 - (m - dur), t0, t1)
}

@(private = "file")
_fcurve_boundary_slopes :: proc(k0, k1: F_Curve_Key) -> (slope_left, slope_right: f32) {
    span := max(k1.t - k0.t, f32(1e-6))
    #partial switch k0.interp {
    case .Linear:
        s := (k1.value - k0.value) / span
        return s, s
    case .Hermite:
        return k0.out_dt, k1.in_dt
    case .Bezier:
        dt0, dv0, dt1, dv1 := _fcurve_monotone_bezier_offsets(k0, k1, span)
        s0 := (dv0 / dt0) if dt0 > 1e-5 else ((k1.value - k0.value) / span)
        s1 := (dv1 / dt1) if dt1 < -1e-5 else ((k1.value - k0.value) / span)
        return s0, s1
    case .Constant, .Ease:
        return 0, 0
    }
    return 0, 0
}

@(private = "file")
_fcurve_find_segment :: proc(keys: []F_Curve_Key, t: f32, hint: ^u32) -> int {
    n := len(keys)
    max_seg := n - 2
    if hint != nil {
        h := int(hint^)
        if h >= 0 && h <= max_seg {
            if t >= keys[h].t && t <= keys[h + 1].t do return h
            if h + 1 <= max_seg && t >= keys[h + 1].t && t <= keys[h + 2].t {
                hint^ = u32(h + 1)
                return h + 1
            }
            if h - 1 >= 0 && t >= keys[h - 1].t && t <= keys[h].t {
                hint^ = u32(h - 1)
                return h - 1
            }
        }
    }
    lo := 0
    hi := max_seg
    for lo < hi {
        mid := lo + (hi - lo + 1) / 2
        if keys[mid].t <= t {
            lo = mid
        } else {
            hi = mid - 1
        }
    }
    if hint != nil do hint^ = u32(lo)
    return lo
}

// Evaluates a sorted F_Curve_Key slice at time `t` (thread-safe, zero allocations).
fcurve_eval_slice :: proc(
    keys:        []F_Curve_Key,
    t:           f32,
    pre:         F_Curve_Extrap = .Hold,
    post:        F_Curve_Extrap = .Hold,
    hint:        ^u32 = nil,
    empty_value: f32 = 0,
) -> f32 {
    n := len(keys)
    if n == 0 do return empty_value
    if n == 1 do return keys[0].value

    t0 := keys[0].t
    t1 := keys[n - 1].t
    eval_t := t

    if t <= t0 {
        if t == t0 || pre == .Hold do return keys[0].value
        switch pre {
        case .Hold:
            return keys[0].value
        case .Loop:
            eval_t = _fcurve_fold_time(t, t0, t1, false)
        case .Ping_Pong:
            eval_t = _fcurve_fold_time(t, t0, t1, true)
        case .Linear:
            s0, _ := _fcurve_boundary_slopes(keys[0], keys[1])
            return keys[0].value + s0 * (t - t0)
        }
    } else if t >= t1 {
        if t == t1 || post == .Hold do return keys[n - 1].value
        switch post {
        case .Hold:
            return keys[n - 1].value
        case .Loop:
            eval_t = _fcurve_fold_time(t, t0, t1, false)
        case .Ping_Pong:
            eval_t = _fcurve_fold_time(t, t0, t1, true)
        case .Linear:
            _, s1 := _fcurve_boundary_slopes(keys[n - 2], keys[n - 1])
            return keys[n - 1].value + s1 * (t - t1)
        }
    }

    seg := _fcurve_find_segment(keys, eval_t, hint)
    k0 := keys[seg]
    k1 := keys[seg + 1]
    span := k1.t - k0.t
    if span <= 1e-6 do return k1.value

    u := clamp((eval_t - k0.t) / span, f32(0.0), f32(1.0))
    switch k0.interp {
    case .Constant:
        return k0.value
    case .Linear:
        return math.lerp(k0.value, k1.value, u)
    case .Ease:
        ord := min(int(k0.ease_type), int(max(ease.Ease)))
        return math.lerp(k0.value, k1.value, ease.ease(ease.Ease(ord), u))
    case .Hermite:
        u2 := u * u
        u3 := u2 * u
        h00 := 2.0 * u3 - 3.0 * u2 + 1.0
        h10 := u3 - 2.0 * u2 + u
        h01 := -2.0 * u3 + 3.0 * u2
        h11 := u3 - u2
        return h00 * k0.value + h10 * (span * k0.out_dt) + h01 * k1.value + h11 * (span * k1.in_dt)
    case .Bezier:
        return _fcurve_eval_bezier_seg(k0, k1, eval_t)
    }
    return k0.value
}

fcurve_eval :: #force_inline proc(c: ^F_Curve, t: f32, hint: ^u32 = nil, empty_value: f32 = 0) -> f32 {
    if c == nil do return empty_value
    return fcurve_eval_slice(c.keys[:], t, c.pre_extrap, c.post_extrap, hint, empty_value)
}

// Evaluates first time derivative dv/dt of a sorted F_Curve_Key slice (thread-safe, zero alloc).
fcurve_eval_derivative_slice :: proc(
    keys: []F_Curve_Key,
    t:    f32,
    pre:  F_Curve_Extrap = .Hold,
    post: F_Curve_Extrap = .Hold,
    hint: ^u32 = nil,
) -> f32 {
    n := len(keys)
    if n < 2 do return 0

    t0 := keys[0].t
    t1 := keys[n - 1].t
    eval_t := t
    flip: f32 = 1.0

    if t < t0 {
        switch pre {
        case .Hold:
            return 0
        case .Linear:
            s0, _ := _fcurve_boundary_slopes(keys[0], keys[1])
            return s0
        case .Loop:
            eval_t = _fcurve_fold_time(t, t0, t1, false)
        case .Ping_Pong:
            dur := t1 - t0
            if dur <= 1e-6 do return 0
            period := 2.0 * dur
            m := math.mod(t - t0, period)
            if m < 0 do m += period
            if m > dur {
                flip = -1.0
                eval_t = clamp(t1 - (m - dur), t0, t1)
            } else {
                eval_t = clamp(t0 + m, t0, t1)
            }
        }
    } else if t > t1 {
        switch post {
        case .Hold:
            return 0
        case .Linear:
            _, s1 := _fcurve_boundary_slopes(keys[n - 2], keys[n - 1])
            return s1
        case .Loop:
            eval_t = _fcurve_fold_time(t, t0, t1, false)
        case .Ping_Pong:
            dur := t1 - t0
            if dur <= 1e-6 do return 0
            period := 2.0 * dur
            m := math.mod(t - t0, period)
            if m < 0 do m += period
            if m > dur {
                flip = -1.0
                eval_t = clamp(t1 - (m - dur), t0, t1)
            } else {
                eval_t = clamp(t0 + m, t0, t1)
            }
        }
    }

    seg := _fcurve_find_segment(keys, eval_t, hint)
    k0 := keys[seg]
    k1 := keys[seg + 1]
    span := k1.t - k0.t
    if span <= 1e-6 do return 0

    switch k0.interp {
    case .Constant:
        return 0
    case .Linear:
        return flip * ((k1.value - k0.value) / span)
    case .Hermite:
        u := clamp((eval_t - k0.t) / span, f32(0.0), f32(1.0))
        u2 := u * u
        dh00 := 6.0 * u2 - 6.0 * u
        dh10 := 3.0 * u2 - 4.0 * u + 1.0
        dh01 := -6.0 * u2 + 6.0 * u
        dh11 := 3.0 * u2 - 2.0 * u
        return flip * ((dh00 * k0.value + dh10 * (span * k0.out_dt) + dh01 * k1.value + dh11 * (span * k1.in_dt)) / span)
    case .Bezier:
        dt0, dv0, dt1, dv1 := _fcurve_monotone_bezier_offsets(k0, k1, span)
        u := _fcurve_solve_bezier_u(dt0, dt1, span, eval_t - k0.t)
        p1x := dt0
        p2x := span + dt1
        cx := 3.0 * p1x
        bx := 3.0 * (p2x - p1x) - cx
        ax := span - cx - bx
        dx := (3.0 * ax * u + 2.0 * bx) * u + cx

        p1y := dv0
        p3y := k1.value - k0.value
        p2y := p3y + dv1
        cy := 3.0 * p1y
        by := 3.0 * (p2y - p1y) - cy
        ay := p3y - cy - by
        dy := (3.0 * ay * u + 2.0 * by) * u + cy
        if dx > 1e-6 * span {
            return flip * (dy / dx)
        }
        return flip * ((k1.value - k0.value) / span)
    case .Ease:
        eps := max(1e-4 * span, f32(1e-6))
        ord := min(int(k0.ease_type), int(max(ease.Ease)))
        u_a := clamp((eval_t - eps - k0.t) / span, f32(0.0), f32(1.0))
        u_b := clamp((eval_t + eps - k0.t) / span, f32(0.0), f32(1.0))
        actual_dt := (u_b - u_a) * span
        if actual_dt <= 1e-7 do return 0
        va := math.lerp(k0.value, k1.value, ease.ease(ease.Ease(ord), u_a))
        vb := math.lerp(k0.value, k1.value, ease.ease(ease.Ease(ord), u_b))
        return flip * ((vb - va) / actual_dt)
    }
    return 0
}

// Recomputes Bezier handles according to each key's handle_mode without altering Hermite slopes.
fcurve_recompute_handles :: proc(keys: []F_Curve_Key) {
    n := len(keys)
    if n == 0 do return
    for i in 0 ..< n {
        k := &keys[i]
        if k.interp != .Bezier do continue
        dt_prev := max(k.t - keys[i - 1].t, f32(1e-4)) if i > 0 else f32(0.3)
        dt_next := max(keys[i + 1].t - k.t, f32(1e-4)) if i + 1 < n else f32(0.3)

        switch k.handle_mode {
        case .Auto_Clamped:
            slope := f32(0.0)
            if i > 0 && i + 1 < n {
                s0 := (k.value - keys[i - 1].value) / dt_prev
                s1 := (keys[i + 1].value - k.value) / dt_next
                if s0 * s1 > 0.0 {
                    // Harmonic mean clamps slope inside [0, 2*min(|s0|, |s1|)] -> strictly monotonic, zero overshoot.
                    slope = (2.0 * s0 * s1) / (s0 + s1)
                }
            }
            k.in_dt = -dt_prev / 3.0
            k.in_dv = slope * k.in_dt
            k.out_dt = dt_next / 3.0
            k.out_dv = slope * k.out_dt
        case .Vector:
            if i > 0 {
                k.in_dt = -dt_prev / 3.0
                k.in_dv = (keys[i - 1].value - k.value) / 3.0
            } else {
                k.in_dt = -0.1
                k.in_dv = 0
            }
            if i + 1 < n {
                k.out_dt = dt_next / 3.0
                k.out_dv = (keys[i + 1].value - k.value) / 3.0
            } else {
                k.out_dt = 0.1
                k.out_dv = 0
            }
        case .Aligned:
            k.in_dt = min(k.in_dt, f32(0.0))
            k.out_dt = max(k.out_dt, f32(0.0))
            l_in := math.sqrt(k.in_dt * k.in_dt + k.in_dv * k.in_dv)
            l_out := math.sqrt(k.out_dt * k.out_dt + k.out_dv * k.out_dv)
            if l_in <= 1e-6 do l_in = dt_prev / 3.0
            if l_out <= 1e-6 do l_out = dt_next / 3.0
            dx := k.out_dt - k.in_dt
            dy := k.out_dv - k.in_dv
            dlen := math.sqrt(dx * dx + dy * dy)
            ux, uy := f32(1.0), f32(0.0)
            if dlen > 1e-6 {
                ux = dx / dlen
                uy = dy / dlen
            }
            if ux < 0 {
                ux = -ux
                uy = -uy
            }
            k.in_dt = -ux * l_in
            k.in_dv = -uy * l_in
            k.out_dt = ux * l_out
            k.out_dv = uy * l_out
        case .Free:
            k.in_dt = min(k.in_dt, f32(0.0))
            k.out_dt = max(k.out_dt, f32(0.0))
        }
    }
}

fcurve_sort_keys :: proc(keys: []F_Curve_Key) {
    if len(keys) <= 1 do return
    slice.sort_by(keys, proc(a, b: F_Curve_Key) -> bool {
        return a.t < b.t
    })
}

fcurve_insert_key :: proc(c: ^F_Curve, key: F_Curve_Key, merge_eps: f32 = 1e-4) -> int {
    if c == nil do return -1
    for i in 0 ..< len(c.keys) {
        if abs(c.keys[i].t - key.t) <= merge_eps {
            c.keys[i] = key
            fcurve_recompute_handles(c.keys[:])
            return i
        }
        if c.keys[i].t > key.t {
            inject_at(&c.keys, i, key)
            fcurve_recompute_handles(c.keys[:])
            return i
        }
    }
    append(&c.keys, key)
    idx := len(c.keys) - 1
    fcurve_recompute_handles(c.keys[:])
    return idx
}

fcurve_remove_key :: proc(c: ^F_Curve, idx: int) {
    if c == nil || idx < 0 || idx >= len(c.keys) do return
    ordered_remove(&c.keys, idx)
    fcurve_recompute_handles(c.keys[:])
}

// O(N log N) stack-based RDP decimation with Auto_Clamped Bezier handle fitting and a bounded local Bezier refinement pass.
// Scratch workspace uses context.temp_allocator; output keys allocate strictly on `allocator`.
fcurve_simplify_rdp :: proc(samples_t, samples_v: []f32, tolerance: f32, allocator := context.allocator) -> []F_Curve_Key {
    n := min(len(samples_t), len(samples_v))
    if n <= 0 do return nil
    if n == 1 {
        out := make([]F_Curve_Key, 1, allocator)
        out[0] = F_Curve_Key{t = samples_t[0], value = samples_v[0], interp = .Bezier, handle_mode = .Auto_Clamped}
        return out
    }
    if n == 2 {
        out := make([]F_Curve_Key, 2, allocator)
        out[0] = F_Curve_Key{t = samples_t[0], value = samples_v[0], interp = .Bezier, handle_mode = .Vector}
        out[1] = F_Curve_Key{t = samples_t[1], value = samples_v[1], interp = .Bezier, handle_mode = .Vector}
        fcurve_recompute_handles(out)
        return out
    }

    eff_tol := max(tolerance, f32(1e-5))
    keep := make([]bool, n, context.temp_allocator)
    keep[0] = true
    keep[n - 1] = true

    // Phase 1: O(N log N) iterative divide-and-conquer linear chord RDP.
    Span :: struct { lo, hi: int }
    stack := make([dynamic]Span, 0, 64, context.temp_allocator)
    append(&stack, Span{0, n - 1})
    for len(stack) > 0 {
        sp := pop(&stack)
        if sp.hi <= sp.lo + 1 do continue
        t0, t1 := samples_t[sp.lo], samples_t[sp.hi]
        v0, v1 := samples_v[sp.lo], samples_v[sp.hi]
        dt := t1 - t0
        inv_dt := dt > 1e-7 ? 1.0 / dt : f32(0.0)
        worst_i := -1
        worst_err: f32 = 0
        for i in sp.lo + 1 ..< sp.hi {
            u := (samples_t[i] - t0) * inv_dt
            est := v0 + (v1 - v0) * u
            err := abs(est - samples_v[i])
            if err > worst_err {
                worst_err = err
                worst_i = i
            }
        }
        if worst_i > sp.lo && worst_err > eff_tol {
            keep[worst_i] = true
            append(&stack, Span{sp.lo, worst_i})
            append(&stack, Span{worst_i, sp.hi})
        }
    }

    // Phase 2: Bounded local Bezier overshoot refinement (at most 4 passes, O(N) per pass).
    kept_idx := make([dynamic]int, 0, min(n, 64), context.temp_allocator)
    cand := make([dynamic]F_Curve_Key, 0, min(n, 64), context.temp_allocator)
    for _ in 0 ..< 4 {
        clear(&kept_idx)
        clear(&cand)
        for i in 0 ..< n {
            if !keep[i] do continue
            append(&kept_idx, i)
            hm := F_Curve_Handle_Mode.Vector if (i == 0 || i == n - 1) else .Auto_Clamped
            append(&cand, F_Curve_Key{
                t           = samples_t[i],
                value       = samples_v[i],
                interp      = .Bezier,
                handle_mode = hm,
            })
        }
        fcurve_recompute_handles(cand[:])
        added := false
        for s in 0 ..< len(kept_idx) - 1 {
            lo := kept_idx[s]
            hi := kept_idx[s + 1]
            if hi <= lo + 1 do continue
            seg := cand[s:s + 2]
            worst_i := -1
            worst_err: f32 = 0
            for i in lo + 1 ..< hi {
                ev := fcurve_eval_slice(seg, samples_t[i], .Hold, .Hold)
                err := abs(ev - samples_v[i])
                if err > worst_err {
                    worst_err = err
                    worst_i = i
                }
            }
            if worst_i > lo && worst_err > eff_tol {
                keep[worst_i] = true
                added = true
            }
        }
        if !added do break
    }

    kept_count := 0
    for k in keep do if k do kept_count += 1
    out := make([]F_Curve_Key, kept_count, allocator)
    idx := 0
    for i in 0 ..< n {
        if keep[i] {
            hm := F_Curve_Handle_Mode.Vector if (i == 0 || i == n - 1) else .Auto_Clamped
            out[idx] = F_Curve_Key{
                t           = samples_t[i],
                value       = samples_v[i],
                interp      = .Bezier,
                handle_mode = hm,
            }
            idx += 1
        }
    }
    fcurve_recompute_handles(out)
    return out
}
