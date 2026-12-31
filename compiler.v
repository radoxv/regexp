module regexp

import base.errors
import memory
import memory.arena

enum Op {
	dead
	byte_range
	fork
	save
	assertion
	accept
}

struct Inst {
mut:
	op         Op
	out        int
	other      int
	lo         u8
	hi         u8
	slot       int
	check      Assertion
	incoming   int = -1
	link_out   int
	link_other int
}

enum LowerStage {
	enter
	concat_left
	concat_done
	alternate_left
	alternate_join
	capture_done
	repeat_step
	repeat_optional
	repeat_loop
	repeat_required
}

struct LowerFrame {
mut:
	index    int
	out      int
	stage    LowerStage
	aux      int
	next     int
	required int
	optional int
}

fn min_u64(a u64, b u64) u64 {
	return if a < b { a } else { b }
}

fn footprint[T](n int) u64 {
	if n == 0 {
		return 0
	}
	size := u64(sizeof(T))
	slack := memory.align_of[T]() - 1
	if n < 0 || u64(n) > (u64(max_int) - slack) / size {
		return max_u64
	}
	return u64(n) * size + slack
}

fn add_bounded(a u64, b u64, bound u64) !u64 {
	if a > bound || b > bound - a {
		return rx_error(err_compile_limit)
	}
	return a + b
}

fn state_count(body int, copies int, extra int, cap int) int {
	if extra > cap || (copies > 0 && body > (cap - extra) / copies) {
		return cap + 1
	}
	return body * copies + extra
}

fn run_class(ranges &RuneRange, mode EncodingMode, dest &Inst, start int, out int, mut work CompileBudget) !int {
	mut last := -1
	mut used := 0
	mut r := unsafe { &RuneRange(voidptr(ranges)) }
	for r != unsafe { nil } {
		mut lo := next_scalar(r.lo, mode)
		for lo <= r.hi {
			block := first_block(lo, r.hi, mode)
			lo = next_scalar(block.end + 1, mode)
			extra := if last >= 0 { 1 } else { 0 }
			work.spend(u64(block.size + extra))!
			if used > max_int - block.size - extra {
				return rx_error(err_compile_limit)
			}
			mut tail := out
			for j := block.size - 1; j >= 0; j-- {
				if dest != unsafe { nil } {
					unsafe { dest[start + used] = Inst{ op: .byte_range, out: tail, lo: block.low[j], hi: block.high[j] } }
				}
				tail = start + used
				used++
			}
			if extra > 0 {
				if dest != unsafe { nil } {
					unsafe { dest[start + used] = Inst{ op: .fork, out: last, other: tail } }
				}
				tail = start + used
				used++
			}
			last = tail
		}
		r = r.next
	}
	if last < 0 {
		work.spend(1)!
		if dest != unsafe { nil } {
			unsafe { dest[start] = Inst{ op: .dead } }
		}
		return 1
	}
	return used
}

fn estimate(mut p Parser, root int) !int {
	cap := p.limits.max_nfa_states - 3
	if cap < 0 {
		return rx_error(err_compile_limit)
	}
	for i in 0 .. p.node_count {
		p.work.spend(1)!
		mut n := unsafe { p.nodes + i }
		n.cost = match n.op {
			.empty { 0 }
			.class {
				size := run_class(n.ranges, p.opts.encoding, unsafe { nil }, 0, 0, mut p.work)!
				state_count(size, 1, 0, cap)
			}
			.assertion { 1 }
			.capture { state_count(p.get(n.left).cost, 1, 2, cap) }
			.concat, .alternate {
				b := p.get(n.right).cost + if n.op == .alternate { 1 } else { 0 }
				state_count(p.get(n.left).cost, 1, b, cap)
			}
			.repeat {
				child := p.get(n.left)
				if n.hi >= 0 {
					state_count(child.cost, n.hi, n.hi - n.lo, cap)
				} else {
					count := if n.lo == 0 { 1 } else { n.lo }
					extra := if n.lo == 0 && child.nullable { 2 } else { 1 }
					state_count(child.cost, count, extra, cap)
				}
			}
		}
	}
	// Oversized descendants under {0} never emit instructions.
	cost := p.get(root).cost
	if cost > cap {
		return rx_error(err_compile_limit)
	}
	return cost + 3
}

