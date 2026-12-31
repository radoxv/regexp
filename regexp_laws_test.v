module regexp

import base.context
import base.errors

fn test_pike_steps_are_linear_and_exactly_budgeted() {
	patterns := ['(a*)*b', '(a+a+)+b', '((a?){2,4})*b']!
	for pattern in patterns {
		mut p := compile(pattern, CompileOptions{ encoding: .strict_utf8, case_fold: .disabled }, limits_untrusted_pattern())!
		defer { p.destroy() }
		base := exec_limits_untrusted()
		mut w := new_workspace(&p, .match_and_find, base)!
		defer { w.destroy() }
		mut ctx := context.background()
		defer { ctx.destroy() }
		mut data := []u8{len: 2048, init: `a`}
		defer { unsafe { data.free() } }
		half := unsafe { data.data.vbytes(1024) }
		r1 := find(&p, mut w, &ctx, half, 0, .none)!
		r2 := find(&p, mut w, &ctx, data, 0, .none)!
		assert r1.status == .no_match && r2.status == .no_match
		assert r2.steps_used < r1.steps_used * 3
		rebind_workspace(mut w, &p, .match_and_find, ExecLimits{ ...base, max_work_steps: r2.steps_used })!
		assert find(&p, mut w, &ctx, data, 0, .none)!.steps_used == r2.steps_used
		rebind_workspace(mut w, &p, .match_and_find, ExecLimits{ ...base, max_work_steps: r2.steps_used - 1 })!
		if _ := find(&p, mut w, &ctx, data, 0, .none) {
			assert false
		} else {
			assert errors.code_of(err) == err_exec_limit
			errors.destroy_error(err)
		}
	}
}

struct StartScanCase {
	pattern string
	text    string
	start   int
	mode    EncodingMode
	span    Span
}

fn test_start_scan_matches_scalar_steps_and_captures() {
	cases := [
		StartScanCase{'needle[0-9]+', 'qqéqqqqqqéneedle42', 2, .strict_utf8, Span{12, 20, true}},
		StartScanCase{'(?:(a?)*b|[é€]x)(z)', 'qqéqq€xz', 0, .strict_utf8, Span{6, 11, true}},
		StartScanCase{r'[\x3e-\x42\x80](X+)', '\xffqqq\x80XX', 0, .raw_bytes, Span{4, 7, true}},
		StartScanCase{r'[\x3e-\x42]\x00', 'qqA\x00', 0, .raw_bytes, Span{2, 4, true}},
		StartScanCase{'[XYZ][a-z]+=[0-9]+', 'qqqqéqqqq', 0, .strict_utf8, Span{}},
	]!
	mut ctx := context.background()
	defer { ctx.destroy() }
	limits := ExecLimits{ ...exec_limits_untrusted(), cancel_check_interval: 19 }
	for tc in cases {
		data := unsafe { tc.text.str.vbytes(tc.text.len) }
		mut p := compile(tc.pattern, CompileOptions{ encoding: tc.mode, case_fold: .disabled }, limits_untrusted_pattern())!
		defer { p.destroy() }
		mut w := new_match_workspace(&p, .full_captures, limits)!
		defer { w.destroy() }
		mut fast := []Span{len: p.num_captures() + 1}
		mut scalar := []Span{len: fast.len}
		defer {
			unsafe {
				fast.free()
				scalar.free()
			}
		}
		got := find(&p, mut w, &ctx, data, tc.start, .none)!
		cap := captures_into(&p, mut w, &ctx, data, tc.start, .none, mut fast)!
		assert got.span == tc.span
		// Force the ordinary Pike loop for the same NFA and input.
		p.state.has_start_assertion = true
		assert find(&p, mut w, &ctx, data, tc.start, .none)! == got
		assert captures_into(&p, mut w, &ctx, data, tc.start, .none, mut scalar)! == cap
		assert fast == scalar
		p.state.has_start_assertion = false
		rebind_workspace(mut w, &p, .full_captures, ExecLimits{ ...limits, max_work_steps: got.steps_used })!
		assert find(&p, mut w, &ctx, data, tc.start, .none)! == got
		rebind_workspace(mut w, &p, .full_captures, ExecLimits{ ...limits, max_work_steps: got.steps_used - 1 })!
		if _ := find(&p, mut w, &ctx, data, tc.start, .none) {
			assert false
		} else {
			assert errors.code_of(err) == err_exec_limit
			errors.destroy_error(err)
		}
	}
}

fn test_ascii_words_preserve_utf8_error_step() {
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := '_aaaaaaaaaaaaaaaa\xf0\x80\x80\x80'
	data := unsafe { (text.str + 1).vbytes(text.len - 1) }
	for budget in 16 .. 18 {
		limits := ExecLimits{ ...exec_limits_untrusted(), max_work_steps: u64(budget), cancel_check_interval: 9 }
		mut e := new_execution(&ctx, limits)
		if _ := validate_haystack(data, 0, .strict_utf8, mut e) {
			assert false
		} else {
			assert errors.code_of(err) == if budget == 16 {
				err_exec_limit
			} else {
				err_invalid_utf8
			}
			errors.destroy_error(err)
		}
		assert e.steps == u64(budget)
	}
}

