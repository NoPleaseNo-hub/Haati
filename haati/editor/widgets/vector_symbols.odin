package widgets

// =============================================================================
// CRISP PROCEDURAL VECTOR SYMBOLS (`vector_symbols.odin`)
// =============================================================================
// Zero-allocation, anti-aliased `ImDrawList` vector symbols for:
//   1. Blueprint & IDE Typed Pin Sockets (`Exec` pentagon wedge, `3x3 Array` grid,
//      `[]T` bracketed slice, `[dynamic]T` expandable grid, `^Ref` pointer diamond,
//      `Delegate` double-ring diamond, `Struct` hexagon, and `Copy` ringed circle).
//   2. CAD / CSG / Polygon Mesh Modeling Icons (`Union A+B`, `Subtract A-B`,
//      `Intersect A&B`, `Vertex` / `Edge` / `Face` / `Object` topology modes,
//      `Spline`, `Box`, `Extrude`, `Blast`, `Clip Plane`, `Soft Deform`,
//      `Pin` / `Unpin`, and `Dock Left` / `Right` / `Float`).
//
// 100% original procedural geometry — zero font baseline drift, crisp at every
// zoom & DPI scale, and zero third-party asset licensing constraints.

import "core:math"
import im "haati:external/odin-imgui"
import thm "haati:editor/theme"

// Semantic socket shape for Blueprint / Visual Script & Code Studio pin badges.
BP_Pin_Socket_Shape :: enum u8 {
	Scalar_Copy   = 0, // Ringed value circle
	Exec_Wedge    = 1, // 5-point Blueprint execution pentagon wedge
	Delegate_Hook = 2, // Double-ring rotated event diamond
	By_Ref_Ptr    = 3, // Mutable pointer (`^T`) diamond with chevron/core
	Fixed_Array   = 4, // 3x3 micro-grid of 9 squares (`[N]T` / `[<=N]T`)
	Slice_View    = 5, // Bracketed `[ || ]` view (`[]T`)
	Dynamic_Array = 6, // 3x3 micro-grid + `+` badge (`[dynamic]T`)
	Struct_Hex    = 7, // 6-sided hexagon (`Struct`)
}

