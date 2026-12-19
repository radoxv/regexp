module main

import base.context
import base.errors
import regexp

fn run() ! {
	mut program := regexp.compile('(?P<key>[a-z]+)=[0-9]+', regexp.CompileOptions{
		encoding:  .strict_utf8
		case_fold: .disabled
	}, regexp.limits_untrusted_pattern())!
	defer { program.destroy() }
	mut workspace := regexp.new_match_workspace(&program, .full_captures, regexp.exec_limits_untrusted())!
	defer { workspace.destroy() }
	mut ctx := context.background()
	defer { ctx.destroy() }
	text := 'temperature=21'
	bytes := unsafe { text.str.vbytes(text.len) }
	mut spans := []regexp.Span{len: 2}
	defer { unsafe { spans.free() } }
	result := regexp.captures_into(&program, mut workspace, &ctx, bytes, 0, .none, mut spans)!
	assert result.status.is_matched()
	assert spans[1].end == 11
	println('matched temperature')
}

fn main() {
	run() or {
		eprintln(err.msg())
		errors.destroy_error(err)
		exit(1)
	}
}
