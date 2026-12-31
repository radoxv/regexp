module regexp

import base.context as bctx
import memory

#include <string.h>

fn C.memchr(voidptr, i32, uint) voidptr

struct WorkspaceLayout {
	states int
	slots  int
	row    int
	frames int
	dense  int
	regs   int
	winner int
	count  int
}

struct VisitStamp {
	generation u32
	index      int
}

struct SparseSet {
mut:
	stamp      &VisitStamp = unsafe { nil }
	dense      &int        = unsafe { nil }
	generation u32
	count      int
}

struct WorkspaceState {
mut:
	id             u64
	mode           WorkspaceMode
	limits         ExecLimits
	layout         WorkspaceLayout
	store          memory.Buffer[int]
	marks          memory.Buffer[VisitStamp]
	look           memory.Buffer[u64]
	cells          &int = unsafe { nil }
	seen           SparseSet
	index          CursorIndex
	cursor_enabled bool
}

// Workspace owns exclusive scratch space. It is neither concurrent nor reentrant.
pub struct Workspace {
mut:
	state &WorkspaceState = unsafe { nil }
}

// is_valid reports whether the workspace owns its scratch.
pub fn (w &Workspace) is_valid() bool {
	return w.state != unsafe { nil }
}

// destroy frees the scratch without touching the program.
pub fn (mut w Workspace) destroy() {
	if w.state != unsafe { nil } {
		destroy_workspace_state(mut w.state)
		w.state = unsafe { nil }
	}
}

fn destroy_workspace_state(mut w WorkspaceState) {
	w.store.destroy()
	w.marks.destroy()
	w.look.destroy()
	unsafe { free(w) }
}

fn workspace_layout(prog &Program, mode WorkspaceMode, limits ExecLimits) !WorkspaceLayout {
	if !prog.is_valid() {
		return rx_error(err_uninitialized)
	}
	if mode !in [.match_and_find, .full_captures] {
		return rx_error(err_invalid_policy)
	}
	if limits.max_input_bytes <= 0 || limits.max_work_steps == 0 || limits.max_workspace_bytes == 0
		|| limits.cancel_check_interval == 0 || limits.cancel_check_interval > 65536 {
		return rx_error(err_invalid_limits)
	}
	m := prog.state.code.len()
	c := if mode == .full_captures { prog.num_captures() } else { 0 }
	// Two queues of (PC, registers), at most one deferred frame per PC,
	// a mutable register file, and a winning snapshot.
	if c > (max_int - 3) / 2 || m > (max_int - 3) / 4 {
		return rx_error(err_workspace_limit)
	}
	slots := (c + 1) * 2
	row := slots + 1
	available := max_int - (4 * m + 3) - slots
	if available < slots || m > (available - slots) / 2 / row {
		return rx_error(err_workspace_limit)
	}
	frames := 2 * m * row
	dense := frames + 3 * (m + 1)
	regs := dense + m
	winner := regs + slots
	count := winner + slots
	data, marks := footprint[int](count), footprint[VisitStamp](m)
	state := u64(sizeof(WorkspaceState))
	maximum := limits.max_workspace_bytes
	if data == max_u64 || marks == max_u64 || maximum < state || data > maximum - state
		|| marks > maximum - state - data {
		return rx_error(err_workspace_limit)
	}
	return WorkspaceLayout{m, slots, row, frames, dense, regs, winner, count}
}

fn build_workspace(prog &Program, mode WorkspaceMode, limits ExecLimits, layout WorkspaceLayout, cursor_enabled bool) !Workspace {
	mut w := &WorkspaceState{
		id:             prog.state.id
		mode:           mode
		limits:         limits
		layout:         layout
		cursor_enabled: cursor_enabled
	}
	mut complete := false
	defer {
		if !complete {
			destroy_workspace_state(mut w)
		}
	}
	w.store = allocate_buffer[int](layout.count)!
	w.marks = allocate_buffer[VisitStamp](layout.states)!
	cursor_words := if cursor_enabled { cursor_capacity(layout, limits) } else { 0 }
	if cursor_words > 0 {
		w.look = allocate_buffer[u64](cursor_words)!
		raw := w.look.address()!
		w.index.bits = unsafe { &u64(voidptr(raw)) }
	}
	addr := w.store.address()!
	stamp := w.marks.address()!
	w.cells = unsafe { &int(voidptr(addr)) }
	w.seen = SparseSet{
		stamp: unsafe { &VisitStamp(voidptr(stamp)) }
		dense: unsafe { w.cells + layout.dense }
	}
	complete = true
	return Workspace{ state: w }
}