// Draws a crisp, zoom-scaled Blueprint pin socket centered at `pt` on `dl`.
draw_bp_pin_socket :: proc(
	dl:        ^im.DrawList,
	pt:        im.Vec2,
	col:       im.Vec4,
	shape:     BP_Pin_Socket_Shape,
	connected: bool = false,
	hovered:   bool = false,
	zoom:      f32  = 1.0,
) {
	if dl == nil do return
	zm := clamp(zoom, 0.45, 2.5)
	r  := (hovered ? 6.6 : 5.4) * zm
	bg := im.GetColorU32ImVec4(thm.studio_tokens().pin_socket_bg)
	fg := im.GetColorU32ImVec4(col)
	hi := im.GetColorU32ImVec4({1.0, 1.0, 1.0, 0.92})

	if hovered {
		im.DrawList_AddCircleFilled(dl, pt, r + 4.0 * zm, im.GetColorU32ImVec4(thm.with_alpha(col, 0.30)))
	}

	switch shape {
	case .Exec_Wedge:
		// Classic Unreal Blueprint 5-point execution pentagon (clockwise winding):
		// flat left spine -> shoulder -> sharp right arrow tip -> lower shoulder -> bottom-left
		pts := [5]im.Vec2{
			{pt.x - r * 0.88, pt.y - r * 0.86},
			{pt.x + r * 0.14, pt.y - r * 0.86},
			{pt.x + r * 1.04, pt.y},
			{pt.x + r * 0.14, pt.y + r * 0.86},
			{pt.x - r * 0.88, pt.y + r * 0.86},
		}
		im.DrawList_AddConvexPolyFilled(dl, &pts[0], 5, connected ? fg : bg)
		im.DrawList_AddPolyline(dl, &pts[0], 5, hovered ? hi : fg, (hovered ? 1.9 : 1.6) * zm, im.DrawFlags_Closed)

	case .Delegate_Hook:
		d  := r * 1.18
		q0 := im.Vec2{pt.x, pt.y - d}
		q1 := im.Vec2{pt.x + d, pt.y}
		q2 := im.Vec2{pt.x, pt.y + d}
		q3 := im.Vec2{pt.x - d, pt.y}
		im.DrawList_AddQuadFilled(dl, q0, q1, q2, q3, bg)
		im.DrawList_AddQuad(dl, q0, q1, q2, q3, hovered ? hi : fg, 1.9 * zm)
		if connected {
			id := d * 0.50
			im.DrawList_AddQuadFilled(dl, {pt.x, pt.y - id}, {pt.x + id, pt.y}, {pt.x, pt.y + id}, {pt.x - id, pt.y}, fg)
		} else {
			im.DrawList_AddCircleFilled(dl, pt, max(1.2 * zm, 1.0), fg)
		}

	case .By_Ref_Ptr:
		d  := r * 1.12
		q0 := im.Vec2{pt.x, pt.y - d}
		q1 := im.Vec2{pt.x + d, pt.y}
		q2 := im.Vec2{pt.x, pt.y + d}
		q3 := im.Vec2{pt.x - d, pt.y}
		im.DrawList_AddQuadFilled(dl, q0, q1, q2, q3, connected ? fg : bg)
		im.DrawList_AddQuad(dl, q0, q1, q2, q3, hovered ? hi : fg, 1.8 * zm)
		if !connected {
			// Subtle `^` pointer caret inside hollow reference diamond
			c_sz := r * 0.38
			im.DrawList_AddLine(dl, {pt.x - c_sz, pt.y + c_sz * 0.45}, {pt.x, pt.y - c_sz * 0.55}, fg, max(1.2 * zm, 1.0))
			im.DrawList_AddLine(dl, {pt.x, pt.y - c_sz * 0.55}, {pt.x + c_sz, pt.y + c_sz * 0.45}, fg, max(1.2 * zm, 1.0))
		}

	case .Fixed_Array, .Dynamic_Array:
		// Unreal-style 3x3 micro-grid of 9 squares
		half := r * 0.96
		im.DrawList_AddRectFilled(dl, {pt.x - half - 1.0 * zm, pt.y - half - 1.0 * zm}, {pt.x + half + 1.0 * zm, pt.y + half + 1.0 * zm}, bg, 1.5 * zm)
		cell := (half * 2.0) / 3.0
		pad  := max(0.55 * zm, 0.45)
		for gy in 0 ..< 3 {
			for gx in 0 ..< 3 {
				is_center := (gx == 1 && gy == 1)
				x0 := pt.x - half + f32(gx) * cell + pad
				y0 := pt.y - half + f32(gy) * cell + pad
				x1 := pt.x - half + f32(gx + 1) * cell - pad
				y1 := pt.y - half + f32(gy + 1) * cell - pad
				if connected || !is_center {
					im.DrawList_AddRectFilled(dl, {x0, y0}, {x1, y1}, fg)
				} else {
					im.DrawList_AddRect(dl, {x0, y0}, {x1, y1}, fg, 0.0, max(1.0 * zm, 1.0))
				}
			}
		}
		if shape == .Dynamic_Array {
			// Accent `+` pip at top-right corner for `[dynamic]T`
			pc := im.Vec2{pt.x + half, pt.y - half}
			pr := max(2.4 * zm, 2.0)
			im.DrawList_AddCircleFilled(dl, pc, pr + 0.8 * zm, bg)
			im.DrawList_AddLine(dl, {pc.x - pr * 0.75, pc.y}, {pc.x + pr * 0.75, pc.y}, hi, max(1.2 * zm, 1.0))
			im.DrawList_AddLine(dl, {pc.x, pc.y - pr * 0.75}, {pc.x, pc.y + pr * 0.75}, hi, max(1.2 * zm, 1.0))
		}

	case .Slice_View:
		// Crisp `[ || ]` zero-copy slice socket
		hw := r * 1.02
		hh := r * 0.88
		th := max(1.5 * zm, 1.2)
		bw := hw * 0.42
		im.DrawList_AddRectFilled(dl, {pt.x - hw, pt.y - hh}, {pt.x + hw, pt.y + hh}, bg, 1.5 * zm)
		// Left `[` bracket
		im.DrawList_AddLine(dl, {pt.x - hw, pt.y - hh}, {pt.x - hw + bw, pt.y - hh}, fg, th)
		im.DrawList_AddLine(dl, {pt.x - hw, pt.y - hh}, {pt.x - hw, pt.y + hh}, fg, th)
		im.DrawList_AddLine(dl, {pt.x - hw, pt.y + hh}, {pt.x - hw + bw, pt.y + hh}, fg, th)
		// Right `]` bracket
		im.DrawList_AddLine(dl, {pt.x + hw - bw, pt.y - hh}, {pt.x + hw, pt.y - hh}, fg, th)
		im.DrawList_AddLine(dl, {pt.x + hw, pt.y - hh}, {pt.x + hw, pt.y + hh}, fg, th)
		im.DrawList_AddLine(dl, {pt.x + hw - bw, pt.y + hh}, {pt.x + hw, pt.y + hh}, fg, th)
		if connected {
			im.DrawList_AddRectFilled(dl, {pt.x - hw * 0.36, pt.y - hh * 0.52}, {pt.x + hw * 0.36, pt.y + hh * 0.52}, fg, 1.0 * zm)
		}

	case .Struct_Hex:
		hr := r * 1.06
		im.DrawList_AddNgonFilled(dl, pt, hr, connected ? fg : bg, 6)
		im.DrawList_AddNgon(dl, pt, hr, hovered ? hi : fg, 6, 1.7 * zm)
		if !connected {
			im.DrawList_AddNgonFilled(dl, pt, hr * 0.38, im.GetColorU32ImVec4(thm.with_alpha(col, 0.55)), 6)
		}

	case .Scalar_Copy:
		im.DrawList_AddCircleFilled(dl, pt, r, connected ? fg : bg)
		im.DrawList_AddCircle(dl, pt, r, hovered ? hi : fg, 0, (hovered ? 1.9 : 1.6) * zm)
		if connected {
			// Directional arrow pip on the right side of the socket (Unreal value pin flair)
			tip := [3]im.Vec2{
				{pt.x + r * 0.85, pt.y - r * 0.42},
				{pt.x + r * 1.38, pt.y},
				{pt.x + r * 0.85, pt.y + r * 0.42},
			}
			im.DrawList_AddTriangleFilled(dl, tip[0], tip[1], tip[2], fg)
		} else {
			im.DrawList_AddCircleFilled(dl, pt, max(r * 0.32, 1.2), im.GetColorU32ImVec4(thm.with_alpha(col, 0.42)))
		}
	}
}