struct Lowerer {
	code  &Inst       = unsafe { nil }
	stack &LowerFrame = unsafe { nil }
mut:
	used int
}

fn (mut l Lowerer) emit(i Inst, mut work CompileBudget) !int {
	work.spend(1)!
	at := l.used
	unsafe { l.code[at] = i }
	l.used++
	return at
}

fn ordered_fork(greedy bool, take int, skip int) Inst {
	return if greedy {
		Inst{ op: .fork, out: take, other: skip }
	} else {
		Inst{ op: .fork, out: skip, other: take }
	}
}

fn (mut l Lowerer) lower(root int, out int, mut p Parser) !int {
	mut depth := 0
	mut result := out
	unsafe { l.stack[0] = LowerFrame{ index: root, out: out } }
	for depth >= 0 {
		p.work.spend(1)!
		mut f := unsafe { l.stack + depth }
		n := p.get(f.index)
		mut child := LowerFrame{ index: -1 }
		match f.stage {
			.enter {
				match n.op {
					.empty { result = f.out }
					.class {
						count := run_class(n.ranges, p.opts.encoding, l.code, l.used, f.out, mut p.work)!
						l.used += count
						result = l.used - 1
					}
					.assertion {
						result = l.emit(Inst{ op: .assertion, out: f.out, check: n.check }, mut p.work)!
					}
					.concat {
						f.stage = .concat_left
						child = LowerFrame{ index: n.right, out: f.out }
					}
					.alternate {
						f.stage = .alternate_left
						child = LowerFrame{ index: n.right, out: f.out }
					}
					.capture {
						f.stage = .capture_done
						save := l.emit(Inst{ op: .save, out: f.out, slot: n.lo * 2 + 1 }, mut p.work)!
						child = LowerFrame{ index: n.left, out: save }
					}
					.repeat {
						f.stage = .repeat_step
						f.required = n.lo
						f.next = f.out
						if n.hi < 0 {
							f.stage = .repeat_loop
							f.aux = l.emit(Inst{}, mut p.work)!
							child = LowerFrame{ index: n.left, out: f.aux }
						} else {
							f.optional = n.hi - n.lo
							continue
						}
					}
				}
			}
			.concat_left {
				f.stage = .concat_done
				child = LowerFrame{ index: n.left, out: result }
			}
			.concat_done {}
			.alternate_left {
				f.aux = result
				f.stage = .alternate_join
				child = LowerFrame{ index: n.left, out: f.out }
			}
			.alternate_join {
				result = l.emit(ordered_fork(true, result, f.aux), mut p.work)!
			}
			.capture_done {
				result = l.emit(Inst{ op: .save, out: result, slot: n.lo * 2 }, mut p.work)!
			}
			.repeat_loop {
				loop := ordered_fork(n.greedy, result, f.out)
				unsafe { l.code[f.aux] = loop }
				if f.required > 0 {
					f.required--
					f.next = result
				} else if p.get(n.left).nullable {
					f.next = l.emit(loop, mut p.work)!
				} else {
					f.next = f.aux
				}
				f.stage = .repeat_step
				continue
			}
			.repeat_optional {
				f.next = l.emit(ordered_fork(n.greedy, result, f.out), mut p.work)!
				f.stage = .repeat_step
				continue
			}
			.repeat_step {
				if f.optional > 0 {
					f.optional--
					f.stage = .repeat_optional
					child = LowerFrame{ index: n.left, out: f.next }
				} else if f.required > 0 {
					// A mandatory copy's entry becomes the continuation of the next copy.
					f.required--
					f.stage = .repeat_required
					child = LowerFrame{ index: n.left, out: f.next }
				} else {
					result = f.next
				}
			}
			.repeat_required {
				f.next = result
				f.stage = .repeat_step
				continue
			}
		}
		if child.index >= 0 {
			depth++
			unsafe { l.stack[depth] = child }
		} else {
			depth--
		}
	}
	return result
}

