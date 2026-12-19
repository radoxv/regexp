module regexp

import memory.arena

struct Flags {
mut:
	fold     bool
	multi    bool
	dot_all  bool
	ungreedy bool
}

struct ParseFrame {
mut:
	cat        int = -1
	alt        int = -1
	last       int = -1
	quantified bool
	can_repeat bool
	capture    int
	flags      Flags
}

struct ParsedName {
	group int
	start int
	len   int
}

struct Parser {
	opts    CompileOptions
	limits  CompileLimits
	pattern []u8
mut:
	nodes      &Hir        = unsafe { nil }
	frames     &ParseFrame = unsafe { nil }
	names      &ParsedName = unsafe { nil }
	scratch    arena.Arena
	work       CompileBudget
	pos        int
	depth      int
	node_count int
	name_count int
	name_bytes int
	captures   int
	posix_end  int = -1
}

fn (mut p Parser) node(n Hir) !int {
	if n.depth > p.limits.max_ast_depth {
		return rx_error(err_compile_limit)
	}
	p.work.spend(1)!
	i := p.node_count
	unsafe { p.nodes[i] = n }
	p.node_count++
	return i
}

fn (p &Parser) get(i int) Hir {
	return unsafe { p.nodes[i] }
}

fn (mut p Parser) join(op HirOp, a int, b int) !int {
	if a < 0 {
		return b
	}
	if b < 0 {
		return a
	}
	na, nb := p.get(a), p.get(b)
	// Count the logical n-ary operator once, not its binary storage spine.
	da := if na.op == op { na.depth } else { na.depth + 1 }
	db := if nb.op == op { nb.depth } else { nb.depth + 1 }
	return p.node(Hir{
		op:       op
		left:     a
		right:    b
		factor:   if na.factor > nb.factor { na.factor } else { nb.factor }
		depth:    if da > db { da } else { db }
		nullable: if op == .concat {
			p.get(a).nullable && p.get(b).nullable
		} else {
			p.get(a).nullable || p.get(b).nullable
		}
	})
}

fn (mut p Parser) flush(mut f ParseFrame) ! {
	f.cat = p.join(.concat, f.cat, f.last)!
	f.last = -1
	f.quantified = false
	f.can_repeat = false
}

fn (mut p Parser) end_branch(mut f ParseFrame) ! {
	p.flush(mut f)!
	if f.cat < 0 {
		f.cat = p.node(Hir{ op: .empty, nullable: true })!
	}
	f.alt = p.join(.alternate, f.alt, f.cat)!
	f.cat = -1
}

fn (p &Parser) peek() int {
	return p.at(p.pos)
}

fn (p &Parser) at(pos int) int {
	return if pos < p.pattern.len { int(p.pattern[pos]) } else { -1 }
}

fn (p &Parser) ceiling() int {
	return if p.opts.encoding == .raw_bytes { 255 } else { 0x10ffff }
}

fn digit(c int) bool {
	return c >= `0` && c <= `9`
}

