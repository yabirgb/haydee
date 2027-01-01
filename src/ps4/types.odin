package haydee_ps4

// Public limits and defaults for compiling and evaluating Type 4 functions.
DEFAULT_MAX_SOURCE_BYTES :: 64 * 1024 * 1024 // 64 MiB
DEFAULT_MAX_TOKENS       :: 8_000_000
DEFAULT_MAX_AST_NODES    :: 8_000_000
DEFAULT_MAX_PROC_DEPTH   :: 256
DEFAULT_MAX_STACK_DEPTH  :: 4096
DEFAULT_MAX_CHANNELS     :: 256
DEFAULT_MAX_EVAL_STEPS   :: 50_000_000

SIMD_LANES :: 4

Compile_Limits :: struct {
	max_source_bytes: int,
	max_tokens:       int,
	max_ast_nodes:    int,
	max_proc_depth:   int,
	max_stack_depth:  int,
	max_channels:     int,
}

default_compile_limits :: proc() -> Compile_Limits {
	return Compile_Limits{
		max_source_bytes = DEFAULT_MAX_SOURCE_BYTES,
		max_tokens       = DEFAULT_MAX_TOKENS,
		max_ast_nodes    = DEFAULT_MAX_AST_NODES,
		max_proc_depth   = DEFAULT_MAX_PROC_DEPTH,
		max_stack_depth  = DEFAULT_MAX_STACK_DEPTH,
		max_channels     = DEFAULT_MAX_CHANNELS,
	}
}

Compile_Options :: struct {
	limits:       Compile_Limits,
	optimize:     bool, // Default true when using default_compile_options()
	clamp_inputs: bool, // Clamp inputs to Domain and outputs to Range
	enable_jit:   bool, // Enable Tier-2 native JIT on supported platforms (with equivalence gate)
}

default_compile_options :: proc() -> Compile_Options {
	return Compile_Options{
		limits       = default_compile_limits(),
		optimize     = true,
		clamp_inputs = true,
		enable_jit   = true,
	}
}

Compile_Error :: enum {
	None,
	Invalid_Domain,
	Invalid_Range,
	Empty_Program,
	Source_Too_Large,
	Too_Many_Tokens,
	Too_Many_Nodes,
	Proc_Nesting_Too_Deep,
	Unbalanced_Braces,
	Trailing_Tokens,
	Unexpected_Token,
	Invalid_Token,
	Numeric_Overflow,
	Unknown_Operator,
	Unexpected_Procedure,
	Expected_Procedure,
	Stack_Underflow,
	Stack_Overflow,
	Type_Mismatch,
	Invalid_Operand,
	Branch_Stack_Mismatch,
	Output_Count_Mismatch,
	Division_By_Zero,
	Domain_Math_Error,
	Range_Check_Error,
	Dynamic_Copy_Unsupported,
	Out_Of_Memory,
}

Eval_Error :: enum {
	None,
	Invalid_Function,
	Invalid_Arg_Count,
	Non_Finite_Input,
	Type_Mismatch,
	Stack_Underflow,
	Stack_Overflow,
	Division_By_Zero,
	Domain_Math_Error,
	Range_Check_Error,
	Step_Limit_Exceeded,
}

// All 42 operators defined by ISO 32000-1 §7.10.5 (Table 42).
Operator :: enum u8 {
	// Arithmetic (21)
	Abs,
	Add,
	Atan,
	Ceiling,
	Cos,
	Cvi,
	Cvr,
	Div,
	Exp,
	Floor,
	Idiv,
	Ln,
	Log,
	Mod,
	Mul,
	Neg,
	Round,
	Sin,
	Sqrt,
	Sub,
	Truncate,

	// Relational, boolean, and bitwise (13)
	And,
	Bitshift,
	Eq,
	False,
	Ge,
	Gt,
	Le,
	Lt,
	Ne,
	Not,
	Or,
	True,
	Xor,

	// Conditional (2)
	If,
	Ifelse,

	// Stack (6)
	Copy,
	Dup,
	Exch,
	Index,
	Pop,
	Roll,
}

Val_Kind :: enum u8 {
	Int,
	Real,
	Bool,
}

Value :: struct {
	kind: Val_Kind,
	using data: struct #raw_union {
		i: i32,
		r: f64,
		b: bool,
	},
}

val_int :: #force_inline proc "contextless" (v: i32) -> Value {
	return Value{kind = .Int, i = v}
}

val_real :: #force_inline proc "contextless" (v: f64) -> Value {
	return Value{kind = .Real, r = v}
}

val_bool :: #force_inline proc "contextless" (v: bool) -> Value {
	return Value{kind = .Bool, b = v}
}