fn cursor_steps(p &Program, mut w Workspace, ctx &context.Context, size int) !u64 {
	mut data := []u8{len: size, init: `a`}
	defer { unsafe { data.free() } }
	mut cursor := new_cursor(p, data, 0)!
	mut total := u64(0)
	for i in 0 .. size {
		result := find_next(p, mut w, ctx, data, mut cursor)!
		assert result.span == Span{i, i + 1, true}
		total += result.steps_used
	}
	assert find_next(p, mut w, ctx, data, mut cursor)!.status == .no_match
	return total
}

fn test_cursor_does_not_rescan_failed_greedy_suffixes() {
	mut p := compile('a.*z|a', CompileOptions{ encoding: .raw_bytes, case_fold: .disabled }, limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := new_workspace(&p, .match_and_find, exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	lo := cursor_steps(&p, mut w, &ctx, 512)!
	hi := cursor_steps(&p, mut w, &ctx, 1024)!
	assert hi < 3 * lo
}

fn test_match_only_workspace_has_no_input_scaled_reservation() {
	mut p := compile('a|b{100}', CompileOptions{ encoding: .raw_bytes, case_fold: .disabled }, limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := new_match_workspace(&p, .match_and_find, exec_limits_trusted())!
	defer { w.destroy() }
	assert w.state.look.len() == 0
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'aa'
	data := unsafe { text.str.vbytes(text.len) }
	assert find(&p, mut w, &ctx, data, 0, .none)!.span == Span{0, 1, true}
	mut cur := new_cursor(&p, data, 0)!
	if _ := find_next(&p, mut w, &ctx, data, mut cur) {
		assert false
	} else {
		assert errors.code_of(err) == err_workspace_limit
		errors.destroy_error(err)
	}
	rebind_workspace(mut w, &p, .full_captures, exec_limits_untrusted())!
	assert w.state.look.len() == 0
}

struct TestTime {
mut:
	ns   u64
	tick bool
}

fn fake_now(data voidptr) u64 {
	mut clock := unsafe { &TestTime(data) }
	if clock.tick {
		clock.ns++
	}
	return clock.ns
}

fn test_scans_poll_on_the_last_budgeted_step() {
	text := 'qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq'
	data := unsafe { text.str.vbytes(text.len) }
	modes := [EncodingMode.raw_bytes, .strict_utf8]!
	for mode in modes {
		mut p := compile('needle[0-9]+', CompileOptions{ encoding: mode, case_fold: .disabled }, limits_untrusted_pattern())!
		defer { p.destroy() }
		for budget in 16 .. 18 {
			limits := ExecLimits{ ...exec_limits_untrusted(), max_work_steps: u64(budget), cancel_check_interval: 17 }
			mut w := new_match_workspace(&p, .match_and_find, limits)!
			defer { w.destroy() }
			mut clock := &TestTime{ ns: 1 }
			defer { unsafe { free(clock) } }
			src := context.new_monotonic_source(fake_now, clock, 1)!
			mut root := context.background_with_clock(src)!
			defer { root.destroy() }
			mut child, mut owner := context.with_deadline_bounded(mut root, 3, 1, 1)!
			defer {
				owner.close()
				child.destroy()
			}
			clock.tick = true
			if _ := find(&p, mut w, &child, data, 0, .none) {
				assert false
			} else {
				assert errors.code_of(err) == if budget == 16 {
					err_exec_limit
				} else {
					err_deadline_exceeded
				}
				errors.destroy_error(err)
			}
		}
	}
}

fn test_in_flight_deadline_and_capture_commit_work_are_transactional() {
	opts := CompileOptions{ encoding: .strict_utf8, case_fold: .disabled }
	mut p := compile('(a+)', opts, limits_untrusted_pattern())!
	defer { p.destroy() }
	policy := ExecLimits{ ...exec_limits_untrusted(), cancel_check_interval: 1 }
	mut w := new_workspace(&p, .full_captures, policy)!
	defer { w.destroy() }
	mut clock := &TestTime{ ns: 1 }
	defer { unsafe { free(clock) } }
	src := context.new_monotonic_source(fake_now, clock, 1)!
	mut root := context.background_with_clock(src)!
	defer { root.destroy() }
	mut child, mut owner := context.with_deadline_bounded(mut root, 6, 1, 1)!
	defer {
		owner.close()
		child.destroy()
	}
	text := 'aaaaaa'
	data := unsafe { text.str.vbytes(text.len) }
	sentinel := Span{9, 10, true}
	mut dst := []Span{len: 3, init: sentinel}
	defer { unsafe { dst.free() } }
	clock.tick = true
	if _ := captures_into(&p, mut w, &child, data, 0, .none, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_exceeded
		errors.destroy_error(err)
	}
	assert dst[0] == sentinel && dst[1] == sentinel && dst[2] == sentinel
	r := captures_into(&p, mut w, &root, data, 0, .none, mut dst)!
	dst[0], dst[1] = sentinel, sentinel
	rebind_workspace(mut w, &p, .full_captures, ExecLimits{ ...policy, max_work_steps: r.steps_used - 1 })!
	if _ := captures_into(&p, mut w, &root, data, 0, .none, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_exec_limit
		errors.destroy_error(err)
	}
	assert dst[0] == sentinel && dst[1] == sentinel && dst[2] == sentinel
}

fn test_cancel_deadline_rebind_and_wraparound() {
	opts := CompileOptions{ encoding: .strict_utf8, case_fold: .disabled }
	mut p := compile('(a?)a', opts, limits_untrusted_pattern())!
	defer { p.destroy() }
	mut q := compile('a', opts, limits_untrusted_pattern())!
	defer { q.destroy() }
	policy := exec_limits_untrusted()
	mut w := new_workspace(&p, .full_captures, policy)!
	defer { w.destroy() }
	clock := &TestTime{ ns: 1 }
	defer { unsafe { free(clock) } }
	src := context.new_monotonic_source(fake_now, clock, 1)!
	mut root := context.background_with_clock(src)!
	defer { root.destroy() }
	mut expired, mut expire := context.with_deadline_bounded(mut root, 2, 1, 1)!
	defer {
		expire.close()
		expired.destroy()
	}
	mut canceled, mut cancel := context.with_cancel_bounded(mut root, 1, 1)!
	defer {
		cancel.close()
		canceled.destroy()
	}
	cancel.cancel()
	unsafe { clock.ns = 3 }
	text := [u8(`a`)]!
	data := unsafe { (&u8(&text[0])).vbytes(1) }
	mut dst := []Span{len: 2, init: Span{9, 10, true}}
	defer { unsafe { dst.free() } }
	if _ := captures_into(&p, mut w, &canceled, data, 0, .none, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
	if _ := captures_into(&p, mut w, &expired, data, 0, .none, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_exceeded
		errors.destroy_error(err)
	}
	assert dst[0] == Span{9, 10, true} && dst[1] == Span{9, 10, true}
	if _ := find(&q, mut w, &root, data, 0, .none) {
		assert false
	} else {
		assert errors.code_of(err) == err_workspace_mismatch
		errors.destroy_error(err)
	}
	if _ := rebind_workspace(mut w, &q, .match_and_find, ExecLimits{ ...policy, max_workspace_bytes: 1 }) {
		assert false
	} else {
		assert errors.code_of(err) == err_workspace_limit
		errors.destroy_error(err)
	}
	assert find(&p, mut w, &root, data, 0, .none)!.status.is_matched()
	original := w.state.cells
	rebind_workspace(mut w, &q, .match_and_find, policy)!
	assert w.state.cells == original
	w.state.seen.generation = max_u32
	for i in 0 .. w.state.layout.states {
		unsafe { w.state.seen.stamp[i] = VisitStamp{1, i} }
	}
	assert find(&q, mut w, &root, data, 0, .both)!.span == Span{0, 1, true}
}

fn test_generation_wrap_does_not_consume_the_per_match_budget() {
	mut p := compile('a|b{1000}', CompileOptions{ encoding: .raw_bytes, case_fold: .disabled }, limits_untrusted_pattern())!
	defer { p.destroy() }
	policy := ExecLimits{ ...exec_limits_untrusted(), max_work_steps: 64 }
	mut w := new_workspace(&p, .match_and_find, policy)!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'a'
	data := unsafe { text.str.vbytes(text.len) }
	before := find(&p, mut w, &ctx, data, 0, .start)!
	w.state.seen.generation = max_u32
	after := find(&p, mut w, &ctx, data, 0, .start)!
	assert after == before
}

struct WorkerArg {
	program &Program
}

fn worker(arg &WorkerArg) {
	defer { unsafe { free(arg) } }
	mut w := new_workspace(arg.program, .match_and_find, exec_limits_untrusted()) or { panic(err) }
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'xxabb'
	data := unsafe { text.str.vbytes(text.len) }
	for _ in 0 .. 200 {
		result := find(arg.program, mut w, &ctx, data, 0, .none) or { panic(err) }
		assert result.span == Span{2, 5, true}
		mut another := compile('b', CompileOptions{ encoding: .raw_bytes, case_fold: .disabled }, limits_untrusted_pattern()) or { panic(err) }
		another.destroy()
	}
}

fn test_shared_immutable_program_and_concurrent_compiles() {
	owned := compile('((a)?b)+', CompileOptions{ encoding: .strict_utf8, case_fold: .disabled }, limits_untrusted_pattern())!
	mut p := &Program{ ...owned }
	defer {
		p.destroy()
		unsafe { free(p) }
	}
	mut handles := []thread{cap: 4}
	defer { unsafe { handles.free() } }
	for _ in 0 .. 4 {
		arg := &WorkerArg{ program: p }
		handles << spawn worker(arg)
	}
	handles.wait()
}
