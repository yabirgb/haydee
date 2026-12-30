package haydee_common

import "base:intrinsics"

// Checked integer addition returning (a + b, ok) where ok is false on overflow.
@(require_results)
checked_add :: #force_inline proc "contextless" (a, b: $T) -> (res: T, ok: bool) where intrinsics.type_is_integer(T) {
	val, overflow := intrinsics.overflow_add(a, b)
	return val, !overflow
}

// Checked integer subtraction returning (a - b, ok) where ok is false on overflow/underflow.
@(require_results)
checked_sub :: #force_inline proc "contextless" (a, b: $T) -> (res: T, ok: bool) where intrinsics.type_is_integer(T) {
	val, overflow := intrinsics.overflow_sub(a, b)
	return val, !overflow
}

// Checked integer multiplication returning (a * b, ok) where ok is false on overflow.
@(require_results)
checked_mul :: #force_inline proc "contextless" (a, b: $T) -> (res: T, ok: bool) where intrinsics.type_is_integer(T) {
	val, overflow := intrinsics.overflow_mul(a, b)
	return val, !overflow
}

// Checked integer division returning (a / b, ok), guarding against division by zero and min(T) / -1.
@(require_results)
checked_div :: #force_inline proc "contextless" (a, b: $T) -> (res: T, ok: bool) where intrinsics.type_is_integer(T) {
	if b == 0 {
		return 0, false
	}
	when !intrinsics.type_is_unsigned(T) {
		if a == min(T) && b == -1 {
			return 0, false
		}
	}
	return a / b, true
}

// Checked narrowing/sign-changing integer conversion returning (To(val), ok).
@(require_results)
checked_cast :: #force_inline proc "contextless" ($To: typeid, val: $From) -> (res: To, ok: bool)
where intrinsics.type_is_integer(To), intrinsics.type_is_integer(From) {
	when To == From {
		return val, true
	} else when !intrinsics.type_is_unsigned(From) && intrinsics.type_is_unsigned(To) {
		if val < 0 {
			return 0, false
		}
		when size_of(From) <= size_of(u64) && size_of(To) <= size_of(u64) {
			uval := u64(val)
			if uval > u64(max(To)) {
				return 0, false
			}
			return To(uval), true
		} else {
			uval := u128(val)
			if uval > u128(max(To)) {
				return 0, false
			}
			return To(uval), true
		}
	} else when intrinsics.type_is_unsigned(From) && !intrinsics.type_is_unsigned(To) {
		when size_of(From) <= size_of(u64) && size_of(To) <= size_of(i64) {
			if u64(val) > u64(max(To)) {
				return 0, false
			}
			return To(val), true
		} else {
			if u128(val) > u128(max(To)) {
				return 0, false
			}
			return To(val), true
		}
	} else when !intrinsics.type_is_unsigned(From) && !intrinsics.type_is_unsigned(To) {
		when size_of(From) <= size_of(To) {
			return To(val), true
		} else {
			if val < From(min(To)) || val > From(max(To)) {
				return 0, false
			}
			return To(val), true
		}
	} else {
		// Unsigned -> Unsigned
		when size_of(From) <= size_of(To) {
			return To(val), true
		} else {
			if val > From(max(To)) {
				return 0, false
			}
			return To(val), true
		}
	}
}

// Aligns an unsigned integer upward to a power-of-two boundary with overflow detection.
@(require_results)
checked_align_up :: #force_inline proc "contextless" (val, align: $T) -> (res: T, ok: bool) where intrinsics.type_is_unsigned(T) {
	if align == 0 || (align & (align - 1)) != 0 {
		return 0, false
	}
	sum, add_ok := checked_add(val, align - 1)
	if !add_ok {
		return 0, false
	}
	return sum & ~(align - 1), true
}

// Computes total byte size of a packed raster image (width * height * channels * bpc rounded up per row)
// in u64 without intermediate overflow.
@(require_results)
checked_image_byte_size :: proc "contextless" (width, height, channels, bits_per_component: u64) -> (bytes: u64, ok: bool) {
	if width == 0 || height == 0 || channels == 0 || bits_per_component == 0 {
		return 0, false
	}
	row_samples, ok1 := checked_mul(width, channels)
	if !ok1 {
		return 0, false
	}
	row_bits, ok2 := checked_mul(row_samples, bits_per_component)
	if !ok2 {
		return 0, false
	}
	row_bits_padded, ok3 := checked_add(row_bits, u64(7))
	if !ok3 {
		return 0, false
	}
	row_bytes := row_bits_padded / 8
	return checked_mul(row_bytes, height)
}
