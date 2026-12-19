module regexp

struct ByteBlock {
	low  [4]u8
	high [4]u8
	size int
	end  int
}

fn encoded_scalar(value int, size int) [4]u8 {
	mut out := [4]u8{}
	mut rest := value
	for i := size - 1; i > 0; i-- {
		out[i] = u8(0x80 | (rest & 63))
		rest >>= 6
	}
	out[0] = u8(rest | match size {
		2 { 0xc0 }
		3 { 0xe0 }
		4 { 0xf0 }
		else { 0 }
	})
	return out
}

// Take the largest aligned lexicographic block at lo, within one UTF-8
// width and one side of the surrogate gap. One block is a chain of ranges.
fn first_block(lo int, hi int, mode EncodingMode) ByteBlock {
	if mode == .raw_bytes || lo < 0x80 {
		end := if mode == .strict_utf8 && hi > 0x7f { 0x7f } else { hi }
		return ByteBlock{[u8(lo), 0, 0, 0]!, [u8(end), 0, 0, 0]!, 1, end}
	}
	size, ceiling := if lo < 0x800 {
		2, 0x7ff
	} else if lo < 0xd800 {
		3, 0xd7ff
	} else if lo < 0x10000 {
		3, 0xffff
	} else {
		4, 0x10ffff
	}
	last := if hi < ceiling { hi } else { ceiling }
	mut scale := 1
	for _ in 1 .. size {
		bigger := scale * 64
		if lo % bigger != 0 || bigger > last - lo + 1 {
			break
		}
		scale = bigger
	}
	digits := (last - lo + 1) / scale
	room := 64 - ((lo / scale) & 63)
	count := if digits < room { digits } else { room }
	end := lo + count * scale - 1
	return ByteBlock{encoded_scalar(lo, size), encoded_scalar(end, size), size, end}
}

fn next_scalar(value int, mode EncodingMode) int {
	if mode == .strict_utf8 && value >= 0xd800 && value <= 0xdfff {
		return 0xe000
	}
	return value
}