// new_workspace allocates exclusive scratch for the supplied program and limits.
pub fn new_workspace(prog &Program, mode WorkspaceMode, limits ExecLimits) !Workspace {
	layout := workspace_layout(prog, mode, limits)!
	workspace := build_workspace(prog, mode, limits, layout, true)!
	return workspace
}

// new_match_workspace allocates ordinary matching scratch without a cursor index.
pub fn new_match_workspace(prog &Program, mode WorkspaceMode, limits ExecLimits) !Workspace {
	layout := workspace_layout(prog, mode, limits)!
	workspace := build_workspace(prog, mode, limits, layout, false)!
	return workspace
}

// rebind_workspace commits only after the new binding and capacity are ready.
pub fn rebind_workspace(mut ws Workspace, prog &Program, mode WorkspaceMode, limits ExecLimits) ! {
	if !ws.is_valid() {
		return rx_error(err_uninitialized)
	}
	layout := workspace_layout(prog, mode, limits)!
	data, marks := ws.state.store.allocated_bytes(), ws.state.marks.allocated_bytes()
	look := ws.state.look.allocated_bytes()
	cursor_enabled := ws.state.cursor_enabled
	required_look := if cursor_enabled { cursor_capacity(layout, limits) } else { 0 }
	maximum := limits.max_workspace_bytes - u64(sizeof(WorkspaceState))
	if ws.state.store.len() >= layout.count && ws.state.marks.len() >= layout.states
		&& data <= maximum && marks <= maximum - data && look <= maximum - data - marks
		&& ws.state.look.len() >= required_look {
		ws.state.id = prog.state.id
		ws.state.mode = mode
		ws.state.limits = limits
		ws.state.layout = layout
		ws.state.seen.dense = unsafe { ws.state.cells + layout.dense }
		ws.state.index.token = 0
		return
	}
	replacement := build_workspace(prog, mode, limits, layout, cursor_enabled)!
	ws.destroy()
	ws = replacement
}

struct Execution {
	ctx    &bctx.Context
	limits ExecLimits
mut:
	steps     u64
	until     u32
	non_ascii bool
}

fn new_execution(ctx &bctx.Context, limits ExecLimits) Execution {
	return Execution{ ctx: unsafe { ctx }, limits: limits, until: limits.cancel_check_interval }
}

fn (e &Execution) poll() ! {
	match e.ctx.cause_code() {
		0 {}
		bctx.err_canceled { return rx_error(err_canceled) }
		bctx.err_deadline_exceeded { return rx_error(err_deadline_exceeded) }
		else { return rx_error(err_uninitialized) }
	}
}

fn (mut e Execution) step() ! {
	if e.steps == e.limits.max_work_steps {
		return rx_error(err_exec_limit)
	}
	e.steps++
	e.until--
	if e.until == 0 {
		e.until = e.limits.cancel_check_interval
		e.poll()!
	}
}

@[inline]
fn (e Execution) batch_limit() u64 {
	return min_u64(e.limits.max_work_steps - e.steps, u64(e.until))
}

fn (mut e Execution) charge(work u64) ! {
	mut remaining := work
	for remaining != 0 {
		n := min_u64(remaining, e.batch_limit())
		if n == 0 {
			return rx_error(err_exec_limit)
		}
		e.steps += n
		e.until -= u32(n)
		remaining -= n
		if e.until == 0 {
			e.until = e.limits.cancel_check_interval
			e.poll()!
		}
	}
}

fn (mut s SparseSet) advance() {
	s.count = 0
	s.generation = if s.generation == max_u32 { u32(1) } else { s.generation + 1 }
}

fn (mut s SparseSet) visit(pc int) bool {
	// A stale stamp may have the same generation after wrap, but it cannot
	// be in the active dense prefix unless this offset has already seen it.
	item := unsafe { s.stamp[pc] }
	if item.generation == s.generation && item.index < s.count
		&& unsafe { s.dense[item.index] } == pc {
		return false
	}
	unsafe {
		s.stamp[pc] = VisitStamp{s.generation, s.count}
		s.dense[s.count] = pc
	}
	s.count++
	return true
}