// Procedural CAD, CSG, Topology & Panel-Chrome symbols.
CAD_Vector_Symbol :: enum u8 {
	CSG_Mode      = 0,  // 3D CSG boolean block with carved corner
	Mesh_Mode     = 1,  // Subdivided polygon mesh wireframe
	Vertex_Mode   = 2,  // Quad with 4 bright corner vertices
	Edge_Mode     = 3,  // Quad with 1 highlighted thick edge
	Face_Mode     = 4,  // Shaded polygon face
	Object_Mode   = 5,  // Whole-object 3D isometric cube
	Union         = 6,  // Boolean A + B (merged squares)
	Subtract      = 7,  // Boolean A - B (solid square minus dashed square)
	Intersect     = 8,  // Boolean A & B (outlined squares + filled overlap)
	Spline        = 9,  // Smooth cubic curve + control handles
	Box_Shape     = 10, // Isometric box + height arrow
	Extrude       = 11, // Base face + upward normal arrow
	Blast         = 12, // Starburst Geo-Mod crater
	Clip_Plane    = 13, // Cube sliced by diagonal cut line
	Soft_Deform   = 14, // Smooth sine-wave surface
	Pin_Locked    = 15, // Upright push-pin (drawer pinned open)
	Pin_Unlocked  = 16, // Angled unpinned push-pin with slash
	Dock_Left     = 17, // Viewport frame with left rail highlighted
	Dock_Right    = 18, // Viewport frame with right rail highlighted
	Dock_Float    = 19, // Viewport frame with floating center card
}

