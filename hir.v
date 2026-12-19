module regexp

import base.errors
import memory
import memory.arena

enum HirOp {
	empty
	class
	assertion
	capture
	concat
	alternate
	repeat
}

enum Assertion {
	text_start
	text_end
	line_start
	line_end
	word
	not_word
}

struct RuneRange {
mut:
	lo   int
	hi   int
	next &RuneRange = unsafe { nil }
}

struct Hir {
mut:
	op       HirOp
	left     int
	right    int
	lo       int
	hi       int
	greedy   bool
	nullable bool
	check    Assertion
	ranges   &RuneRange = unsafe { nil }
	cost     int
	factor   int = 1
	depth    int
}

struct CompileBudget {
	limit u64
mut:
	used u64
}

fn (mut b CompileBudget) spend(n u64) ! {
	if n > b.limit - b.used {
		return rx_error(err_compile_limit)
	}
	b.used += n
}

fn temporary_items[T](mut scratch arena.Arena, count int) !&T {
	mut view := scratch.alloc_slice[T](count, memory.align_of[T]()) or {
		errors.destroy_error(err)
		return rx_error(err_compile_limit)
	}
	return unsafe { &T(view.raw_mut_ptr()) }
}

// Insert into a sorted union; detached intervals are reclaimed with the arena.
fn insert_range(head &RuneRange, lo int, hi int, mut p Parser) !&RuneRange {
	mut prev := &RuneRange(unsafe { nil })
	mut at := unsafe { &RuneRange(voidptr(head)) }
	for at != unsafe { nil } && at.hi + 1 < lo {
		p.work.spend(1)!
		prev = at
		at = at.next
	}
	if at != unsafe { nil } && at.lo <= hi + 1 {
		at.lo = if lo < at.lo { lo } else { at.lo }
		at.hi = if hi > at.hi { hi } else { at.hi }
		for at.next != unsafe { nil } && at.next.lo <= at.hi + 1 {
			p.work.spend(1)!
			if at.next.hi > at.hi {
				at.hi = at.next.hi
			}
			at.next = at.next.next
		}
		return head
	}
	p.work.spend(1)!
	mut item := temporary_items[RuneRange](mut p.scratch, 1)!
	unsafe { *item = RuneRange{lo, hi, at} }
	if prev == unsafe { nil } {
		return item
	}
	prev.next = item
	return head
}

fn folded_range(head &RuneRange, lo int, hi int, fold bool, mut p Parser) !&RuneRange {
	mut out := insert_range(head, lo, hi, mut p)!
	if fold {
		if lo <= `Z` && hi >= `A` {
			a := if lo < `A` { int(`A`) } else { lo }
			z := if hi > `Z` { int(`Z`) } else { hi }
			out = insert_range(out, a + 32, z + 32, mut p)!
		}
		if lo <= `z` && hi >= `a` {
			a := if lo < `a` { int(`a`) } else { lo }
			z := if hi > `z` { int(`z`) } else { hi }
			out = insert_range(out, a - 32, z - 32, mut p)!
		}
	}
	return out
}

fn complement(head &RuneRange, ceiling int, mut p Parser) !&RuneRange {
	mut out := &RuneRange(unsafe { nil })
	mut at := unsafe { &RuneRange(voidptr(head)) }
	mut lo := 0
	for at != unsafe { nil } {
		if lo < at.lo {
			out = insert_range(out, lo, at.lo - 1, mut p)!
		}
		lo = at.hi + 1
		at = at.next
	}
	if lo <= ceiling {
		out = insert_range(out, lo, ceiling, mut p)!
	}
	return out
}