fn validate_execution(prog &Program, ws &Workspace, ctx &bctx.Context, data []u8, start int, anchor Anchor) ! {
	if !prog.is_valid() || !ws.is_valid() || !ctx.is_initialized() {
		return rx_error(err_uninitialized)
	}
	if ws.state.id != prog.state.id {
		return rx_error(err_workspace_mismatch)
	}
	if anchor !in [.none, .start, .both] {
		return rx_error(err_invalid_policy)
	}
	if start < 0 || start > data.len {
		return rx_error(err_invalid_input)
	}
	if data.len > ws.state.limits.max_input_bytes {
		return rx_error(err_exec_limit)
	}
}

@[inline]
fn load_word(ptr &u8) u64 {
	mut word := u64(0)
	unsafe { C.memcpy(&word, ptr, sizeof(u64)) }
	return word
}

fn validate_haystack(data []u8, start int, mode EncodingMode, mut e Execution) ! {
	if mode == .raw_bytes {
		return
	}
	bytes := unsafe { &u8(data.data) }
	mut pos := 0
	for pos < data.len {
		end := pos + int(min_u64(u64(data.len - pos), e.batch_limit()))
		mut run := pos
		for end - run >= 8 && unsafe { load_word(bytes + run) } & u64(0x8080808080808080) == 0 {
			run += 8
		}
		if run != pos {
			e.charge(u64(run - pos))!
			pos = run
			continue
		}
		s := decode_utf8(data, pos)
		if s.width <= 1 {
			e.step()!
			if s.width == 0 {
				return rx_error(err_invalid_utf8)
			}
		} else {
			e.charge(u64(s.width))!
			e.non_ascii = true
		}
		pos += s.width
	}
	if start < data.len && continuation(data[start]) {
		return rx_error(err_invalid_input)
	}
}

fn assertion_holds(check Assertion, data []u8, pos int) bool {
	prev := if pos > 0 { int(data[pos - 1]) } else { -1 }
	next := if pos < data.len { int(data[pos]) } else { -1 }
	return match check {
		.text_start { pos == 0 }
		.text_end { pos == data.len }
		.line_start { pos == 0 || prev == `\n` }
		.line_end { pos == data.len || next == `\n` }
		.word { word_byte(prev) != word_byte(next) }
		.not_word { word_byte(prev) == word_byte(next) }
	}
}

struct Pike {
	code   &Inst = unsafe { nil }
	cells  &int  = unsafe { nil }
	layout WorkspaceLayout
	data   []u8
	anchor Anchor
	slots  int
mut:
	reachable &u64 = unsafe { nil }
	next      int
	out_count int
	pos       int
	accepted  bool
}

fn (p &Pike) copy_slots(from int, to int, mut e Execution) ! {
	for j in 0 .. p.slots {
		e.step()!
		unsafe { p.cells[to + j] = p.cells[from + j] }
	}
}

fn (p &Pike) reset_slots(mut e Execution) ! {
	for i in 0 .. p.slots {
		e.step()!
		unsafe { p.cells[p.layout.regs + i] = -1 }
	}
}

// DFS with explicit deferred branches and register restoration. The first
// arrival at each PC wins at this byte offset, independent of capture history.
fn (mut p Pike) closure(seed int, mut s SparseSet, mut e Execution) ! {
	mut height := 0
	mut pc := seed
	for {
		if pc < 0 {
			if height == 0 {
				return
			}
			height--
			e.step()!
			frame := p.layout.frames + 3 * height
			pc = unsafe { p.cells[frame] }
			if pc < 0 {
				slot := unsafe { p.cells[frame + 1] }
				unsafe { p.cells[slot] = p.cells[frame + 2] }
			}
			continue
		}
		e.step()!
		if (p.reachable != unsafe { nil } && !bit_set(p.reachable, pc)) || !s.visit(pc) {
			pc = -1
			continue
		}
		i := unsafe { p.code[pc] }
		match i.op {
			.dead { pc = -1 }
			.fork {
				frame := p.layout.frames + 3 * height
				unsafe { p.cells[frame] = i.other }
				height++
				pc = i.out
			}
			.save {
				if i.slot < p.slots {
					frame := p.layout.frames + 3 * height
					slot := p.layout.regs + i.slot
					unsafe {
						p.cells[frame] = -1
						p.cells[frame + 1] = slot
						p.cells[frame + 2] = p.cells[slot]
						p.cells[slot] = p.pos
					}
					height++
				}
				pc = i.out
			}
			.assertion {
				pc = if assertion_holds(i.check, p.data, p.pos) { i.out } else { -1 }
			}
			.byte_range {
				if p.pos < p.data.len {
					b := p.data[p.pos]
					if b >= i.lo && b <= i.hi {
						row := p.next + p.out_count * p.layout.row
						unsafe { p.cells[row] = i.out }
						p.copy_slots(p.layout.regs, row + 1, mut e)!
						p.out_count++
					}
				}
				pc = -1
			}
			.accept {
				if p.anchor != .both || p.pos == p.data.len {
					p.copy_slots(p.layout.regs, p.layout.winner, mut e)!
					p.accepted = true
					return
				}
				pc = -1
			}
		}
	}
}