fn ascii_letter(c int) bool {
	return (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`)
}

fn word_byte(c int) bool {
	return ascii_letter(c) || digit(c) || c == `_`
}

fn hex_digit(c int) int {
	if digit(c) {
		return c - `0`
	}
	if c >= `a` && c <= `f` {
		return c - `a` + 10
	}
	if c >= `A` && c <= `F` {
		return c - `A` + 10
	}
	return -1
}

fn (mut p Parser) scalar() !int {
	c := p.peek()
	if c < 0 {
		return rx_error(err_invalid_syntax)
	}
	if c < 128 {
		p.pos++
		return c
	}
	if p.opts.encoding == .raw_bytes {
		return rx_error(err_invalid_syntax)
	}
	r := decode_utf8(p.pattern, p.pos)
	if r.width == 0 {
		return rx_error(err_invalid_utf8)
	}
	p.pos += r.width
	return r.value
}

struct ClassItem {
	value  int
	ranges string
	negate bool
}

fn (mut p Parser) escape() !ClassItem {
	c := p.peek()
	if c < 0 {
		return rx_error(err_invalid_syntax)
	}
	p.pos++
	match c {
		`d`, `D` { return ClassItem{ ranges: '09', negate: c == `D` } }
		`s`, `S` { return ClassItem{ ranges: '\t\n\f\r  ', negate: c == `S` } }
		`w`, `W` { return ClassItem{ ranges: '09AZ__az', negate: c == `W` } }
		`a` { return ClassItem{ value: 7 } }
		`f` { return ClassItem{ value: 12 } }
		`n` { return ClassItem{ value: 10 } }
		`r` { return ClassItem{ value: 13 } }
		`t` { return ClassItem{ value: 9 } }
		`v` { return ClassItem{ value: 11 } }
		`x` {
			mut value := 0
			if p.peek() == `{` {
				p.pos++
				begin := p.pos
				for p.peek() != `}` {
					n := hex_digit(p.peek())
					if n < 0 || value > (p.ceiling() - n) / 16 {
						return rx_error(err_invalid_syntax)
					}
					p.pos++
					value = value * 16 + n
				}
				if p.pos == begin {
					return rx_error(err_invalid_syntax)
				}
				p.pos++
			} else {
				a, b := hex_digit(p.peek()), hex_digit(p.at(p.pos + 1))
				if a < 0 || b < 0 {
					return rx_error(err_invalid_syntax)
				}
				p.pos += 2
				value = a * 16 + b
			}
			if value >= 0xd800 && value <= 0xdfff {
				return rx_error(err_invalid_syntax)
			}
			return ClassItem{ value: value }
		}
		else {
			if digit(c) || ascii_letter(c) {
				return rx_error(err_unsupported_syntax)
			}
			if c >= 128 {
				return rx_error(err_invalid_syntax)
			}
			return ClassItem{ value: c }
		}
	}
}

fn posix_intervals(name []u8, first int, last int) string {
	// Compare borrowed names; slicing a string would allocate under -gc none.
	keys := ['alnum', 'alpha', 'ascii', 'blank', 'cntrl', 'digit', 'graph', 'lower', 'print', 'punct',
		'space', 'upper', 'word', 'xdigit']!
	values := ['09AZaz', 'AZaz', '\x00\x7f', '\t\t  ', '\x00\x1f\x7f\x7f', '09', '!~', 'az', ' ~',
		'!/:@[`{~', '\t\r  ', 'AZ', '09AZ__az', '09AFaf']!
	for i in 0 .. keys.len {
		if bytes_equal(name, first, last, keys[i]) {
			return values[i]
		}
	}
	return ''
}

fn bytes_equal(data []u8, first int, last int, text string) bool {
	if last - first != text.len {
		return false
	}
	for i in 0 .. text.len {
		if data[first + i] != text[i] {
			return false
		}
	}
	return true
}

fn (mut p Parser) class_item() !ClassItem {
	if p.peek() == `\\` {
		p.pos++
		return p.escape()
	}
	if p.peek() == `[` && p.at(p.pos + 1) == `:` {
		if p.posix_end <= p.pos {
			p.posix_end = p.pos + 2
			for p.posix_end < p.pattern.len
				&& (p.at(p.posix_end) != `:` || p.at(p.posix_end + 1) != `]`) {
				p.work.spend(1)!
				p.posix_end++
			}
		}
		if p.posix_end >= p.pattern.len {
			return ClassItem{ value: p.scalar()! }
		}
		p.pos += 2
		negate := p.peek() == `^`
		if negate {
			p.pos++
		}
		ranges := posix_intervals(p.pattern, p.pos, p.posix_end)
		if ranges.len == 0 {
			return rx_error(err_invalid_syntax)
		}
		p.pos = p.posix_end + 2
		return ClassItem{ ranges: ranges, negate: negate }
	}
	return ClassItem{ value: p.scalar()! }
}

fn (mut p Parser) range_endpoint() !int {
	if p.peek() == `\\` {
		p.pos++
		item := p.escape()!
		if item.ranges.len != 0 {
			return rx_error(err_invalid_syntax)
		}
		return item.value
	}
	return p.scalar()
}

fn (mut p Parser) item_ranges(head &RuneRange, item ClassItem, fold bool) !&RuneRange {
	if item.ranges.len == 0 {
		return folded_range(head, item.value, item.value, fold, mut p)
	}
	mut out := if item.negate { &RuneRange(unsafe { nil }) } else { head }
	for i := 0; i < item.ranges.len; i += 2 {
		out = folded_range(out, int(item.ranges[i]), int(item.ranges[i + 1]), fold, mut p)!
	}
	if !item.negate {
		return out
	}
	mut at := complement(out, p.ceiling(), mut p)!
	out = head
	for at != unsafe { nil } {
		out = insert_range(out, at.lo, at.hi, mut p)!
		at = at.next
	}
	return out
}

fn (mut p Parser) char_class(fold bool) !int {
	mut ranges := &RuneRange(unsafe { nil })
	negate := p.peek() == `^`
	if negate {
		p.pos++
	}
	mut first := true
	for first || p.peek() != `]` {
		first = false
		item := p.class_item()!
		if item.ranges.len == 0 && p.peek() == `-` && p.at(p.pos + 1) != `]` {
			p.pos++
			end := p.range_endpoint()!
			if end < item.value {
				return rx_error(err_invalid_syntax)
			}
			ranges = folded_range(ranges, item.value, end, fold, mut p)!
		} else {
			ranges = p.item_ranges(ranges, item, fold)!
		}
	}
	p.pos++
	if negate {
		ranges = complement(ranges, p.ceiling(), mut p)!
	}
	return p.node(Hir{ op: .class, ranges: ranges })
}

fn (mut p Parser) read_name(group int) ! {
	first := p.pos
	for word_byte(p.peek()) {
		p.pos++
	}
	len := p.pos - first
	if len == 0 || p.peek() != `>` {
		return rx_error(err_invalid_syntax)
	}
	for i in 0 .. p.name_count {
		p.work.spend(1)!
		item := unsafe { p.names[i] }
		if item.len != len {
			continue
		}
		p.work.spend(u64(len))!
		mut same := true
		for j in 0 .. len {
			if p.pattern[first + j] != p.pattern[item.start + j] {
				same = false
				break
			}
		}
		if same {
			return rx_error(err_invalid_syntax)
		}
	}
	unsafe { p.names[p.name_count] = ParsedName{group, first, len} }
	p.name_count++
	p.name_bytes += len
	p.pos++
}

fn (mut p Parser) capture_number() !int {
	if p.captures == p.limits.max_captures {
		return rx_error(err_compile_limit)
	}
	p.captures++
	return p.captures
}

fn (mut p Parser) open_group(mut parent ParseFrame) !ParseFrame {
	mut f := ParseFrame{ flags: parent.flags }
	if p.peek() != `?` {
		f.capture = p.capture_number()!
		return f
	}
	p.pos++
	if p.peek() == `<` || (p.peek() == `P` && p.at(p.pos + 1) == `<`) {
		p.pos += if p.peek() == `P` { 2 } else { 1 }
		if p.peek() in [`=`, `!`] {
			return rx_error(err_unsupported_syntax)
		}
		f.capture = p.capture_number()!
		p.read_name(f.capture)!
		return f
	}
	mut on := true
	mut got_flag := false
	mut require_flag := false
	for {
		c := p.peek()
		match c {
			`i` {
				if p.opts.case_fold == .disabled {
					return rx_error(err_unsupported_syntax)
				}
				f.flags.fold = on
			}
			`m` { f.flags.multi = on }
			`s` { f.flags.dot_all = on }
			`U` { f.flags.ungreedy = on }
			`-` {
				if !on {
					return rx_error(err_invalid_syntax)
				}
				on = false
				require_flag = true
				p.pos++
				continue
			}
			`:` {
				if require_flag {
					return rx_error(err_invalid_syntax)
				}
				p.pos++
				return f
			}
			`)` {
				if !got_flag || require_flag {
					return rx_error(err_invalid_syntax)
				}
				p.pos++
				parent.flags = f.flags
				f.capture = -1
				return f
			}
			-1 { return rx_error(err_invalid_syntax) }
			else { return rx_error(err_unsupported_syntax) }
		}
		got_flag = true
		require_flag = false
		p.pos++
	}
	return rx_error(err_invalid_syntax)
}

struct RepeatSpec {
	lo  int
	hi  int
	end int
}

const profile_repeat_max = 1000

fn (p &Parser) digits_end(first int) int {
	mut last := first
	for digit(p.at(last)) {
		last++
	}
	return last
}

fn (mut p Parser) decimal_at(first int, last int) !int {
	mut n := 0
	for i in first .. last {
		d := p.at(i) - `0`
		if n > max_int / 10 || n * 10 > max_int - d {
			return rx_error(err_compile_limit)
		}
		n = n * 10 + d
	}
	return n
}

fn (mut p Parser) repeat_spec() !RepeatSpec {
	start := p.pos
	match p.peek() {
		`*` { return RepeatSpec{0, -1, start + 1} }
		`+` { return RepeatSpec{1, -1, start + 1} }
		`?` { return RepeatSpec{0, 1, start + 1} }
		`{` {
			first := start + 1
			if p.at(first) == `,` {
				end := p.digits_end(first + 1)
				if end > first + 1 && p.at(end) == `}` {
					return rx_error(err_invalid_syntax)
				}
				return RepeatSpec{}
			}
			mut at := p.digits_end(first)
			if at == first || (at - first > 1 && p.at(first) == `0`) {
				return RepeatSpec{}
			}
			first_end := at
			if p.at(at) == `,` {
				second := at + 1
				at = p.digits_end(second)
				if at - second > 1 && p.at(second) == `0` {
					return RepeatSpec{}
				}
			}
			if p.at(at) != `}` {
				return RepeatSpec{}
			}
			lo := p.decimal_at(start + 1, first_end)!
			hi := if at == first_end {
				lo
			} else if at == first_end + 1 {
				-1
			} else {
				p.decimal_at(first_end + 1, at)!
			}
			if hi >= 0 && hi < lo {
				return rx_error(err_invalid_syntax)
			}
			if lo > p.limits.max_repetition || hi > p.limits.max_repetition
				|| lo > profile_repeat_max || hi > profile_repeat_max {
				return rx_error(err_compile_limit)
			}
			return RepeatSpec{lo, hi, at + 1}
		}
		else { return RepeatSpec{} }
	}
}

fn (mut p Parser) atom(flags Flags) !int {
	c := p.peek()
	match c {
		`[` {
			p.pos++
			return p.char_class(flags.fold)
		}
		`.` {
			p.pos++
			mut ranges := &RuneRange(unsafe { nil })
			if flags.dot_all {
				ranges = insert_range(ranges, 0, p.ceiling(), mut p)!
			} else {
				ranges = insert_range(ranges, 0, 9, mut p)!
				ranges = insert_range(ranges, 11, p.ceiling(), mut p)!
			}
			return p.node(Hir{ op: .class, ranges: ranges })
		}
		`^`, `$` {
			p.pos++
			check := if c == `^` {
				if flags.multi { Assertion.line_start } else { Assertion.text_start }
			} else {
				if flags.multi { Assertion.line_end } else { Assertion.text_end }
			}
			return p.node(Hir{ op: .assertion, check: check, nullable: true })
		}
		`\\` {
			p.pos++
			next := p.peek()
			if next in [`A`, `z`, `b`, `B`] {
				p.pos++
				check := match next {
					`A` { Assertion.text_start }
					`z` { Assertion.text_end }
					`b` { Assertion.word }
					else { Assertion.not_word }
				}
				return p.node(Hir{ op: .assertion, check: check, nullable: true })
			}
			item := p.escape()!
			r := p.item_ranges(unsafe { nil }, item, flags.fold)!
			return p.node(Hir{ op: .class, ranges: r })
		}
		else {
			value := p.scalar()!
			r := folded_range(unsafe { nil }, value, value, flags.fold, mut p)!
			return p.node(Hir{ op: .class, ranges: r })
		}
	}
}

fn (mut p Parser) parse() !int {
	unsafe {
		p.frames[0] = ParseFrame{
			flags: Flags{p.opts.case_fold == .ascii_insensitive, p.opts.multiline, p.opts.dot_all, false}
		}
	}
	for p.pos < p.pattern.len {
		mut f := unsafe { p.frames + p.depth }
		c := p.peek()
		match c {
			`|` {
				p.pos++
				p.end_branch(mut f)!
			}
			`(` {
				p.pos++
				next := p.open_group(mut f)!
				if next.capture == -1 {
					f.quantified = false
					continue
				}
				if p.depth == p.limits.max_ast_depth {
					return rx_error(err_compile_limit)
				}
				p.flush(mut f)!
				p.depth++
				unsafe { p.frames[p.depth] = next }
			}
			`)` {
				if p.depth == 0 {
					return rx_error(err_invalid_syntax)
				}
				p.pos++
				p.end_branch(mut f)!
				n := if f.capture > 0 {
					group := p.get(f.alt)
					p.node(Hir{
						op:       .capture
						left:     f.alt
						lo:       f.capture
						nullable: group.nullable
						factor:   group.factor
						depth:    group.depth + 1
					})!
				} else {
					f.alt
				}
				p.depth--
				mut parent := unsafe { p.frames + p.depth }
				parent.last = n
				parent.can_repeat = true
			}
			else {
				spec := p.repeat_spec()!
				if spec.end != 0 {
					if f.quantified {
						return rx_error(err_invalid_syntax)
					}
					if !f.can_repeat {
						return rx_error(err_invalid_syntax)
					}
					p.pos = spec.end
					lazy := p.peek() == `?`
					if lazy {
						p.pos++
					}
					if p.peek() == `+` {
						return rx_error(err_unsupported_syntax)
					}
					repeat := if spec.hi < 0 { spec.lo } else { spec.hi }
					body := p.get(f.last)
					base := body.factor
					if repeat > profile_repeat_max / base {
						return rx_error(err_compile_limit)
					}
					factor := if repeat > 1 {
						base * repeat
					} else if spec.hi == 0 {
						1
					} else {
						base
					}
					f.last = p.node(Hir{
						op:       .repeat
						left:     f.last
						lo:       spec.lo
						hi:       spec.hi
						greedy:   lazy == f.flags.ungreedy
						nullable: spec.lo == 0 || body.nullable
						factor:   factor
						depth:    body.depth + 1
					})!
					f.quantified = true
				} else {
					p.flush(mut f)!
					f.last = p.atom(f.flags)!
					f.can_repeat = p.get(f.last).op != .assertion
				}
			}
		}
	}
	if p.depth != 0 {
		return rx_error(err_invalid_syntax)
	}
	mut root := p.frames
	p.end_branch(mut root)!
	return root.alt
}
