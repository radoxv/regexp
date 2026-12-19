module main

import base.context
import base.errors
import encoding.hex
import json2
import os
import regexp

struct Request {
	pattern      string
	text         string
	domain       string
	policy       string
	start        int
	repeat_limit int
}

struct Response {
mut:
	ok       bool
	code     int
	captures []int
	both     []int
	anchored []int
	all      [][]int
}

fn flatten(spans []regexp.Span) []int {
	mut out := []int{cap: 2 * spans.len}
	for s in spans {
		out << s.start
		out << s.end
	}
	return out
}

fn compare(q Request) !Response {
	if q.domain !in ['A', 'B', 'C', 'B-neg', 'D-raw', 'D-strict']
		|| q.policy !in ['disabled', 'sensitive', 'insensitive'] || q.repeat_limit < 0 {
		return error('invalid oracle domain or policy')
	}
	pattern_bytes := hex.decode(q.pattern)!
	defer { unsafe { pattern_bytes.free() } }
	text := hex.decode(q.text)!
	defer { unsafe { text.free() } }
	pattern := if pattern_bytes.len == 0 {
		''
	} else {
		unsafe { tos(pattern_bytes.data, pattern_bytes.len) }
	}
	opts := regexp.CompileOptions{
		encoding:  if q.domain == 'C' || q.domain == 'D-raw' { .raw_bytes } else { .strict_utf8 }
		case_fold: match q.policy {
			'insensitive' { .ascii_insensitive }
			'sensitive' { .ascii_sensitive }
			else { .disabled }
		}
	}
	preset := regexp.limits_untrusted_pattern()
	limits := if q.repeat_limit > 0 {
		regexp.CompileLimits{ ...preset, max_repetition: q.repeat_limit }
	} else {
		preset
	}
	mut p := regexp.compile(pattern, opts, limits) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return Response{ code: code }
	}
	defer { p.destroy() }
	mut w := regexp.new_workspace(&p, .full_captures, regexp.exec_limits_untrusted())!
	defer { w.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	mut spans := []regexp.Span{len: p.num_captures() + 1}
	defer { unsafe { spans.free() } }
	mut result := Response{ ok: true }
	found := regexp.captures_into(&p, mut w, &ctx, text, q.start, .none, mut spans) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return Response{ ok: true, code: code }
	}
	if found.status.is_matched() {
		result.captures = flatten(spans)
	}
	plain := regexp.find(&p, mut w, &ctx, text, q.start, .none)!
	status := regexp.is_match(&p, mut w, &ctx, text, q.start, .none)!
	if plain.span != found.span || plain.status != found.status || status != found.status {
		return error('find, is_match and captures_into disagreed')
	}
	both := regexp.captures_into(&p, mut w, &ctx, text, q.start, .both, mut spans)!
	if both.status.is_matched() {
		result.both = flatten(spans)
	}
	anchored := regexp.captures_into(&p, mut w, &ctx, text, q.start, .start, mut spans)!
	if anchored.status.is_matched() {
		result.anchored = flatten(spans)
	}
	mut cursor := regexp.new_cursor(&p, text, 0)!
	result.all = [][]int{cap: text.len + 1}
	for {
		next := regexp.find_next(&p, mut w, &ctx, text, mut cursor)!
		if !next.status.is_matched() {
			break
		}
		result.all << [next.span.start, next.span.end]
	}
	return result
}

fn run() ! {
	for {
		line := os.get_raw_line()
		if line.len == 0 {
			break
		}
		defer { unsafe { line.free() } }
		q := json2.decode[Request](line)!
		defer {
			unsafe {
				q.pattern.free()
				q.text.free()
				q.domain.free()
				q.policy.free()
			}
		}
		result := compare(q)!
		defer {
			unsafe {
				result.captures.free()
				result.both.free()
				result.anchored.free()
				for pair in result.all {
					pair.free()
				}
				result.all.free()
			}
		}
		encoded := json2.encode(result)
		println(encoded)
		unsafe { encoded.free() }
	}
}

fn main() {
	run() or {
		eprintln(err.msg())
		errors.destroy_error(err)
		exit(1)
	}
}