// Draws a crisp procedural CAD/Panel vector symbol centered inside `[rmin, rmax]`.
draw_cad_vector_symbol :: proc(
	dl:   ^im.DrawList,
	rmin: im.Vec2,
	rmax: im.Vec2,
	sym:  CAD_Vector_Symbol,
	col:  im.Vec4,
) {
	if dl == nil do return
	c    := im.Vec2{(rmin.x + rmax.x) * 0.5, (rmin.y + rmax.y) * 0.5}
	span := min(rmax.x - rmin.x, rmax.y - rmin.y)
	r    := max(span * 0.34, 4.5)
	u_fg := im.GetColorU32ImVec4(col)
	u_lo := im.GetColorU32ImVec4(thm.with_alpha(col, 0.36))
	u_fl := im.GetColorU32ImVec4(thm.with_alpha(col, 0.28))
	th   := clamp(span * 0.068, 1.25, 2.0)

	switch sym {
	case .CSG_Mode, .Object_Mode:
		// Isometric 3D cube (with boolean step notch in CSG_Mode)
		dx := r * 0.86
		dy := r * 0.50
		top := [4]im.Vec2{{c.x, c.y - r}, {c.x + dx, c.y - dy}, {c.x, c.y}, {c.x - dx, c.y - dy}}
		lft := [4]im.Vec2{{c.x - dx, c.y - dy}, {c.x, c.y}, {c.x, c.y + r}, {c.x - dx, c.y + dy}}
		rgt := [4]im.Vec2{{c.x, c.y}, {c.x + dx, c.y - dy}, {c.x + dx, c.y + dy}, {c.x, c.y + r}}
		im.DrawList_AddQuadFilled(dl, top[0], top[1], top[2], top[3], u_fl)
		im.DrawList_AddQuad(dl, top[0], top[1], top[2], top[3], u_fg, th)
		im.DrawList_AddQuad(dl, lft[0], lft[1], lft[2], lft[3], u_fg, th)
		im.DrawList_AddQuad(dl, rgt[0], rgt[1], rgt[2], rgt[3], u_fg, th)
		if sym == .CSG_Mode {
			im.DrawList_AddCircleFilled(dl, {c.x + dx * 0.45, c.y - dy * 0.45}, max(r * 0.24, 1.6), u_fg)
		}

	case .Mesh_Mode:
		// Subdivided polygon quad + diagonal triangulation edge + vertex dots
		p0 := im.Vec2{c.x - r * 0.85, c.y - r * 0.72}
		p1 := im.Vec2{c.x + r * 0.92, c.y - r * 0.88}
		p2 := im.Vec2{c.x + r * 0.78, c.y + r * 0.85}
		p3 := im.Vec2{c.x - r * 0.92, c.y + r * 0.74}
		im.DrawList_AddQuadFilled(dl, p0, p1, p2, p3, u_fl)
		im.DrawList_AddQuad(dl, p0, p1, p2, p3, u_fg, th)
		im.DrawList_AddLine(dl, p0, p2, u_fg, th * 0.85)
		im.DrawList_AddLine(dl, {(p0.x + p3.x) * 0.5, (p0.y + p3.y) * 0.5}, {(p1.x + p2.x) * 0.5, (p1.y + p2.y) * 0.5}, u_lo, th * 0.8)

	case .Vertex_Mode:
		s := r * 0.76
		im.DrawList_AddRect(dl, {c.x - s, c.y - s}, {c.x + s, c.y + s}, u_lo, 0, th * 0.85)
		vr := max(r * 0.28, 2.0)
		im.DrawList_AddCircleFilled(dl, {c.x - s, c.y - s}, vr, u_fg)
		im.DrawList_AddCircleFilled(dl, {c.x + s, c.y - s}, vr, u_fg)
		im.DrawList_AddCircleFilled(dl, {c.x + s, c.y + s}, vr, u_fg)
		im.DrawList_AddCircleFilled(dl, {c.x - s, c.y + s}, vr, u_fg)

	case .Edge_Mode:
		s := r * 0.78
		im.DrawList_AddRect(dl, {c.x - s, c.y - s}, {c.x + s, c.y + s}, u_lo, 0, th * 0.85)
		// Highlight top-left -> bottom-right / top edge boldly
		im.DrawList_AddLine(dl, {c.x - s, c.y - s}, {c.x + s, c.y - s}, u_fg, th * 1.65)
		im.DrawList_AddCircleFilled(dl, {c.x - s, c.y - s}, max(r * 0.20, 1.5), u_fg)
		im.DrawList_AddCircleFilled(dl, {c.x + s, c.y - s}, max(r * 0.20, 1.5), u_fg)

	case .Face_Mode:
		p0 := im.Vec2{c.x - r * 0.72, c.y - r * 0.78}
		p1 := im.Vec2{c.x + r * 0.86, c.y - r * 0.62}
		p2 := im.Vec2{c.x + r * 0.68, c.y + r * 0.82}
		p3 := im.Vec2{c.x - r * 0.86, c.y + r * 0.68}
		im.DrawList_AddQuadFilled(dl, p0, p1, p2, p3, im.GetColorU32ImVec4(thm.with_alpha(col, 0.58)))
		im.DrawList_AddQuad(dl, p0, p1, p2, p3, u_fg, th)

	case .Union:
		// Two overlapping squares filled & outlined as one union silhouette
		s   := r * 0.64
		off := r * 0.30
		a0  := im.Vec2{c.x - off - s, c.y - off - s}
		a1  := im.Vec2{c.x - off + s, c.y - off + s}
		b0  := im.Vec2{c.x + off - s, c.y + off - s}
		b1  := im.Vec2{c.x + off + s, c.y + off + s}
		im.DrawList_AddRectFilled(dl, a0, a1, u_fl, 1.0)
		im.DrawList_AddRectFilled(dl, b0, b1, u_fl, 1.0)
		poly := [8]im.Vec2{
			a0,
			{a1.x, a0.y},
			{a1.x, b0.y},
			{b1.x, b0.y},
			b1,
			{b0.x, b1.y},
			{b0.x, a1.y},
			{a0.x, a1.y},
		}
		im.DrawList_AddPolyline(dl, &poly[0], 8, u_fg, th, im.DrawFlags_Closed)

	case .Subtract:
		// Solid Target Square A (top-left) minus cutter Square B (bottom-right)
		s   := r * 0.64
		off := r * 0.30
		a0  := im.Vec2{c.x - off - s, c.y - off - s}
		a1  := im.Vec2{c.x - off + s, c.y - off + s}
		b0  := im.Vec2{c.x + off - s, c.y + off - s}
		b1  := im.Vec2{c.x + off + s, c.y + off + s}
		l_poly := [6]im.Vec2{
			a0,
			{a1.x, a0.y},
			{a1.x, b0.y},
			b0,
			{b0.x, a1.y},
			{a0.x, a1.y},
		}
		im.DrawList_AddRectFilled(dl, a0, {a1.x, b0.y}, im.GetColorU32ImVec4(thm.with_alpha(col, 0.55)))
		im.DrawList_AddRectFilled(dl, {a0.x, b0.y}, {b0.x, a1.y}, im.GetColorU32ImVec4(thm.with_alpha(col, 0.55)))
		im.DrawList_AddPolyline(dl, &l_poly[0], 6, u_fg, th, im.DrawFlags_Closed)
		im.DrawList_AddRect(dl, b0, b1, u_lo, 1.0, th * 0.85)

	case .Intersect:
		// Outlined Square A & Square B with bright solid overlap square (`A & B`)
		s   := r * 0.64
		off := r * 0.30
		a0  := im.Vec2{c.x - off - s, c.y - off - s}
		a1  := im.Vec2{c.x - off + s, c.y - off + s}
		b0  := im.Vec2{c.x + off - s, c.y + off - s}
		b1  := im.Vec2{c.x + off + s, c.y + off + s}
		im.DrawList_AddRect(dl, a0, a1, u_lo, 1.0, th * 0.85)
		im.DrawList_AddRect(dl, b0, b1, u_lo, 1.0, th * 0.85)
		im.DrawList_AddRectFilled(dl, b0, a1, u_fg, 0.5)

	case .Spline:
		p1 := im.Vec2{c.x - r * 0.88, c.y + r * 0.72}
		p2 := im.Vec2{c.x - r * 0.82, c.y - r * 0.95}
		p3 := im.Vec2{c.x + r * 0.82, c.y + r * 0.95}
		p4 := im.Vec2{c.x + r * 0.88, c.y - r * 0.72}
		im.DrawList_AddBezierCubic(dl, p1, p2, p3, p4, u_fg, th * 1.15)
		im.DrawList_AddCircleFilled(dl, p1, max(r * 0.24, 1.8), u_fg)
		im.DrawList_AddCircleFilled(dl, p4, max(r * 0.24, 1.8), u_fg)
		im.DrawList_AddCircleFilled(dl, c,  max(r * 0.20, 1.5), u_lo)

	case .Box_Shape:
		// Footprint quad at bottom + vertical height pull arrow
		q0 := im.Vec2{c.x, c.y + r * 0.10}
		q1 := im.Vec2{c.x + r * 0.88, c.y + r * 0.52}
		q2 := im.Vec2{c.x, c.y + r * 0.92}
		q3 := im.Vec2{c.x - r * 0.88, c.y + r * 0.52}
		im.DrawList_AddQuadFilled(dl, q0, q1, q2, q3, u_fl)
		im.DrawList_AddQuad(dl, q0, q1, q2, q3, u_fg, th)
		im.DrawList_AddLine(dl, {c.x, c.y + r * 0.45}, {c.x, c.y - r * 0.86}, u_fg, th * 1.15)
		im.DrawList_AddTriangleFilled(dl, {c.x, c.y - r * 1.02}, {c.x + r * 0.36, c.y - r * 0.50}, {c.x - r * 0.36, c.y - r * 0.50}, u_fg)

	case .Extrude:
		// Base face + extruded top face + bold upward arrow
		im.DrawList_AddLine(dl, {c.x - r * 0.82, c.y + r * 0.82}, {c.x + r * 0.82, c.y + r * 0.82}, u_lo, th)
		im.DrawList_AddRectFilled(dl, {c.x - r * 0.58, c.y + r * 0.14}, {c.x + r * 0.58, c.y + r * 0.82}, u_fl, 1.0)
		im.DrawList_AddRect(dl, {c.x - r * 0.58, c.y + r * 0.14}, {c.x + r * 0.58, c.y + r * 0.82}, u_fg, 1.0, th)
		im.DrawList_AddLine(dl, {c.x, c.y + r * 0.14}, {c.x, c.y - r * 0.72}, u_fg, th * 1.2)
		im.DrawList_AddTriangleFilled(dl, {c.x, c.y - r * 1.00}, {c.x + r * 0.40, c.y - r * 0.46}, {c.x - r * 0.40, c.y - r * 0.46}, u_fg)

	case .Blast:
		// 8-spike Geo-Mod crater starburst
		pts: [16]im.Vec2
		for i in 0 ..< 16 {
			ang := f32(i) * (math.PI / 8.0) - math.PI * 0.5
			rad := (i % 2 == 0) ? r * 0.98 : r * 0.44
			pts[i] = {c.x + math.cos(ang) * rad, c.y + math.sin(ang) * rad}
		}
		im.DrawList_AddPolyline(dl, &pts[0], 16, u_fg, th, im.DrawFlags_Closed)
		im.DrawList_AddCircleFilled(dl, c, r * 0.28, u_fg)

	case .Clip_Plane:
		s := r * 0.68
		im.DrawList_AddRect(dl, {c.x - s, c.y - s}, {c.x + s, c.y + s}, u_lo, 1.0, th * 0.9)
		im.DrawList_AddLine(dl, {c.x - r * 0.98, c.y + r * 0.86}, {c.x + r * 0.98, c.y - r * 0.86}, u_fg, th * 1.35)
		im.DrawList_AddCircleFilled(dl, {c.x - r * 0.82, c.y + r * 0.72}, max(r * 0.20, 1.5), u_fg)
		im.DrawList_AddCircleFilled(dl, {c.x + r * 0.82, c.y - r * 0.72}, max(r * 0.20, 1.5), u_fg)

	case .Soft_Deform:
		// Dual sine wave lines representing surface deformation
		im.DrawList_AddBezierCubic(
			dl,
			{c.x - r * 0.95, c.y - r * 0.22},
			{c.x - r * 0.32, c.y - r * 0.98},
			{c.x + r * 0.32, c.y + r * 0.54},
			{c.x + r * 0.95, c.y - r * 0.22},
			u_fg,
			th * 1.15,
		)
		im.DrawList_AddBezierCubic(
			dl,
			{c.x - r * 0.95, c.y + r * 0.36},
			{c.x - r * 0.32, c.y - r * 0.40},
			{c.x + r * 0.32, c.y + r * 1.05},
			{c.x + r * 0.95, c.y + r * 0.36},
			u_lo,
			th * 0.95,
		)

	case .Pin_Locked, .Pin_Unlocked:
		// Crisp push-pin: head bar + tapered body + needle tip (+ diagonal slash when unpinned)
		im.DrawList_AddLine(dl, {c.x - r * 0.52, c.y - r * 0.76}, {c.x + r * 0.52, c.y - r * 0.76}, u_fg, th * 1.3)
		body := [4]im.Vec2{
			{c.x - r * 0.36, c.y - r * 0.72},
			{c.x + r * 0.36, c.y - r * 0.72},
			{c.x + r * 0.56, c.y + r * 0.12},
			{c.x - r * 0.56, c.y + r * 0.12},
		}
		if sym == .Pin_Locked {
			im.DrawList_AddQuadFilled(dl, body[0], body[1], body[2], body[3], u_fg)
		} else {
			im.DrawList_AddQuad(dl, body[0], body[1], body[2], body[3], u_fg, th)
		}
		im.DrawList_AddLine(dl, {c.x, c.y + r * 0.12}, {c.x, c.y + r * 0.88}, u_fg, th * 1.15)
		if sym == .Pin_Unlocked {
			im.DrawList_AddLine(dl, {c.x - r * 0.82, c.y + r * 0.72}, {c.x + r * 0.82, c.y - r * 0.72}, u_fg, th * 1.15)
		}

	case .Dock_Left, .Dock_Right, .Dock_Float:
		rx := r * 0.92
		ry := r * 0.74
		im.DrawList_AddRect(dl, {c.x - rx, c.y - ry}, {c.x + rx, c.y + ry}, u_fg, 1.5, th)
		if sym == .Dock_Left {
			im.DrawList_AddRectFilled(dl, {c.x - rx + 1.5, c.y - ry + 1.5}, {c.x - rx * 0.25, c.y + ry - 1.5}, u_fg, 0.5)
		} else if sym == .Dock_Right {
			im.DrawList_AddRectFilled(dl, {c.x + rx * 0.25, c.y - ry + 1.5}, {c.x + rx - 1.5, c.y + ry - 1.5}, u_fg, 0.5)
		} else {
			im.DrawList_AddRectFilled(dl, {c.x - rx * 0.42, c.y - ry * 0.42}, {c.x + rx * 0.42, c.y + ry * 0.42}, u_fg, 1.0)
		}
	}
}

