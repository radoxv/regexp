module regexp

import base.errors
import memory
import sync.stdatomic

pub const version = '0.1.0'
pub const err_invalid_syntax = 274001
pub const err_unsupported_syntax = 274002
pub const err_invalid_limits = 274003
pub const err_invalid_policy = 274004
pub const err_compile_limit = 274005
pub const err_exec_limit = 274006
pub const err_invalid_utf8 = 274007
pub const err_invalid_input = 274008
pub const err_uninitialized = 274009
pub const err_workspace_mismatch = 274010
pub const err_canceled = 274011
pub const err_deadline_exceeded = 274012
pub const err_allocation_failed = 274013
pub const err_workspace_limit = 274014
pub const err_destination_too_small = 274015

pub enum EncodingMode as u8 {
	unset
	strict_utf8
	raw_bytes
}

pub enum CaseFoldPolicy as u8 {
	unset
	disabled
	ascii_sensitive
	ascii_insensitive
}

pub enum Anchor as u8 {
	unset
	none
	start
	both
}

pub enum WorkspaceMode as u8 {
	unset
	match_and_find
	full_captures
}

pub enum MatchStatus as u8 {
	no_match
	matched
}

// is_matched reports whether this ordinary match outcome is a hit.
pub fn (s MatchStatus) is_matched() bool {
	return s == .matched
}

pub struct Span {
pub:
	start   int = -1
	end     int = -1
	matched bool
}

pub struct MatchResult {
pub:
	status     MatchStatus
	span       Span
	steps_used u64
}

pub struct CompileOptions {
pub:
	encoding  EncodingMode
	case_fold CaseFoldPolicy
	multiline bool
	dot_all   bool
}

pub struct CompileLimits {
pub:
	max_pattern_bytes int
	max_ast_depth     int
	max_compile_work  u64
	max_compile_bytes u64
	max_nfa_states    int
	max_repetition    int
	max_captures      int
	max_program_bytes u64
}

pub struct ExecLimits {
pub:
	max_input_bytes       int
	max_work_steps        u64
	max_workspace_bytes   u64
	cancel_check_interval u32
}

// limits_untrusted_pattern returns the preset for externally supplied patterns.
pub fn limits_untrusted_pattern() CompileLimits {
	return CompileLimits{4096, 64, 500_000, 4 << 20, 8192, 1000, 64, 1 << 20}
}

// limits_trusted_pattern returns the larger preset for trusted patterns.
pub fn limits_trusted_pattern() CompileLimits {
	return CompileLimits{65536, 1024, 20_000_000, 64 << 20, 262144, 1000, 1024, 32 << 20}
}

// exec_limits_untrusted returns the preset for externally supplied input.
pub fn exec_limits_untrusted() ExecLimits {
	return ExecLimits{1 << 20, 10_000_000, 16 << 20, 256}
}

// exec_limits_trusted returns the larger preset for trusted input.
pub fn exec_limits_trusted() ExecLimits {
	return ExecLimits{64 << 20, 1_000_000_000, 256 << 20, 1024}
}

struct GroupName {
	group  int
	offset int
	len    int
}

struct ProgramState {
mut:
	id                    u64
	entry                 int
	captures              int
	opts                  CompileOptions
	code                  memory.Buffer[Inst]
	names                 memory.Buffer[GroupName]
	name_bytes            memory.Buffer[u8]
	nfa                   &Inst = unsafe { nil }
	start_bytes           [4]u64
	single_start_byte     int = -1
	can_match_empty       bool
	has_start_assertion   bool
	failed_start_steps    u64
	capture_restore_steps u64
}

// Program is an immutable, single-owner handle. Do not copy ownership.
pub struct Program {
mut:
	state &ProgramState = unsafe { nil }
}

// is_valid reports whether this owner holds a compiled program.
pub fn (p &Program) is_valid() bool {
	return p.state != unsafe { nil }
}

// num_captures returns the number of user groups, excluding group 0.
pub fn (p &Program) num_captures() int {
	return if p.is_valid() { p.state.captures } else { 0 }
}

// named_group_count returns the number of capture groups with names.
pub fn (p &Program) named_group_count() int {
	return if p.is_valid() { p.state.names.len() } else { 0 }
}