@[inline]
fn (s &ProgramState) starts_with(b u8) bool {
	return s.start_bytes[int(b) >> 6] & (u64(1) << (b & 63)) != 0
}

fn (s &ProgramState) skip_bytes(bytes &u8, len int) int {
	if s.single_start_byte >= 0 {
		hit := unsafe { &u8(C.memchr(bytes, i32(s.single_start_byte), uint(len))) }
		return if hit == unsafe { nil } { len } else { unsafe { hit - bytes } }
	}
	mut n := 0
	for n < len && !s.starts_with(unsafe { bytes[n] }) {
		n++
	}
	return n
}

fn (mut p Pike) skip_starts(s &ProgramState, mut e Execution) ! {
	cost := s.failed_start_steps + u64(p.slots) + if p.slots > 2 {
		s.capture_restore_steps
	} else {
		0
	}
	for p.pos < p.data.len {
		window := e.batch_limit()
		if window == 0 {
			return rx_error(err_exec_limit)
		}
		// Only scan offsets whose first step can precede the next poll or limit.
		len := int(min_u64(u64(p.data.len - p.pos), 1 + (window - 1) / cost))
		bytes := unsafe { &u8(p.data.data) + p.pos }
		skipped := s.skip_bytes(bytes, len)
		mut work := u64(skipped) * cost
		if e.non_ascii {
			for j in 0 .. skipped {
				if continuation(unsafe { bytes[j] }) {
					work -= cost - 1
				}
			}
		}
		e.charge(work)!
		p.pos += skipped
		if skipped < len {
			return
		}
	}
}

fn pike_run(prog &Program, mut w WorkspaceState, data []u8, start int, anchor Anchor, capture bool, indexed bool, mut e Execution) !MatchResult {
	mut p := Pike{
		code:   prog.state.nfa
		cells:  w.cells
		layout: w.layout
		data:   data
		anchor: anchor
		pos:    start
		slots:  if capture { w.layout.slots } else { 2 }
	}
	bank := p.layout.states * p.layout.row
	mut active := 0
	mut count := 0
	mut found := false
	skip_enabled := anchor == .none && !indexed && !prog.state.can_match_empty
		&& !prog.state.has_start_assertion
	for {
		if skip_enabled && count == 0 && !found && p.pos < data.len
			&& !prog.state.starts_with(data[p.pos]) {
			p.skip_starts(prog.state, mut e)!
		}
		e.step()!
		if indexed {
			p.reachable = cursor_row(prog.state, mut w, data, p.pos, mut e)!
		}
		w.seen.advance()
		p.out_count = 0
		p.accepted = false
		p.next = bank - active
		for j in 0 .. count {
			row := active + j * p.layout.row
			p.copy_slots(row + 1, p.layout.regs, mut e)!
			p.closure(unsafe { p.cells[row] }, mut w.seen, mut e)!
			if p.accepted {
				break
			}
		}
		if !found && !p.accepted && (p.pos == start || anchor == .none)
			&& (prog.encoding() == .raw_bytes || p.pos == data.len || !continuation(data[p.pos])) {
			p.reset_slots(mut e)!
			p.closure(prog.state.entry, mut w.seen, mut e)!
		}
		found = found || p.accepted
		if p.pos == data.len || (p.out_count == 0 && (found || anchor != .none)) {
			break
		}
		p.pos++
		active = p.next
		count = p.out_count
	}
	return MatchResult{
		status:     if found { .matched } else { .no_match }
		span:       winning_span(w, found, 0)
		steps_used: e.steps
	}
}

fn winning_span(w &WorkspaceState, found bool, group int) Span {
	if found {
		slot := w.layout.winner + 2 * group
		start, end := unsafe { w.cells[slot] }, unsafe { w.cells[slot + 1] }
		if start >= 0 {
			return Span{start, end, true}
		}
	}
	return Span{}
}

