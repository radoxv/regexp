module regexp

struct CursorIndex {
mut:
	bits   &u64 = unsafe { nil }
	token  u64
	stride int
	block  int
	window int
	loaded int = -1
}

fn cursor_block(last int) int {
	mut n := 2
	for n < last / n {
		n *= 2
	}
	return n
}

fn cursor_stride(states int) int {
	return (states - 1) / 64 + 1
}

fn cursor_rows(last int, block int) int {
	window := if last < block { last + 1 } else { block }
	// Boundary rows, followed by the reconstructible window and two scratch rows.
	return last / block + 1 + window + 2
}

fn cursor_capacity(layout WorkspaceLayout, policy ExecLimits) int {
	base := u64(sizeof(WorkspaceState)) + footprint[int](layout.count) + footprint[VisitStamp](layout.states)
	room := min_u64(policy.max_workspace_bytes - base, u64(max_int))
	slack := footprint[u64](1) - u64(sizeof(u64))
	if room < slack + 8 {
		return 0
	}
	available := int((room - slack) / 8)
	stride := cursor_stride(layout.states)
	// All reverse rows are scanned on the first call. Do not reserve for an
	// input length which cannot possibly complete even that initial pass.
	positions := policy.max_work_steps / (u64(layout.states) + u64(stride))
	if positions == 0 {
		return 0
	}
	max_len := int(min_u64(positions - 1, u64(policy.max_input_bytes)))
	rows := cursor_rows(max_len, cursor_block(max_len))
	room_rows := available / stride
	if room_rows < cursor_rows(0, 2) {
		return 0
	}
	return if rows <= room_rows { stride * rows } else { stride * room_rows }
}

fn bit_set(row &u64, pc int) bool {
	return unsafe { row[pc / 64] } & (u64(1) << (pc % 64)) != 0
}

fn reverse_insert(row &u64, queue &int, pc int, count int) int {
	if !bit_set(row, pc) {
		unsafe {
			row[pc / 64] |= u64(1) << (pc % 64)
			queue[count] = pc
		}
		return count + 1
	}
	return count
}

// Compute existence, not priority, backwards. Forward Pike closure still
// selects the ordered winner; infeasible forks cannot force suffix rescans.
fn reverse_row(p &ProgramState, data []u8, pos int, row &u64, next &u64, queue &int, stride int, mut e Execution) ! {
	for j in 0 .. stride {
		e.step()!
		unsafe { row[j] = 0 }
	}
	mut count := 0
	for pc in 0 .. p.code.len() {
		e.step()!
		inst := unsafe { p.nfa[pc] }
		if inst.op == .accept || (inst.op == .byte_range && pos < data.len
			&& data[pos] >= inst.lo && data[pos] <= inst.hi && bit_set(next, inst.out)) {
			count = reverse_insert(row, queue, pc, count)
		}
	}
	mut j := 0
	for j < count {
		e.step()!
		dst := unsafe { queue[j] }
		j++
		mut edge := unsafe { p.nfa[dst].incoming }
		for edge >= 0 {
			e.step()!
			pc := edge / 2
			inst := unsafe { p.nfa[pc] }
			if inst.op != .assertion || assertion_holds(inst.check, data, pos) {
				count = reverse_insert(row, queue, pc, count)
			}
			edge = if edge % 2 == 0 { inst.link_out } else { inst.link_other }
		}
	}
}

fn prepare_index(p &ProgramState, mut w WorkspaceState, data []u8, token u64, mut e Execution) ! {
	last := data.len
	stride := cursor_stride(w.layout.states)
	if u64(last) + 1 > (e.limits.max_work_steps - e.steps) / (u64(w.layout.states) + u64(stride)) {
		return rx_error(err_exec_limit)
	}
	block := cursor_block(last)
	rows := cursor_rows(last, block)
	if rows > w.look.len() / stride {
		return rx_error(err_workspace_limit)
	}
	w.index.token = 0
	w.index.loaded = -1
	w.index.stride = stride
	w.index.block = block
	w.index.window = last / block + 1
	queue := unsafe { w.cells + w.layout.frames }
	a := unsafe { w.index.bits + (rows - 2) * stride }
	b := unsafe { a + stride }
	for pos := last; pos >= 0; pos-- {
		row, next := if (last - pos) % 2 == 0 { a, b } else { b, a }
		reverse_row(p, data, pos, row, next, queue, stride, mut e)!
		if pos % block == 0 {
			offset := (pos / block) * stride
			for j in 0 .. stride {
				e.step()!
				unsafe { w.index.bits[offset + j] = row[j] }
			}
		}
	}
	w.index.token = token
}

fn cursor_row(p &ProgramState, mut w WorkspaceState, data []u8, pos int, mut e Execution) !&u64 {
	stride := w.index.stride
	block := w.index.block
	first := pos - pos % block
	row := unsafe { w.index.bits + (w.index.window + pos % block) * stride }
	if w.index.loaded == first {
		return row
	}
	w.index.loaded = -1
	queue := unsafe { w.cells + w.layout.frames }
	remaining := data.len - first
	last := if remaining < block { data.len } else { first + block - 1 }
	for i := last; i >= first; i-- {
		slot := w.index.window + (i - first)
		target := unsafe { w.index.bits + slot * stride }
		next := if i == last && i < data.len {
			unsafe { w.index.bits + (i / block + 1) * stride }
		} else {
			unsafe { target + stride }
		}
		reverse_row(p, data, i, target, next, queue, stride, mut e)!
	}
	w.index.loaded = first
	return row
}
