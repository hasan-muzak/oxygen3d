package render

import "../gpu"
import "../material"

// Materials on the members of a crowd. The GPU sorts members by the shape and its level of detail, and all of those are
// drawn at once. So a shape has one shader: its members may have different materials only as long as these are made
// from the same graph with the same switches. The first member with a material decides.

@(private)
Shape_Look :: struct {
	materials: [dynamic]int, // that members had so far, each one once; the first belongs to the shape
	radius:    f32, // of the ball around it, as long as nothing bends it
	// For this frame:
	group:     int, // of the shader plus one, or 0 for the plain one
	special:   bool,
	bends:     bool,
	shadow:    rawptr, // shader of its shadow
	version:   int, // of its materials together
}

@(private)
material_for :: proc(c: ^Crowd, d: Member_Desc) -> int {
	l := &c.looks[d.shape]
	number := d.material > 0 && d.material < MAX_TABLE ? d.material : 0
	if number == 0 do return len(l.materials) > 0 ? l.materials[0] : 0
	for m in l.materials do if m == number do return number
	append(&l.materials, number)
	return number
}

@(private)
crowd_has_materials :: proc(r: ^Renderer) -> bool {
	if r.settings.materials == nil do return false
	for l in r.settings.crowd.looks do if l.group > 0 do return true
	return false
}

// Which shader every shape has in this frame. After materials_frame and before crowd_update.
@(private)
crowd_materials :: proc(r: ^Renderer) {
	c, m := r.settings.crowd, r.settings.materials
	c.problem = ""
	if m == nil do return
	for &l, i in c.looks do if len(l.materials) > 0 {
		group, version := -1, 0
		for number, k in l.materials {
			if number > len(m.states) {
				group = -1
				break
			}
			s := m.states[number - 1]
			version += s.version
			if k == 0 do group = s.group
			else if s.group != group {
				c.problem = "The members of one shape have materials that need different shaders, so the shape is drawn without any."
				group = -1
				break
			}
		}
		if group >= 0 && m.groups[group].shown == nil do group = -1
		if group >= 0 && m.groups[group].shown.model == .Glass {
			c.problem = "Glass cannot be drawn for a crowd, only for single things."
			group = -1
		}
		l.group = group + 1
		l.special = group >= 0 && is_special(m, group + 1)
		bends := group >= 0 && m.groups[group].shown.moves
		if bends != l.bends {
			// As for single things: what bends may leave its ball by as much as that is wide.
			l.bends = bends
			c.shapes[i].ball.w = bends ? l.radius * 2 : l.radius
			c.tables_changed = true
			c.version += 1
			for &k, chunk in c.chunks do if k.used > 0 && !k.dirty {
				k.dirty = true
				append(&c.dirty, chunk)
			}
		}
		// Shadows of what stands still are kept, and must be drawn again when the holes in it change.
		shadow: rawptr
		if group >= 0 do if shader, level := group_shader(m, group, true, .Crowd_Shadow); shader > 0 do shadow = crowd_pipe(m, shader, level, .Crowd_Shadow).native
		if shadow != l.shadow || shadow != nil && version != l.version do c.version += 1
		l.shadow, l.version = shadow, version
	}
}

@(private)
crowd_pipe :: proc(m: ^Materials, shader: int, level: material.Level, pass: material.Pass) -> gpu.Render_Pipeline {
	return m.pipes[m.groups[shader - 1].shown.keys[level][pass]].pipeline
}

// Neighbours in the table that have the same shader are drawn together. `buffers` ends with the table.
@(private)
crowd_draw_materials :: proc(r: ^Renderer, buffers: []gpu.Buffer_Slice, arguments: gpu.Buffer, pass: material.Pass, solid, fading: gpu.Render_Pipeline, special: bool) {
	c, m := r.settings.crowd, r.settings.materials
	with: [dynamic; 24]gpu.Buffer_Slice
	append(&with, ..buffers[:len(buffers) - 1])
	bind_materials(m, &with)
	append(&with, buffers[len(buffers) - 1])
	plain, _, _ := material.plain_pass(pass)
	small, plain_wish := plain == .Side || plain == .Shadow, plain == .Wish
	// A level is taken from the distance on where its error is small enough, so that tells how large it can be at most.
	error := f32(max(r.crowd_look.error, 0.01) / crowd_height(r))
	for half in 0 ..< 2 {
		usual := half == 0 ? solid : fading
		if usual.native == nil && plain != .Wish do continue
		way := pass
		if half == 1 && plain != .Wish do way = pass == .Crowd_Moving ? .Crowd_Moving_Fading : .Crowd_Fading
		first := half * len(c.lots)
		run_from, run_to, run_shader := first, first, 0
		run := usual
		flush :: proc(c: ^Crowd, m: ^Materials, r: ^Renderer, p: gpu.Render_Pipeline, shader: int, plain, with: []gpu.Buffer_Slice, arguments: gpu.Buffer, from, to: int) {
			if to <= from || shader == 0 && p.native == nil do return
			if shader == 0 do gpu.draw_indirect(p, {buffers = plain}, c.indices, arguments, from, to - from, size_of(Lot))
			else do gpu.draw_indirect(p, {buffers = with, textures = material_textures(m), samplers = {material_sampler(m, r)}}, c.indices, arguments, from, to - from, size_of(Lot))
		}
		for s, i in c.shapes do for level in 0 ..< int(s.levels) {
			l := &c.looks[i]
			lot := first + int(s.first) + level
			p, shader := usual, 0
			if l.group > 0 {
				far := small || level > 0 && l.radius * error < s.errors[level] * m.groups[l.group - 1].far_size
				which: material.Level
				if shader, which = group_shader(m, l.group - 1, far, way); shader > 0 do p = crowd_pipe(m, shader, which, way)
			}
			taken := (shader > 0 && l.special && !small) == special || plain_wish
			if !taken || p.native != run.native || lot != run_to {
				flush(c, m, r, run, run_shader, buffers, with[:], arguments, run_from, run_to)
				run_from, run_to = lot, lot
			}
			if taken do run, run_shader, run_to = p, shader, lot + 1
		}
		flush(c, m, r, run, run_shader, buffers, with[:], arguments, run_from, run_to)
	}
}