// find returns the leftmost-first match and charged work at the chosen anchor.
pub fn find(prog &Program, mut ws Workspace, ctx &bctx.Context, haystack []u8, start int, anchor Anchor) !MatchResult {
	validate_execution(prog, ws, ctx, haystack, start, anchor)!
	mut e := new_execution(ctx, ws.state.limits)
	e.poll()!
	validate_haystack(haystack, start, prog.encoding(), mut e)!
	result := pike_run(prog, mut ws.state, haystack, start, anchor, false, false, mut e)!
	e.poll()!
	return result
}

// is_match reports whether a match exists under the chosen anchor.
pub fn is_match(prog &Program, mut ws Workspace, ctx &bctx.Context, haystack []u8, start int, anchor Anchor) !MatchStatus {
	result := find(prog, mut ws, ctx, haystack, start, anchor)!
	return result.status
}

// captures_into commits group 0 and all user groups only after a successful search.
pub fn captures_into(prog &Program, mut ws Workspace, ctx &bctx.Context, haystack []u8, start int, anchor Anchor, mut dst []Span) !MatchResult {
	validate_execution(prog, ws, ctx, haystack, start, anchor)!
	groups := prog.num_captures() + 1
	if ws.state.mode != .full_captures || dst.len < groups {
		return rx_error(err_destination_too_small)
	}
	mut e := new_execution(ctx, ws.state.limits)
	e.poll()!
	validate_haystack(haystack, start, prog.encoding(), mut e)!
	result := pike_run(prog, mut ws.state, haystack, start, anchor, true, false, mut e)!
	for _ in 0 .. groups {
		e.step()!
	}
	e.poll()!
	for i in 0 .. groups {
		dst[i] = winning_span(ws.state, result.status.is_matched(), i)
	}
	return MatchResult{ ...result, steps_used: e.steps }
}

// Cursor binds to the address and length of an immutable borrowed haystack.
pub struct Cursor {
mut:
	id           u64
	token        u64
	data         voidptr = unsafe { nil }
	len          int
	pos          int
	previous_end int = -1
	validated    bool
	done         bool
}

// new_cursor binds an iterator to the supplied immutable, borrowed input.
pub fn new_cursor(prog &Program, haystack []u8, start int) !Cursor {
	if !prog.is_valid() {
		return rx_error(err_uninitialized)
	}
	if start < 0 || start > haystack.len {
		return rx_error(err_invalid_input)
	}
	token := issue_id(unsafe { &u64(&cursor_id_counter.next) })
	if token == 0 {
		return rx_error(err_exec_limit)
	}
	return Cursor{ id: prog.state.id, token: token, data: haystack.data, len: haystack.len, pos: start }
}

// find_next returns the next non-overlapping match without allocating scratch.
pub fn find_next(prog &Program, mut ws Workspace, ctx &bctx.Context, haystack []u8, mut cur Cursor) !MatchResult {
	validate_execution(prog, ws, ctx, haystack, cur.pos, .none)!
	if cur.id == 0 {
		return rx_error(err_uninitialized)
	}
	if cur.id != prog.state.id || cur.data != haystack.data || cur.len != haystack.len {
		return rx_error(err_invalid_input)
	}
	if !ws.state.cursor_enabled {
		return rx_error(err_workspace_limit)
	}
	mut e := new_execution(ctx, ws.state.limits)
	e.poll()!
	mut next := cur
	if !next.validated {
		validate_haystack(haystack, next.pos, prog.encoding(), mut e)!
		next.validated = true
	}
	if !next.done && ws.state.index.token != next.token {
		prepare_index(prog.state, mut ws.state, haystack, next.token, mut e)!
	}
	for !next.done {
		result := pike_run(prog, mut ws.state, haystack, next.pos, .none, false, true, mut e)!
		if !result.status.is_matched() {
			next.done = true
			break
		}
		span := result.span
		next.pos = span.end
		if span.start == span.end {
			if span.end == haystack.len {
				next.done = true
			} else {
				e.step()!
				width := if prog.encoding() == .raw_bytes {
					1
				} else {
					decode_utf8(haystack, span.end).width
				}
				next.pos += width
			}
			if span.start == next.previous_end {
				continue
			}
		}
		next.previous_end = span.end
		e.poll()!
		cur = next
		return MatchResult{ ...result, steps_used: e.steps }
	}
	e.poll()!
	cur = next
	return MatchResult{ steps_used: e.steps }
}