// Centered square/rectangular CAD vector symbol button (`id` must start with `"##"`).
cad_symbol_button :: proc(
	sym:          CAD_Vector_Symbol,
	id:           cstring,
	size:         im.Vec2,
	tooltip:      cstring = "",
	active:       bool    = false,
	active_color: im.Vec4 = {},
	loc := #caller_location,
) -> (clicked: bool) {
	nc, nv := push_toggle_button_style(active, active_color, false)
	clicked = im.Button(id, size)
	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	txt_col := im.GetStyleColorVec4(.Text)^
	draw_cad_vector_symbol(im.GetWindowDrawList(), rmin, rmax, sym, txt_col)
	pop_toggle_button_style(nc, nv)
	if tooltip != nil && len(string(tooltip)) > 0 {
		_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	}
	return
}

// Button with a crisp leading CAD vector symbol on the left + text label cleanly aligned beside it.
cad_symbol_label_button :: proc(
	sym:          CAD_Vector_Symbol,
	label:        cstring,
	id:           cstring,
	size:         im.Vec2,
	tooltip:      cstring = "",
	active:       bool    = false,
	active_color: im.Vec4 = {},
	loc := #caller_location,
) -> (clicked: bool) {
	nc, nv := push_toggle_button_style(active, active_color, false)
	clicked = im.Button(id, size)
	rmin := im.GetItemRectMin()
	rmax := im.GetItemRectMax()
	dl   := im.GetWindowDrawList()
	txt_v4  := im.GetStyleColorVec4(.Text)^
	txt_u32 := im.GetColorU32ImVec4(txt_v4)

	h       := rmax.y - rmin.y
	ic_sz   := clamp(h - 8.0, 12.0, 16.0)
	gap     := f32(5.0)
	lbl_sz  := im.CalcTextSize(label, nil, false, -1)
	total_w := ic_sz + gap + lbl_sz.x
	start_x := max(rmin.x + 5.0, rmin.x + (rmax.x - rmin.x - total_w) * 0.5)
	ic_min  := im.Vec2{start_x, rmin.y + (h - ic_sz) * 0.5}
	ic_max  := im.Vec2{start_x + ic_sz, ic_min.y + ic_sz}

	draw_cad_vector_symbol(dl, ic_min, ic_max, sym, txt_v4)
	im.DrawList_PushClipRect(dl, {ic_max.x + 2.0, rmin.y}, {rmax.x - 3.0, rmax.y}, true)
	im.DrawList_AddText(dl, {math.round(ic_max.x + gap), math.round(rmin.y + (h - lbl_sz.y) * 0.5)}, txt_u32, label)
	im.DrawList_PopClipRect(dl)

	pop_toggle_button_style(nc, nv)
	if tooltip != nil && len(string(tooltip)) > 0 {
		_tooltip(tooltip, im.HoveredFlags_AllowWhenDisabled, loc)
	}
	return
}