fn validate_compile(opts CompileOptions, limits CompileLimits, size int) ! {
	if opts.encoding !in [.strict_utf8, .raw_bytes]
		|| opts.case_fold !in [.disabled, .ascii_sensitive, .ascii_insensitive] {
		return rx_error(err_invalid_policy)
	}
	if limits.max_pattern_bytes <= 0 || limits.max_ast_depth <= 0 || limits.max_compile_work == 0
		|| limits.max_compile_bytes == 0 || limits.max_nfa_states <= 0 || limits.max_repetition <= 0
		|| limits.max_captures <= 0 || limits.max_program_bytes == 0 {
		return rx_error(err_invalid_limits)
	}
	if size > limits.max_pattern_bytes || size > (max_int - 4) / 3 {
		return rx_error(err_compile_limit)
	}
}

fn push_start(code &Inst, pc int, head int) int {
	// The predecessor links are not live yet. Reuse them to visit each PC once.
	if unsafe { code[pc].link_other } != 0 {
		return head
	}
	unsafe {
		code[pc].link_other = 1
		code[pc].link_out = head
	}
	return pc
}

fn (mut s ProgramState) index_start_bytes() {
	code := s.nfa
	mut head := push_start(code, s.entry, -1)
	// The offset step and seed visit, then one visit per epsilon edge
	// (including revisits), plus the fork pops and register restores.
	s.failed_start_steps = 2
	mut first := -1
	mut multiple := false
	for head >= 0 {
		i := unsafe { code[head] }
		head = i.link_out
		match i.op {
			.dead {}
			.byte_range {
				lo, hi := int(i.lo), int(i.hi)
				for word in (lo >> 6) .. (hi >> 6) + 1 {
					left := if word == lo >> 6 { max_u64 << (lo & 63) } else { max_u64 }
					right := if word == hi >> 6 { max_u64 >> (63 - (hi & 63)) } else { max_u64 }
					s.start_bytes[word] |= left & right
				}
				multiple = multiple || lo != hi || (first >= 0 && first != lo)
				first = lo
			}
			.fork {
				s.failed_start_steps += 3
				head = push_start(code, i.other, head)
				head = push_start(code, i.out, head)
			}
			.save {
				s.failed_start_steps++
				if i.slot < 2 {
					s.failed_start_steps++
				} else {
					s.capture_restore_steps++
				}
				head = push_start(code, i.out, head)
			}
			.assertion {
				s.has_start_assertion = true
				head = push_start(code, i.out, head)
			}
			.accept {
				s.can_match_empty = true
			}
		}
	}
	if !multiple {
		s.single_start_byte = first
	}
}

fn index_predecessors(code &Inst, count int) {
	for pc in 0 .. count {
		inst := unsafe { code[pc] }
		unsafe {
			code[pc].link_out = 0
			code[pc].link_other = 0
		}
		if inst.op in [.fork, .save, .assertion] {
			unsafe {
				code[pc].link_out = code[inst.out].incoming
				code[inst.out].incoming = pc * 2
			}
		}
		if inst.op == .fork {
			unsafe {
				code[pc].link_other = code[inst.other].incoming
				code[inst.other].incoming = pc * 2 + 1
			}
		}
	}
}

