module regexp

struct Scalar {
	value int
	width int
}

fn continuation(b u8) bool {
	return b & 0xc0 == 0x80
}

fn decode_utf8(data []u8, pos int) Scalar {
	b := data[pos]
	if b < 0x80 {
		return Scalar{int(b), 1}
	}
	mut width := 0
	mut value := 0
	match true {
		b >= 0xc2 && b <= 0xdf { width, value = 2, int(b & 0x1f) }
		b >= 0xe0 && b <= 0xef { width, value = 3, int(b & 0x0f) }
		b >= 0xf0 && b <= 0xf4 { width, value = 4, int(b & 7) }
		else { return Scalar{} }
	}
	if data.len - pos < width {
		return Scalar{}
	}
	second := data[pos + 1]
	if (b == 0xe0 && second < 0xa0) || (b == 0xed && second > 0x9f)
		|| (b == 0xf0 && second < 0x90) || (b == 0xf4 && second > 0x8f) {
		return Scalar{}
	}
	for i in 1 .. width {
		next := data[pos + i]
		if !continuation(next) {
			return Scalar{}
		}
		value = value * 64 + int(next & 0x3f)
	}
	return Scalar{value, width}
}
