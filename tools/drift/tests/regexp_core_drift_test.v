module main

import base.context
import base.errors
import drift_v
import regexp
import x.json2

const opts = regexp.CompileOptions{ encoding: .strict_utf8, case_fold: .ascii_sensitive }

fn compile_code(pattern string, options regexp.CompileOptions, limits regexp.CompileLimits) int {
	mut p := regexp.compile(pattern, options, limits) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code
	}
	p.destroy()
	return 0
}

fn text_span(s regexp.Span) string {
	return '${s.start}:${s.end}'
}

fn find_span(pattern string, text string, start int, anchor regexp.Anchor) !regexp.Span {
	mut p := regexp.compile(pattern, opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := regexp.new_workspace(&p, .match_and_find, regexp.exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	data := unsafe { text.str.vbytes(text.len) }
	result := regexp.find(&p, mut w, &ctx, data, start, anchor)!
	return result.span
}

fn find_code(p &regexp.Program, mut w regexp.Workspace, ctx &context.Context, text string, start int) int {
	data := unsafe { text.str.vbytes(text.len) }
	if _ := regexp.find(p, mut w, ctx, data, start, .none) {
		return 0
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code
	}
}

fn capture_group(pattern string, text string, group int) !string {
	mut p := regexp.compile(pattern, opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := regexp.new_workspace(&p, .full_captures, regexp.exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	data := unsafe { text.str.vbytes(text.len) }
	mut dst := []regexp.Span{len: p.num_captures() + 1}
	defer { unsafe { dst.free() } }
	regexp.captures_into(&p, mut w, &ctx, data, 0, .none, mut dst)!
	return text_span(dst[group])
}

fn capture_rejection() !int {
	mut p := regexp.compile('(a)', opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := regexp.new_workspace(&p, .full_captures, regexp.exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'a'
	data := unsafe { text.str.vbytes(text.len) }
	sentinel := regexp.Span{9, 10, true}
	mut dst := [sentinel]
	defer { unsafe { dst.free() } }
	if _ := regexp.captures_into(&p, mut w, &ctx, data, 0, .none, mut dst) {
		return error('capture error expected')
	} else {
		code := errors.code_of(err)
		errors.destroy_error(err)
		assert dst[0] == sentinel
		return code
	}
}

fn cursor_pair(pattern string, text string) !(regexp.Span, regexp.Span) {
	mut p := regexp.compile(pattern, opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := regexp.new_workspace(&p, .match_and_find, regexp.exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	data := unsafe { text.str.vbytes(text.len) }
	mut c := regexp.new_cursor(&p, data, 0)!
	a := regexp.find_next(&p, mut w, &ctx, data, mut c)!
	b := regexp.find_next(&p, mut w, &ctx, data, mut c)!
	return a.span, b.span
}

fn work(pattern string, fill u8) !string {
	mut p := regexp.compile(pattern, opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	policy := regexp.exec_limits_untrusted()
	mut w := regexp.new_workspace(&p, .match_and_find, policy)!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	mut text := []u8{len: 2048, init: fill}
	defer { unsafe { text.free() } }
	small := unsafe { text.data.vbytes(1024) }
	a := regexp.find(&p, mut w, &ctx, small, 0, .none)!
	b := regexp.find(&p, mut w, &ctx, text, 0, .none)!
	regexp.rebind_workspace(mut w, &p, .match_and_find, regexp.ExecLimits{ ...policy, max_work_steps: b.steps_used })!
	c := regexp.find(&p, mut w, &ctx, text, 0, .none)!
	ok := a.status == .no_match && b.status == .no_match && c == b && b.steps_used < 3 * a.steps_used
	regexp.rebind_workspace(mut w, &p, .match_and_find, regexp.ExecLimits{ ...policy, max_work_steps: b.steps_used - 1 })!
	code := find_code(&p, mut w, &ctx, unsafe { tos(text.data, text.len) }, 0)
	return '${ok},${code}'
}

struct Clock {
mut:
	ns u64
}

fn now(data voidptr) u64 {
	return unsafe { (&Clock(data)).ns }
}

fn context_case() !string {
	mut p := regexp.compile('a', opts, regexp.limits_untrusted_pattern())!
	defer { p.destroy() }
	mut q := regexp.compile('a|b', opts, regexp.limits_untrusted_pattern())!
	defer { q.destroy() }
	policy := regexp.exec_limits_untrusted()
	mut w := regexp.new_workspace(&p, .match_and_find, policy)!
	defer { w.destroy() }
	mut clock := &Clock{ ns: 1 }
	defer { unsafe { free(clock) } }
	source := context.new_monotonic_source(now, clock, 1)!
	mut root := context.background_with_clock(source)!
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
	clock.ns = 3
	a := find_code(&p, mut w, &canceled, 'a', 0)
	b := find_code(&p, mut w, &expired, 'a', 0)
	c := find_code(&q, mut w, &root, 'a', 0)
	regexp.rebind_workspace(mut w, &q, .match_and_find, policy)!
	text := 'a'
	r := regexp.find(&q, mut w, &root, unsafe { text.str.vbytes(text.len) }, 0, .none)!
	return '${a},${b},${c},${text_span(r.span)}'
}

fn observe(operation string) !string {
	limits := regexp.limits_untrusted_pattern()
	match operation {
		'policy' {
			a := compile_code('a', regexp.CompileOptions{}, limits)
			b := compile_code('a', opts, regexp.CompileLimits{})
			return '${a},${b}'
		}
		'syntax' {
			patterns := [r'\1', r'\0', '(?=a)', '(?>a+)', 'a++', r'\p{L}', r'\Q', '{,3}', r'\x{D800}',
				'(?<x>a)(?P<x>b)']!
			mut codes := []string{cap: patterns.len}
			defer { unsafe { codes.free() } }
			for pattern in patterns {
				codes << compile_code(pattern, opts, limits).str()
			}
			return codes.join(',')
		}
		'compile-budget' {
			a := compile_code('((a{100}){100}){100}', opts, limits)
			b := compile_code('[[:^space:]]', opts, regexp.CompileLimits{ ...limits, max_compile_bytes: 16 })
			return '${a},${b}'
		}
		'priority' {
			a := find_span('a|ab', 'ab', 0, .none)!
			b := find_span('a|ab', 'ab', 0, .both)!
			return '${text_span(a)},${text_span(b)}'
		}
		'captures' {
			a := capture_group('(a*)*', '', 1)!
			b := capture_group('(a*){2,3}', '', 1)!
			c := capture_group('(a){0}', 'a', 1)!
			d := capture_group('((a)?b)+', 'abb', 2)!
			e := capture_rejection()!
			return '${a},${b},${c},${d},${e}'
		}
		'utf8' {
			mut p := regexp.compile('a|.', opts, limits)!
			defer { p.destroy() }
			mut w := regexp.new_workspace(&p, .match_and_find, regexp.exec_limits_untrusted())!
			defer { w.destroy() }
			mut ctx := context.background()
			defer { ctx.destroy() }
			a := find_code(&p, mut w, &ctx, 'a\xff', 0)
			b := find_code(&p, mut w, &ctx, 'é', 1)
			return '${a},${b}'
		}
		'classes' {
			a := find_span('(?i)[^a]', 'A', 0, .both)!
			b := find_span('(?i)k', 'K', 0, .both)!
			c := find_span(r'\s', '\v', 0, .both)!
			d := find_span('[[:space:]]', '\v', 0, .both)!
			e, f := cursor_pair('(?m)$', 'a\r\n')!
			return '${a.matched},${b.matched},${c.matched},${d.matched},${text_span(e)},${text_span(f)}'
		}
		'cursor' {
			a, b := cursor_pair('', 'é')!
			c := find_span(r'\B', 'aa', 1, .start)!
			d := find_span(r'\A', 'aa', 1, .start)!
			e := find_span('(?m)^', 'x\n', 2, .start)!
			return '${text_span(a)},${text_span(b)},${text_span(c)},${text_span(d)},${text_span(e)}'
		}
		'work' {
			a := work('(a*)*b', `a`)!
			b := work('(x+x+)+y', `x`)!
			return '${a},${b}'
		}
		'context' { return context_case() }
		else { return error('unknown regexp contract operation') }
	}
}

fn test_regexp_core_contract() ! {
	cases := [
		'compile-rejects-unset-policy-and-zero-limits',
		'compile-rejects-non-linear-and-unsupported-syntax',
		'compile-enforces-peak-arena-and-multiplicative-nfa-limits',
		'leftmost-first-and-anchor-both-semantics',
		'captures-nullable-loops-and-transactional-dst',
		'strict-utf8-full-validation-and-start-boundary',
		'ascii-case-fold-before-negate-and-posix-space-vs-s',
		'cursor-find-next-empty-match-utf8-advancement-and-context',
		'linear-redos-immunity-and-budget-exactness',
		'cooperative-cancel-deadline-and-workspace-rebind-reuse',
	]
	result := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'regexp-core'
		test:     'tools.drift.tests.regexp_core_drift_test#test_regexp_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			op := ctx.when_str(cid, 'operation')!
			value := observe(op)!
			payload := '{"observed":"${value}"}'
			ctx.check_projection(cid, payload)!
			if !ctx.in_mutation {
				parsed := json2.decode[json2.Any](payload)!
				ctx.record_observation_with_writes(cid, parsed, []string{})
			}
		}
	})!
	assert result == 'passed'
}