// compile builds owned executable code without retaining the source string.
pub fn compile(pattern string, opts CompileOptions, limits CompileLimits) !Program {
	validate_compile(opts, limits, pattern.len)!
	mut work := CompileBudget{ limit: limits.max_compile_work }
	work.spend(u64(pattern.len))!
	data := unsafe { pattern.str.vbytes(pattern.len) }
	if opts.encoding == .strict_utf8 {
		mut i := 0
		for i < data.len {
			s := decode_utf8(data, i)
			if s.width == 0 {
				return rx_error(err_invalid_utf8)
			}
			i += s.width
		}
	}
	nodes := pattern.len * 3 + 4
	frames := if limits.max_ast_depth < pattern.len {
		limits.max_ast_depth + 1
	} else {
		pattern.len + 1
	}
	names := pattern.len / 5 + 1
	alignment := memory.align_of[Hir]()
	max_arena := min_u64(limits.max_compile_bytes, u64(max_int))
	parser_bytes := u64(sizeof(Parser))
	overhead := alignment - 1 + u64(sizeof(ProgramState)) + parser_bytes
	minimum_a := add_bounded(footprint[Hir](nodes), footprint[ParseFrame](frames), max_arena)!
	minimum_b := add_bounded(footprint[ParsedName](names), footprint[LowerFrame](nodes), max_arena)!
	minimum := add_bounded(minimum_a, minimum_b, max_arena)!
	base_without_code := add_bounded(minimum, overhead, max_arena)!
	base := add_bounded(base_without_code, footprint[Inst](3), max_arena)!
	ranges := u64(pattern.len) * 8 + 2
	room := max_arena - base
	reserve := if ranges > room / u64(sizeof(RuneRange)) {
		room
	} else {
		ranges * u64(sizeof(RuneRange))
	}
	capacity := minimum + reserve
	scratch := arena.new(arena.ArenaConfig{ capacity: capacity, base_alignment: alignment }) or {
		errors.destroy_error(err)
		return rx_error(err_allocation_failed)
	}
	mut p := &Parser{
		opts:    opts
		limits:  limits
		pattern: data
		work:    work
		scratch: scratch
	}
	defer {
		p.scratch.destroy()
		unsafe { free(p) }
	}
	p.nodes = temporary_items[Hir](mut p.scratch, nodes)!
	p.frames = temporary_items[ParseFrame](mut p.scratch, frames)!
	p.names = temporary_items[ParsedName](mut p.scratch, names)!
	if opts.encoding == .raw_bytes {
		for b in data {
			if b >= 128 {
				return rx_error(err_invalid_syntax)
			}
		}
	}
	root := p.parse()!
	count := estimate(mut p, root)!
	program_bound := min_u64(limits.max_program_bytes, max_arena - capacity - alignment + 1 - parser_bytes)
	pool_size := add_bounded(footprint[GroupName](p.name_count), footprint[u8](p.name_bytes), program_bound)!
	backing := add_bounded(footprint[Inst](count), pool_size, program_bound)!
	add_bounded(backing, u64(sizeof(ProgramState)), program_bound)!
	stack := temporary_items[LowerFrame](mut p.scratch, p.node_count)!
	mut state := &ProgramState{ opts: opts, captures: p.captures }
	mut complete := false
	defer {
		if !complete {
			destroy_program_state(mut state)
		}
	}
	state.code = allocate_buffer[Inst](count)!
	addr := state.code.address()!
	code := unsafe { &Inst(voidptr(addr)) }
	mut lower := Lowerer{ code: code, stack: stack }
	accept := lower.emit(Inst{ op: .accept }, mut p.work)!
	finish := lower.emit(Inst{ op: .save, slot: 1, out: accept }, mut p.work)!
	entry := lower.lower(root, finish, mut p)!
	state.entry = lower.emit(Inst{ op: .save, slot: 0, out: entry }, mut p.work)!
	state.nfa = code
	// Reserve the per-instruction indexing work before traversing the NFA.
	p.work.spend(u64(count))!
	state.index_start_bytes()
	index_predecessors(code, count)
	if p.name_count > 0 {
		state.names = allocate_buffer[GroupName](p.name_count)!
		state.name_bytes = allocate_buffer[u8](p.name_bytes)!
		mut offset := 0
		for i in 0 .. p.name_count {
			name := unsafe { p.names[i] }
			p.work.spend(u64(name.len) + 1)!
			state.names.set(i, GroupName{name.group, offset, name.len})!
			for j in 0 .. name.len {
				state.name_bytes.set(offset + j, data[name.start + j])!
			}
			offset += name.len
		}
	}
	state.id = issue_program_id()!
	complete = true
	return Program{ state: state }
}