val_as_f64 :: #force_inline proc "contextless" (v: Value) -> f64 {
	switch v.kind {
	case .Int:  return f64(v.i)
	case .Real: return v.r
	case .Bool: return v.b ? 1.0 : 0.0
	}
	return 0.0
}

Ast_Node_Kind :: enum u8 {
	Int_Lit,
	Real_Lit,
	Bool_Lit,
	Op,
	If,
	Ifelse,
}

Ast_Node :: struct {
	kind: Ast_Node_Kind,
	op:   Operator,
	i:    i32,
	r:    f64,
	b:    bool,
	// Slice indices into Ast_Program.nodes for conditional bodies.
	then_start: u32,
	then_len:   u32,
	else_start: u32,
	else_len:   u32,
}

Ast_Program :: struct {
	nodes:      []Ast_Node,
	root_start: u32,
	root_len:   u32,
	token_count: int,
}

// Static type set for SSA abstract interpretation.
Static_Type :: enum u8 {
	Int,
	Real,
	Bool,
}

Static_Type_Set :: bit_set[Static_Type; u8]

TYPE_SET_INT     :: Static_Type_Set{.Int}
TYPE_SET_REAL    :: Static_Type_Set{.Real}
TYPE_SET_BOOL    :: Static_Type_Set{.Bool}
TYPE_SET_NUMERIC :: Static_Type_Set{.Int, .Real}
TYPE_SET_ALL     :: Static_Type_Set{.Int, .Real, .Bool}

// SSA IR Definitions
Reg_ID :: u32
INVALID_REG :: max(u32)

SSA_Op :: enum u8 {
	Nop,

	// Constants
	Const_Int,
	Const_Real,
	Const_Bool,

	// Input load
	Load_Input,

	// Typed conversions / rounding
	Cvi_Real,
	Cvr_Int,
	Trunc_Real,
	Floor_Real,
	Ceil_Real,
	Round_Real,

	// Proven-safe i32 arithmetic & bitwise ops
	Add_I32,
	Sub_I32,
	Mul_I32,
	Neg_I32,
	Abs_I32,
	Idiv_I32,
	Mod_I32,
	And_I32,
	Or_I32,
	Xor_I32,
	Not_I32,
	Bitshift_I32,

	// Checked i32 arithmetic that promotes to Real on overflow (produces Dynamic Int/Real)
	Add_Int_Checked,
	Sub_Int_Checked,
	Mul_Int_Checked,
	Neg_Int_Checked,
	Abs_Int_Checked,

	// f64 arithmetic & math
	Add_F64,
	Sub_F64,
	Mul_F64,
	Div_F64,
	Neg_F64,
	Abs_F64,
	Sqrt_F64,
	Sin_F64,
	Cos_F64,
	Atan_F64,
	Exp_F64,
	Ln_F64,
	Log_F64,

	// Typed comparisons (output Bool)
	Eq_I32,
	Ne_I32,
	Lt_I32,
	Le_I32,
	Gt_I32,
	Ge_I32,

	Eq_F64,
	Ne_F64,
	Lt_F64,
	Le_F64,
	Gt_F64,
	Ge_F64,

	Eq_Bool,
	Ne_Bool,

	// Boolean logic
	And_Bool,
	Or_Bool,
	Xor_Bool,
	Not_Bool,

	// Dynamic-typed operations (used when branch merges create ambiguous Int/Real or Int/Bool types)
	Dyn_Add,
	Dyn_Sub,
	Dyn_Mul,
	Dyn_Div,
	Dyn_Neg,
	Dyn_Abs,
	Dyn_Floor,
	Dyn_Ceil,
	Dyn_Round,
	Dyn_Trunc,
	Dyn_Cvi,
	Dyn_Cvr,
	Dyn_Idiv,
	Dyn_Mod,
	Dyn_And,
	Dyn_Or,
	Dyn_Xor,
	Dyn_Not,
	Dyn_Bitshift,
	Dyn_Sqrt,
	Dyn_Sin,
	Dyn_Cos,
	Dyn_Atan,
	Dyn_Exp,
	Dyn_Ln,
	Dyn_Log,
	Dyn_Eq,
	Dyn_Ne,
	Dyn_Lt,
	Dyn_Le,
	Dyn_Gt,
	Dyn_Ge,
	Dyn_Check_Bool, // Extracts bool from dynamic value, traps Type_Mismatch otherwise

	// Dynamic stack shuffle fallbacks (only when count/index is runtime non-constant)
	Dyn_Index, // args: [a=index], extra: stack base regs bottom..top -> dst
	Dyn_Roll,  // args: [a=n, b=j], extra: stack base regs bottom..top -> merges hold output regs

	// Branchless select & structured control flow
	Select,    // a=cond(Bool), b=true_val, c=false_val
	If_Block,  // a=cond(Bool), imm0=then_block_id, imm1=else_block_id, merges=extra_start..<extra_len
	Trap,      // imm0=Eval_Error (inside conditional branch)
	Output_Store, // a=src_reg, imm0=output_channel
}