// group_index looks up a capture name exactly, without folding.
pub fn (p &Program) group_index(name string) ?int {
	if !p.is_valid() || p.state.names.len() == 0 {
		return none
	}
	names := p.state.names.as_view() or { panic('invalid internal group table') }
	bytes := p.state.name_bytes.as_view() or { panic('invalid internal name pool') }
	items := unsafe { &GroupName(names.raw_ptr()) }
	text := unsafe { &u8(bytes.raw_ptr()) }
	for i in 0 .. names.len() {
		item := unsafe { items[i] }
		if item.len != name.len {
			continue
		}
		mut j := 0
		for j < name.len && name[j] == unsafe { text[item.offset + j] } {
			j++
		}
		if j == name.len {
			return item.group
		}
	}
	return none
}

// encoding returns the program's input encoding policy.
pub fn (p &Program) encoding() EncodingMode {
	return if p.is_valid() { p.state.opts.encoding } else { .unset }
}

// case_fold returns the initial folding policy, before inline flags.
pub fn (p &Program) case_fold() CaseFoldPolicy {
	return if p.is_valid() { p.state.opts.case_fold } else { .unset }
}

// destroy invalidates the owner. All readers must have joined.
pub fn (mut p Program) destroy() {
	if p.state != unsafe { nil } {
		destroy_program_state(mut p.state)
		p.state = unsafe { nil }
	}
}

fn destroy_program_state(mut s ProgramState) {
	s.code.destroy()
	s.names.destroy()
	s.name_bytes.destroy()
	unsafe { free(s) }
}

struct ProgramIdCounter {
mut:
	next u64 = 1
}

const program_id_counter = ProgramIdCounter{}
const cursor_id_counter = ProgramIdCounter{}

fn issue_id(ptr &u64) u64 {
	for {
		old := stdatomic.load_u64(ptr)
		if old == max_u64 {
			return 0
		}
		if stdatomic.compare_and_swap_u64(ptr, old, old + 1) {
			return old
		}
	}
	return 0
}

fn issue_program_id() !u64 {
	id := issue_id(unsafe { &u64(&program_id_counter.next) })
	if id == 0 {
		return rx_error(err_compile_limit)
	}
	return id
}

fn rx_error(code int) IError {
	return match code {
		err_invalid_syntax { errors.new_literal(code, .invalid_input, 'invalid regexp syntax') }
		err_unsupported_syntax {
			errors.new_literal(code, .unsupported, 'unsupported regexp syntax')
		}
		err_invalid_limits { errors.new_literal(code, .invalid_input, 'invalid regexp limits') }
		err_invalid_policy { errors.new_literal(code, .invalid_input, 'invalid regexp policy') }
		err_compile_limit {
			errors.new_literal(code, .limit_exceeded, 'regexp compilation limit exceeded')
		}
		err_exec_limit {
			errors.new_literal(code, .limit_exceeded, 'regexp execution limit exceeded')
		}
		err_invalid_utf8 { errors.new_literal(code, .invalid_input, 'malformed UTF-8') }
		err_invalid_input {
			errors.new_literal(code, .invalid_input, 'invalid regexp input, offset, or cursor')
		}
		err_uninitialized {
			errors.new_literal(code, .invalid_input, 'uninitialized regexp handle or context')
		}
		err_workspace_mismatch {
			errors.new_literal(code, .invalid_input, 'workspace does not support this program or operation')
		}
		err_canceled { errors.new_literal(code, .canceled, 'regexp execution canceled') }
		err_deadline_exceeded { errors.new_literal(code, .timeout, 'regexp deadline exceeded') }
		err_allocation_failed {
			errors.new_literal(code, .unavailable, 'regexp backing allocation failed')
		}
		err_workspace_limit {
			errors.new_literal(code, .limit_exceeded, 'regexp workspace limit exceeded')
		}
		err_destination_too_small {
			errors.new_literal(code, .invalid_input, 'capture operation requires full workspace and a complete destination')
		}
		else { panic('unknown regexp error code') }
	}
}

fn allocate_buffer[T](count int) !memory.Buffer[T] {
	return memory.buffer[T](count) or {
		errors.destroy_error(err)
		return rx_error(err_allocation_failed)
	}
}
