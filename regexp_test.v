module regexp

import base.context
import base.errors

const test_opts = CompileOptions{ encoding: .strict_utf8, case_fold: .ascii_sensitive }

fn searched(pattern string, text string, start int, anchor Anchor) !MatchResult {
	owned := compile(pattern, test_opts, limits_untrusted_pattern())!
	mut p := &Program{ ...owned }
	defer {
		p.destroy()
		unsafe { free(p) }
	}
	mut w := new_workspace(p, .match_and_find, exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := &context.Context{}
	unsafe { *ctx = context.background() }
	defer {
		ctx.destroy()
		unsafe { free(ctx) }
	}
	result := find(p, mut w, ctx, unsafe { text.str.vbytes(text.len) }, start, anchor)!
	return result
}

fn compile_code(pattern string, opts CompileOptions, limits CompileLimits) int {
	mut p := compile(pattern, opts, limits) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return code
	}
	p.destroy()
	p.destroy()
	return 0
}

fn test_policies_and_unsupported_constructs() {
	limits := limits_untrusted_pattern()
	assert compile_code('a', CompileOptions{}, limits) == err_invalid_policy
	assert compile_code('a', test_opts, CompileLimits{}) == err_invalid_limits
	patterns := [r'\1', r'\0', r'\377', '(?=a)', '(?<=a)', '(?>a+)', 'a++', 'a{2}+', r'\p{L}',
		r'\Qx\E', '(?x)', r'\C']!
	for pattern in patterns {
		assert compile_code(pattern, test_opts, limits) == err_unsupported_syntax
	}
	malformed := ['a{,3}', r'\x{D800}', '(?<a>a)(?P<a>b)', '(?<>a)', '[z-a]', 'a{5,2}', '(a', '[a',
		'^*', 'a**']!
	for pattern in malformed {
		assert compile_code(pattern, test_opts, limits) == err_invalid_syntax
	}
}

fn test_anchored_priority_context_and_unicode_classes() {
	assert searched('a|ab', 'ab', 0, .none)!.span == Span{0, 1, true}
	assert searched('a|ab', 'ab', 0, .both)!.span == Span{0, 2, true}
	assert searched('a*?', 'aaa', 0, .both)!.span == Span{0, 3, true}
	assert searched(r'\Ba', 'za', 1, .start)!.span == Span{1, 2, true}
	assert searched(r'\Aa', 'za', 1, .start)!.span == Span{}
	assert searched('(?m)^a', '\na', 1, .start)!.span == Span{1, 2, true}
	assert searched('(?m)$', 'a\r\n', 0, .none)!.span == Span{2, 2, true}
	assert searched('(?i)[^a]', 'A', 0, .both)!.span == Span{}
	assert searched('(?i)k', 'K', 0, .both)!.span == Span{}
	assert searched(r'\s', '\v', 0, .both)!.span == Span{}
	assert searched('[[:space:]]', '\v', 0, .both)!.span == Span{0, 1, true}
	assert searched(r'^[\x{D7FF}-\x{E000}]$', '\uE000', 0, .both)!.span == Span{0, 3, true}
	assert searched(r'^[\x{FFFE}-\x{10001}]$', '\U00010000', 0, .both)!.span == Span{0, 4, true}
}

