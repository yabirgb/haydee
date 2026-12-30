package tests_ps4

import "core:math"
import "core:strings"
import "core:testing"
import ps4 "../../../src/ps4"

expect_compile_err :: proc(
	t: ^testing.T,
	src: string,
	domain: []f64,
	range: []f64,
	expected: ps4.Compile_Error,
	limits: ps4.Compile_Limits = ps4.DEFAULT_COMPILE_LIMITS,
	loc := #caller_location,
) {
	opts := ps4.DEFAULT_COMPILE_OPTIONS
	opts.limits = limits
	fn, err := ps4.compile(transmute([]u8)src, domain, range, opts)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, expected, loc = loc)
}

@(test)
test_tokenizer_valid_literals_and_all_operators :: proc(t: ^testing.T) {
	dom := []f64{-100.0, 100.0, -100.0, 100.0}
	rng := []f64{-1e9, 1e9}

	// Test whitespace, comments, brace adjacency without spaces, scientific reals, leading-dot reals
	src := "{% leading comment\r\n" +
	       "\x00\t\x0c 1 index 2 copy pop pop exch exch 2 1 roll 2 -1 roll\n" +
	       "dup abs neg ceiling floor round truncate cvi cvr\n" +
	       "add sub mul 2.5 div 3 add cvi 2 idiv 5 mod\n" +
	       "1 and 2 or 3 xor not -1 bitshift\n" +
	       "cvr .5 -.5 +1. -2. 1e2 -1.5E-2 add add add add add add\n" +
	       "0 cos 90 sin add 1 1 atan add 2 3 exp add 4 sqrt add 2.718281828 ln add 100 log add add\n" +
	       "true false eq false ne 1 2 lt 2 2 le 3 2 gt 2 2 ge and or xor and\n" +
	       "{1.0}{2.0}ifelse add}"

	fn, err := ps4.compile(transmute([]u8)src, dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	// Verify differential parity with scalar reference
	ast, aerr := ps4.parse_program(transmute([]u8)src)
	defer ps4.destroy_ast(&ast)
	testing.expect_value(t, aerr, ps4.Compile_Error.None)

	in_vals := []f64{12.34, -5.67}
	out_simd := [1]f64{}
	out_ref := [1]f64{}
	testing.expect_value(t, ps4.eval_scalar(&fn, in_vals, out_simd[:]), ps4.Eval_Error.None)
	testing.expect_value(t, ps4.eval_reference(&ast, dom, rng, in_vals, out_ref[:]), ps4.Eval_Error.None)
	testing.expect_value(t, out_simd[0], out_ref[0])
}

@(test)
test_tokenizer_i32_boundaries_and_overflow_promotion :: proc(t: ^testing.T) {
	dom := []f64{0, 1}
	rng := []f64{-1e12, 1e12}

	// -2147483648 and 2147483647 are valid Int; 2147483648 promotes to Real per PLRM §3.2.
	src := "{ pop -2147483648 2147483647 add 2147483648 add }"
	fn, err := ps4.compile(transmute([]u8)src, dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	out := [1]f64{}
	in_v := []f64{0.5}
	testing.expect_value(t, ps4.eval_scalar(&fn, in_v, out[:]), ps4.Eval_Error.None)
	testing.expect_value(t, out[0], 2147483647.0)

	// Confirm 2147483648 promoted to Real (so `idiv` rejects it statically as Type_Mismatch)
	expect_compile_err(t, "{ pop 2147483648 2 idiv }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ pop -2147483649 2 idiv }", dom, rng, .Type_Mismatch)
}

@(test)
test_malformed_programs_syntax_and_limits :: proc(t: ^testing.T) {
	dom := []f64{0, 1}
	rng := []f64{0, 1}

	// Empty / whitespace / comment-only
	expect_compile_err(t, "", dom, rng, .Empty_Program)
	expect_compile_err(t, "   \r\n\t\x00  ", dom, rng, .Empty_Program)
	expect_compile_err(t, "% just a comment\n% another", dom, rng, .Empty_Program)

	// Unbalanced braces & trailing tokens
	expect_compile_err(t, "1 add", dom, rng, .Unexpected_Token)
	expect_compile_err(t, "{ dup mul", dom, rng, .Unbalanced_Braces)
	expect_compile_err(t, "{ dup { 1 add } if", dom, rng, .Unbalanced_Braces)
	expect_compile_err(t, "{ dup mul } }", dom, rng, .Trailing_Tokens)
	expect_compile_err(t, "{ dup mul } 1", dom, rng, .Trailing_Tokens)
	expect_compile_err(t, "}", dom, rng, .Unexpected_Token)

	// Disallowed PS delimiters and tokens
	expect_compile_err(t, "{ (hello) pop }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ <deadbeef> pop }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ [1 2] pop }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ /name pop }", dom, rng, .Invalid_Token)

	// Unknown operators & malformed numbers
	expect_compile_err(t, "{ def }", dom, rng, .Unknown_Operator)
	expect_compile_err(t, "{ 123abc }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ . }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ -. }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ 1e }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ 1e+ }", dom, rng, .Invalid_Token)
	expect_compile_err(t, "{ 1e500 }", dom, rng, .Numeric_Overflow)

	// Procedure placement rules
	expect_compile_err(t, "{ { 1 add } pop }", dom, rng, .Unexpected_Procedure)
	expect_compile_err(t, "{ true { 1 } 2 if }", dom, rng, .Unexpected_Procedure)
	expect_compile_err(t, "{ true if }", dom, rng, .Expected_Procedure)
	expect_compile_err(t, "{ true { 1 } ifelse }", dom, rng, .Expected_Procedure)
	expect_compile_err(t, "{ true { 1 } { 2 } { 3 } ifelse }", dom, rng, .Unexpected_Procedure)
	expect_compile_err(t, "{ { 1 } }", dom, rng, .Unexpected_Procedure)

	// Domain / Range validation
	expect_compile_err(t, "{ }", []f64{}, rng, .Invalid_Domain)
	expect_compile_err(t, "{ }", []f64{0}, rng, .Invalid_Domain)
	expect_compile_err(t, "{ }", []f64{1, 0}, rng, .Invalid_Domain)
	expect_compile_err(t, "{ }", []f64{0, math.nan_f64()}, rng, .Invalid_Domain)
	expect_compile_err(t, "{ }", dom, []f64{}, .Invalid_Range)
	expect_compile_err(t, "{ }", dom, []f64{0, 1, 2}, .Invalid_Range)
	expect_compile_err(t, "{ }", dom, []f64{2, 1}, .Invalid_Range)
	expect_compile_err(t, "{ }", dom, []f64{0, math.inf_f64(1)}, .Invalid_Range)

	// Tight budget limits
	small_lim := ps4.DEFAULT_COMPILE_LIMITS
	small_lim.max_source_bytes = 10
	expect_compile_err(t, "{ 1 2 add 3 add }", dom, rng, .Source_Too_Large, small_lim)

	tok_lim := ps4.DEFAULT_COMPILE_LIMITS
	tok_lim.max_tokens = 5
	expect_compile_err(t, "{ 1 2 3 4 5 }", dom, rng, .Too_Many_Tokens, tok_lim)

	depth_lim := ps4.DEFAULT_COMPILE_LIMITS
	depth_lim.max_proc_depth = 3
	expect_compile_err(t, "{ true { true { true { 1 } if } if } if }", dom, rng, .Proc_Nesting_Too_Deep, depth_lim)

	// Huge nesting depth beyond default 256
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "{ ")
	for _ in 0 ..< 270 {
		strings.write_string(&b, "true { ")
	}
	for _ in 0 ..< 270 {
		strings.write_string(&b, "} if ")
	}
	strings.write_string(&b, "}")
	expect_compile_err(t, strings.to_string(b), dom, rng, .Proc_Nesting_Too_Deep)
}

@(test)
test_static_validator_stack_types_and_traps :: proc(t: ^testing.T) {
	dom := []f64{0, 1}
	rng := []f64{-100, 100}

	// Stack underflow
	expect_compile_err(t, "{ pop pop }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ add }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ exch }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ 2 copy }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ 1 index }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ 2 1 roll }", dom, rng, .Stack_Underflow)
	expect_compile_err(t, "{ pop { 1 } if }", dom, rng, .Stack_Underflow)

	// Stack overflow
	stk_lim := ps4.DEFAULT_COMPILE_LIMITS
	stk_lim.max_stack_depth = 4
	expect_compile_err(t, "{ 1 2 3 4 }", dom, rng, .Stack_Overflow, stk_lim)
	expect_compile_err(t, "{ 1 2 3 copy }", dom, rng, .Stack_Overflow, stk_lim)

	// Output count mismatch
	expect_compile_err(t, "{ dup }", dom, rng, .Output_Count_Mismatch)
	expect_compile_err(t, "{ pop }", dom, rng, .Output_Count_Mismatch)

	// Branch stack mismatch
	expect_compile_err(t, "{ dup 0 gt { 1 } if }", dom, rng, .Branch_Stack_Mismatch)
	expect_compile_err(t, "{ false { 1 } if }", dom, rng, .Branch_Stack_Mismatch)
	expect_compile_err(t, "{ dup 0 gt { 1 2 } { 3 } ifelse }", dom, rng, .Branch_Stack_Mismatch)

	// Static Type Mismatches
	expect_compile_err(t, "{ pop true }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ true add }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1.5 2 idiv }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 2 1.5 mod }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1.5 1 bitshift }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1 true and }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1.5 not }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ { 1 } if }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ true 1 lt }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1.5 copy }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1.5 index }", dom, rng, .Type_Mismatch)
	expect_compile_err(t, "{ 1 1.5 roll }", dom, rng, .Type_Mismatch)

	// Unconditional static division by zero & domain/range checks
	expect_compile_err(t, "{ 0 div }", dom, rng, .Division_By_Zero)
	expect_compile_err(t, "{ pop 1 0 idiv }", dom, rng, .Division_By_Zero)
	expect_compile_err(t, "{ pop 1 0 mod }", dom, rng, .Division_By_Zero)
	expect_compile_err(t, "{ 2 3 add 5 sub div }", dom, rng, .Division_By_Zero)
	expect_compile_err(t, "{ true { 0 div } if }", dom, rng, .Division_By_Zero)
	expect_compile_err(t, "{ pop -1 sqrt }", dom, rng, .Domain_Math_Error)
	expect_compile_err(t, "{ pop 0 ln }", dom, rng, .Domain_Math_Error)
	expect_compile_err(t, "{ pop -2 log }", dom, rng, .Domain_Math_Error)
	expect_compile_err(t, "{ pop 0 0 atan }", dom, rng, .Domain_Math_Error)
	expect_compile_err(t, "{ pop -2 0.5 exp }", dom, rng, .Domain_Math_Error)
	expect_compile_err(t, "{ pop 1e12 cvi }", dom, rng, .Range_Check_Error)
	expect_compile_err(t, "{ pop -2147483648 -1 idiv }", dom, rng, .Range_Check_Error)

	// Conditional division by zero MUST compile cleanly (runtime trap only if branch taken!)
	fn, err := ps4.compile(transmute([]u8)string("{ dup 0 eq { pop 1 } { pop 1 0 div } ifelse }"), dom, rng)
	defer ps4.destroy(&fn)
	testing.expect_value(t, err, ps4.Compile_Error.None)

	out := [1]f64{}
	testing.expect_value(t, ps4.eval_scalar(&fn, []f64{0.0}, out[:]), ps4.Eval_Error.None)
	testing.expect_value(t, out[0], 1.0)
	testing.expect_value(t, ps4.eval_scalar(&fn, []f64{0.5}, out[:]), ps4.Eval_Error.Division_By_Zero)
}