SSA_Merge :: struct {
	dst:      Reg_ID,
	then_reg: Reg_ID,
	else_reg: Reg_ID,
	types:    Static_Type_Set,
}

SSA_Instr :: struct {
	op:       SSA_Op,
	flags:    u8,     // bit 0: can_trap, bit 1: dead
	res_type: Static_Type_Set,
	dst:      Reg_ID,
	a:        Reg_ID,
	b:        Reg_ID,
	c:        Reg_ID,
	// Physical registers assigned after liveness allocation (default == virtual Reg_ID)
	phys_dst: u32,
	phys_a:   u32,
	phys_b:   u32,
	phys_c:   u32,
	// Immediate payload
	imm_i32:  i32,
	imm_f64:  f64,
	imm_bool: bool,
	imm0:     u32,
	imm1:     u32,
	// Slice bounds into Compiled_Function.merges or Compiled_Function.extra_regs
	extra_start: u32,
	extra_len:   u32,
}

SSA_FLAG_CAN_TRAP :: u8(1 << 0)
SSA_FLAG_DEAD     :: u8(1 << 1)
SSA_FLAG_NONNEG_A :: u8(1 << 2) // operand `a` statically proven finite/i32 >= 0

SSA_Block :: struct {
	instr_start: u32,
	instr_len:   u32,
}

Compiled_Function :: struct {
	num_inputs:    int,
	num_outputs:   int,
	domain:        []f64, // length = 2 * num_inputs (owned copy)
	range:         []f64, // length = 2 * num_outputs (owned copy)
	clamp_inputs:  bool,

	instrs:        []SSA_Instr,
	blocks:        []SSA_Block, // block 0 is root
	merges:        []SSA_Merge,
	extra_regs:    []Reg_ID,    // virtual reg IDs for Dyn_Index / Dyn_Roll
	extra_phys:    []u32,       // physical reg IDs corresponding to extra_regs
	phys_merge_dst:  []u32,
	phys_merge_then: []u32,
	phys_merge_else: []u32,

	num_vregs:        u32,
	num_phys_regs:    u32,
	max_dyn_roll_len: u32,
	max_block_depth:  int,

	// Compilation stats (useful for tests & diagnostics)
	raw_instr_count:  int,
	opt_instr_count:  int,
	ast_token_count:  int,

	// Optional Tier-2 native JIT (activated only after equivalence verification)
	jit:         Jit_State,
	feistel:     Feistel_Program,
	escape_loop: Escape_Loop_Program,
}

Jit_Fn :: #type proc "c" (
	inputs:      [^]f64,
	outputs:     [^]f64,
	regs_buf:    [^]u64,
	trampolines: ^Jit_Trampolines,
) -> u32

Jit_Trampolines :: struct {
	sin_fn:     #type proc "c" (deg: f64, out_err: ^u32) -> f64,
	cos_fn:     #type proc "c" (deg: f64, out_err: ^u32) -> f64,
	ln_fn:      #type proc "c" (x: f64, out_err: ^u32) -> f64,
	log_fn:     #type proc "c" (x: f64, out_err: ^u32) -> f64,
	atan_fn:    #type proc "c" (num, den: f64, out_err: ^u32) -> f64,
	exp_fn:     #type proc "c" (base, exponent: f64, out_err: ^u32) -> f64,
	sin_consts: [^]f64,
}

Jit_State :: struct {
	active:    bool,
	vec_lanes: int, // 0 = scalar (1 sample/call), 4 or 8 = ARM64 NEON batch lanes/call
	entry:     Jit_Fn,
	code_ptr:  rawptr,
	code_cap:  uint,
	code_len:  uint,
}

// Reusable scratch buffers for zero-allocation batch evaluation.
Eval_Scratch :: struct {
	regs:          []Simd_Slot,
	dyn_stack_buf: []Simd_Slot,
	jit_regs:      []u64,
}

// 4-lane SIMD slot representation used by the batch evaluator.
Simd_Slot :: struct {
	f:     #simd[SIMD_LANES]f64,
	i:     #simd[SIMD_LANES]i32,
	mask:  #simd[SIMD_LANES]u64,
	kinds: [SIMD_LANES]Val_Kind,
}