fn test_capture_transaction_and_repeat_semantics() {
	mut p := compile('((?<a>a)?b)+(?<never>x){0}', test_opts, limits_untrusted_pattern())!
	defer { p.destroy() }
	assert p.num_captures() == 3
	assert p.named_group_count() == 2
	assert p.group_index('a')? == 2
	assert p.group_index('never')? == 3
	assert p.group_index('missing') == none
	mut w := new_workspace(&p, .full_captures, exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'abb'
	data := unsafe { text.str.vbytes(text.len) }
	sentinel := Span{21, 42, true}
	mut dst := []Span{len: 5, init: sentinel}
	defer { unsafe { dst.free() } }
	mut small := []Span{len: 3, init: sentinel}
	defer { unsafe { small.free() } }
	if _ := captures_into(&p, mut w, &ctx, data, 0, .none, mut small) {
		assert false
	} else {
		assert errors.code_of(err) == err_destination_too_small
		errors.destroy_error(err)
	}
	for s in small {
		assert s == sentinel
	}
	result := captures_into(&p, mut w, &ctx, data, 0, .both, mut dst)!
	assert result.span == Span{0, 3, true}
	assert dst[0] == result.span
	assert dst[1] == Span{2, 3, true}
	assert dst[2] == Span{0, 1, true}
	assert dst[3] == Span{}
	assert dst[4] == sentinel
	rebind_workspace(mut w, &p, .match_and_find, exec_limits_untrusted())!
	if _ := captures_into(&p, mut w, &ctx, data, 0, .none, mut dst) {
		assert false
	} else {
		assert errors.code_of(err) == err_destination_too_small
		errors.destroy_error(err)
	}
	assert dst[0] == result.span && dst[4] == sentinel
	rebind_workspace(mut w, &p, .full_captures, exec_limits_untrusted())!
	result2 := captures_into(&p, mut w, &ctx, data, 3, .none, mut dst)!
	assert result2.status == .no_match
	for i in 0 .. 4 {
		assert dst[i] == Span{}
	}
	assert dst[4] == sentinel
}

fn test_full_utf8_validation_and_cursor() {
	mut p := compile('a*', test_opts, limits_untrusted_pattern())!
	defer { p.destroy() }
	mut w := new_workspace(&p, .match_and_find, exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	bad := 'a\xed\xa0\x80'
	if _ := find(&p, mut w, &ctx, unsafe { bad.str.vbytes(bad.len) }, 0, .none) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_utf8
		errors.destroy_error(err)
	}
	text := 'aé'
	data := unsafe { text.str.vbytes(text.len) }
	if _ := find(&p, mut w, &ctx, data, 2, .none) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_input
		errors.destroy_error(err)
	}
	mut cur := new_cursor(&p, data, 0)!
	assert find_next(&p, mut w, &ctx, data, mut cur)!.span == Span{0, 1, true}
	assert find_next(&p, mut w, &ctx, data, mut cur)!.span == Span{3, 3, true}
	assert find_next(&p, mut w, &ctx, data, mut cur)!.status == .no_match
}

fn test_compile_limit_rollback_every_work_budget() {
	pattern := r'(?<name>[[:^space:]\x{100}-\x{2ff}]{1,3}?)(a?)*'
	base := limits_untrusted_pattern()
	mut successes := 0
	for k in 0 .. 4096 {
		code := compile_code(pattern, test_opts, CompileLimits{ ...base, max_compile_work: u64(k) })
		if k == 0 {
			assert code == err_invalid_limits
		} else if code == 0 {
			successes++
			break
		} else {
			assert code == err_compile_limit
		}
	}
	assert successes == 1
	assert compile_code('((a{100}){100}){100}', test_opts, base) == err_compile_limit
	assert compile_code('((abc){3}){4}', test_opts, CompileLimits{ ...base, max_nfa_states: 20 }) == err_compile_limit
	assert compile_code('((abc){3}){0}', test_opts, CompileLimits{ ...base, max_nfa_states: 3 }) == 0
	assert compile_code('((a))', test_opts, CompileLimits{ ...base, max_ast_depth: 1 }) == err_compile_limit
	assert compile_code('a*(?m)*', test_opts, CompileLimits{ ...base, max_ast_depth: 1 }) == err_compile_limit
	assert compile_code('abcd', test_opts, CompileLimits{ ...base, max_ast_depth: 1 }) == 0
	assert compile_code('((a))', test_opts, CompileLimits{ ...base, max_captures: 1 }) == err_compile_limit
	assert compile_code(pattern, test_opts, CompileLimits{ ...base, max_compile_bytes: 1 }) == err_compile_limit
	assert compile_code(pattern, test_opts, CompileLimits{ ...base, max_program_bytes: 1 }) == err_compile_limit
}
