package haydee_font

import "core:math"

// Bounded TrueType Bytecode VM (fpgm, prep, glyf) per ADR-008.
// Guards against infinite backward jumps (tt_prep_bucle) and combinatorial
// compound-program bombs (tt_compuesto_bucle) via shared step & back-jump budgets.

MAX_VM_STACK       :: 4096
MAX_VM_STORAGE     :: 4096
MAX_VM_CVT         :: 16_384
MAX_VM_TWILIGHT    :: 4096
MAX_VM_FDEFS       :: 4096
MAX_VM_IDEFS       :: 64
MAX_VM_CALL_DEPTH  :: 32
MAX_VM_STEPS_INIT  :: 65_536
MAX_VM_STEPS_GLYPH :: 65_536
MAX_VM_BACK_JUMPS  :: 4096

TT_Round_Mode :: enum u8 {
	Half_Grid = 0,
	Grid,
	Double_Grid,
	Down_To_Grid,
	Up_To_Grid,
	Off,
	Super,
	Super_45,
}

TT_Point :: struct {
	x:         i32, // 26.6 fixed-point current coordinate
	y:         i32,
	ox:        i32, // 26.6 original unhinted coordinate
	oy:        i32,
	on_curve:  bool,
	touched_x: bool,
	touched_y: bool,
}

TT_Graphics_State :: struct {
	rp0:                  u32,
	rp1:                  u32,
	rp2:                  u32,
	zp0:                  u8, // 0 = twilight, 1 = glyph
	zp1:                  u8,
	zp2:                  u8,
	freedom_x:            i32, // F2Dot14 (1.0 == 0x4000)
	freedom_y:            i32,
	proj_x:               i32,
	proj_y:               i32,
	dual_x:               i32,
	dual_y:               i32,
	loop_count:           i32,
	round_state:          TT_Round_Mode,
	round_period:         i32,
	round_phase:          i32,
	round_threshold:      i32,
	auto_flip:            bool,
	control_value_cut_in: i32,
	single_width_cut_in:  i32,
	single_width_value:   i32,
	min_distance:         i32,
	delta_base:           i32,
	delta_shift:          i32,
	scan_control:         i32,
	scan_type:            i32,
	instruct_control:     u8,
}

TT_Func_Source :: enum u8 {
	FPGM = 0,
	PREP,
	GLYPH,
}

TT_Func_Def :: struct {
	defined: bool,
	source:  TT_Func_Source,
	start:   u32,
	end:     u32,
}

TT_VM_Budget :: struct {
	steps_remaining:      int,
	back_jumps_remaining: int,
}

TT_VM :: struct {
	units_per_em:     u16,
	ppem:             f64,
	prepared_ppem:    f64,
	hinting_disabled: bool,

	fpgm:             []byte,
	prep:             []byte,
	cvt_orig:         [dynamic]i16,
	cvt:              [dynamic]i32,
	storage:          [dynamic]i32,
	stack:            [dynamic]i32,
	twilight:         [dynamic]TT_Point,
	fdefs:            [dynamic]TT_Func_Def,
	gs:               TT_Graphics_State,
	default_gs:       TT_Graphics_State,
	stack_cap:        int,
}

@(require_results)
tt_default_gs :: proc "contextless" () -> TT_Graphics_State {
	return TT_Graphics_State{
		zp0                  = 1,
		zp1                  = 1,
		zp2                  = 1,
		freedom_x            = 0x4000,
		freedom_y            = 0,
		proj_x               = 0x4000,
		proj_y               = 0,
		dual_x               = 0x4000,
		dual_y               = 0,
		loop_count           = 1,
		round_state          = .Grid,
		round_period         = 64,
		round_phase          = 0,
		round_threshold      = 32,
		auto_flip            = true,
		control_value_cut_in = 68, // 17/16 px in 26.6
		single_width_cut_in  = 0,
		single_width_value   = 0,
		min_distance         = 64, // 1 px in 26.6
		delta_base           = 9,
		delta_shift          = 3,
	}
}

tt_vm_init :: proc(
	vm: ^TT_VM,
	units_per_em: u16,
	max_stack: u16,
	max_storage: u16,
	max_twilight: u16,
	max_fdefs: u16,
	fpgm: []byte,
	prep: []byte,
	cvt_raw: []byte,
	allocator := context.allocator,
) -> Font_Error {
	vm^ = {}
	vm.units_per_em = units_per_em if units_per_em > 0 else 1000
	vm.fpgm = fpgm
	vm.prep = prep
	vm.gs = tt_default_gs()
	vm.default_gs = vm.gs

	vm.stack_cap = clamp(int(max_stack), 64, MAX_VM_STACK)
	storage_len  := clamp(int(max_storage), 16, MAX_VM_STORAGE)
	twilight_len := clamp(int(max_twilight), 16, MAX_VM_TWILIGHT)
	fdef_len     := clamp(int(max_fdefs) + 16, 64, MAX_VM_FDEFS)

	vm.stack    = make([dynamic]i32, 0, min(vm.stack_cap, 256), allocator)
	vm.storage  = make([dynamic]i32, storage_len, allocator)
	vm.twilight = make([dynamic]TT_Point, twilight_len, allocator)
	vm.fdefs    = make([dynamic]TT_Func_Def, fdef_len, allocator)

	cvt_count := min(len(cvt_raw) / 2, MAX_VM_CVT)
	vm.cvt_orig = make([dynamic]i16, cvt_count, allocator)
	vm.cvt      = make([dynamic]i32, cvt_count, allocator)
	for i in 0..<cvt_count {
		val, _ := read_i16be(cvt_raw, u64(i * 2))
		vm.cvt_orig[i] = val
	}

	if len(fpgm) > 0 {
		budget := TT_VM_Budget{
			steps_remaining      = MAX_VM_STEPS_INIT,
			back_jumps_remaining = MAX_VM_BACK_JUMPS,
		}
		if err := _tt_vm_exec(vm, fpgm, .FPGM, nil, nil, &budget, 0); err != .None {
			vm.hinting_disabled = true
			return err
		}
	}
	return .None
}

tt_vm_destroy :: proc(vm: ^TT_VM) {
	if vm == nil {
		return
	}
	delete(vm.stack)
	delete(vm.storage)
	delete(vm.twilight)
	delete(vm.fdefs)
	delete(vm.cvt_orig)
	delete(vm.cvt)
	vm^ = {}
}

// Prepares CVT & default graphics state for `ppem` and executes `prep` once.
tt_vm_prepare_size :: proc(vm: ^TT_VM, ppem: f64) -> Font_Error {
	if vm == nil || ppem <= 0 || math.is_nan(ppem) || math.is_inf(ppem) {
		return .Invalid_Argument
	}
	if vm.prepared_ppem == ppem {
		return .None
	}
	vm.ppem = ppem
	vm.prepared_ppem = ppem
	vm.hinting_disabled = false
	vm.gs = tt_default_gs()
	clear(&vm.stack)

	scale := (ppem * 64.0) / f64(vm.units_per_em)
	for i in 0..<len(vm.cvt_orig) {
		vm.cvt[i] = i32(math.round(f64(vm.cvt_orig[i]) * scale))
	}
	for &tp in vm.twilight {
		tp = {}
	}

	if len(vm.prep) > 0 {
		budget := TT_VM_Budget{
			steps_remaining      = MAX_VM_STEPS_INIT,
			back_jumps_remaining = MAX_VM_BACK_JUMPS,
		}
		err := _tt_vm_exec(vm, vm.prep, .PREP, nil, nil, &budget, 0)
		vm.default_gs = vm.gs
		if err != .None {
			vm.hinting_disabled = true
			return err
		}
	} else {
		vm.default_gs = vm.gs
	}
	return .None
}

tt_vm_run_glyph :: proc(
	vm: ^TT_VM,
	code: []byte,
	glyph_pts: []TT_Point,
	end_pts: []u16,
	budget: ^TT_VM_Budget,
) -> Font_Error {
	if vm == nil || budget == nil {
		return .Invalid_Argument
	}
	if vm.hinting_disabled || (vm.default_gs.instruct_control & 0x01) != 0 || len(code) == 0 {
		return .None
	}
	vm.gs = vm.default_gs
	vm.gs.zp0 = 1
	vm.gs.zp1 = 1
	vm.gs.zp2 = 1
	vm.gs.loop_count = 1
	clear(&vm.stack)
	return _tt_vm_exec(vm, code, .GLYPH, glyph_pts, end_pts, budget, 0)
}

@(private="file")
_tt_vm_exec :: proc(
	vm: ^TT_VM,
	code: []byte,
	src: TT_Func_Source,
	glyph_pts: []TT_Point,
	end_pts: []u16,
	budget: ^TT_VM_Budget,
	depth: int,
) -> Font_Error {
	if depth > MAX_VM_CALL_DEPTH {
		return .Stack_Overflow
	}
	pc := 0
	for pc < len(code) {
		if budget.steps_remaining <= 0 {
			return .Step_Limit_Exceeded
		}
		budget.steps_remaining -= 1

		op := code[pc]
		pc += 1

		switch op {
		// Pushing bytes / words
		case 0xB0..=0xB7: // PUSHB[0..7]
			n := int(op - 0xB0) + 1
			if pc + n > len(code) { return .Truncated_Data }
			for i in 0..<n {
				_vm_push(vm, i32(code[pc + i])) or_return
			}
			pc += n
		case 0xB8..=0xBF: // PUSHW[0..7]
			n := int(op - 0xB8) + 1
			if pc + n * 2 > len(code) { return .Truncated_Data }
			for i in 0..<n {
				w := i16((u16(code[pc + i * 2]) << 8) | u16(code[pc + i * 2 + 1]))
				_vm_push(vm, i32(w)) or_return
			}
			pc += n * 2
		case 0x40: // NPUSHB
			if pc >= len(code) { return .Truncated_Data }
			n := int(code[pc])
			pc += 1
			if pc + n > len(code) { return .Truncated_Data }
			for i in 0..<n {
				_vm_push(vm, i32(code[pc + i])) or_return
			}
			pc += n
		case 0x41: // NPUSHW
			if pc >= len(code) { return .Truncated_Data }
			n := int(code[pc])
			pc += 1
			if pc + n * 2 > len(code) { return .Truncated_Data }
			for i in 0..<n {
				w := i16((u16(code[pc + i * 2]) << 8) | u16(code[pc + i * 2 + 1]))
				_vm_push(vm, i32(w)) or_return
			}
			pc += n * 2

		// Vectors & Graphics State
		case 0x00: // SVTCA[0] y-axis
			vm.gs.freedom_x, vm.gs.freedom_y = 0, 0x4000
			vm.gs.proj_x, vm.gs.proj_y       = 0, 0x4000
			vm.gs.dual_x, vm.gs.dual_y       = 0, 0x4000
		case 0x01: // SVTCA[1] x-axis
			vm.gs.freedom_x, vm.gs.freedom_y = 0x4000, 0
			vm.gs.proj_x, vm.gs.proj_y       = 0x4000, 0
			vm.gs.dual_x, vm.gs.dual_y       = 0x4000, 0
		case 0x02: // SPVTCA[0]
			vm.gs.proj_x, vm.gs.proj_y = 0, 0x4000
			vm.gs.dual_x, vm.gs.dual_y = 0, 0x4000
		case 0x03: // SPVTCA[1]
			vm.gs.proj_x, vm.gs.proj_y = 0x4000, 0
			vm.gs.dual_x, vm.gs.dual_y = 0x4000, 0
		case 0x04: // SFVTCA[0]
			vm.gs.freedom_x, vm.gs.freedom_y = 0, 0x4000
		case 0x05: // SFVTCA[1]
			vm.gs.freedom_x, vm.gs.freedom_y = 0x4000, 0
		case 0x06, 0x07: // SPVTL[a]
			p1 := _vm_pop(vm) or_return
			p2 := _vm_pop(vm) or_return
			vx, vy := _vm_unit_vec(vm, glyph_pts, vm.gs.zp2, p1, vm.gs.zp1, p2, op == 0x07, false)
			vm.gs.proj_x, vm.gs.proj_y = vx, vy
			vm.gs.dual_x, vm.gs.dual_y = vx, vy
		case 0x08, 0x09: // SFVTL[a]
			p1 := _vm_pop(vm) or_return
			p2 := _vm_pop(vm) or_return
			vx, vy := _vm_unit_vec(vm, glyph_pts, vm.gs.zp2, p1, vm.gs.zp1, p2, op == 0x09, false)
			vm.gs.freedom_x, vm.gs.freedom_y = vx, vy
		case 0x86, 0x87: // SDPVTL[a]
			p1 := _vm_pop(vm) or_return
			p2 := _vm_pop(vm) or_return
			vx, vy := _vm_unit_vec(vm, glyph_pts, vm.gs.zp2, p1, vm.gs.zp1, p2, op == 0x87, true)
			vm.gs.dual_x, vm.gs.dual_y = vx, vy
			px, py := _vm_unit_vec(vm, glyph_pts, vm.gs.zp2, p1, vm.gs.zp1, p2, op == 0x87, false)
			vm.gs.proj_x, vm.gs.proj_y = px, py
		case 0x0A: // SPVFS
			y := _vm_pop(vm) or_return
			x := _vm_pop(vm) or_return
			vm.gs.proj_x, vm.gs.proj_y = _norm_f2dot14(x, y)
			vm.gs.dual_x, vm.gs.dual_y = vm.gs.proj_x, vm.gs.proj_y
		case 0x0B: // SFVFS
			y := _vm_pop(vm) or_return
			x := _vm_pop(vm) or_return
			vm.gs.freedom_x, vm.gs.freedom_y = _norm_f2dot14(x, y)
		case 0x0C: // GPV
			_vm_push(vm, vm.gs.proj_x) or_return
			_vm_push(vm, vm.gs.proj_y) or_return
		case 0x0D: // GFV
			_vm_push(vm, vm.gs.freedom_x) or_return
			_vm_push(vm, vm.gs.freedom_y) or_return
		case 0x0E: // SFVTPV
			vm.gs.freedom_x, vm.gs.freedom_y = vm.gs.proj_x, vm.gs.proj_y
		case 0x0F: // ISECT
			b1 := _vm_pop(vm) or_return
			b0 := _vm_pop(vm) or_return
			a1 := _vm_pop(vm) or_return
			a0 := _vm_pop(vm) or_return
			p  := _vm_pop(vm) or_return
			_vm_isect(vm, glyph_pts, p, a0, a1, b0, b1)
		case 0x10: // SRP0
			v := _vm_pop(vm) or_return
			vm.gs.rp0 = u32(max(v, 0))
		case 0x11: // SRP1
			v := _vm_pop(vm) or_return
			vm.gs.rp1 = u32(max(v, 0))
		case 0x12: // SRP2
			v := _vm_pop(vm) or_return
			vm.gs.rp2 = u32(max(v, 0))
		case 0x13: // SZP0
			v := _vm_pop(vm) or_return
			vm.gs.zp0 = 0 if v == 0 else 1
		case 0x14: // SZP1
			v := _vm_pop(vm) or_return
			vm.gs.zp1 = 0 if v == 0 else 1
		case 0x15: // SZP2
			v := _vm_pop(vm) or_return
			vm.gs.zp2 = 0 if v == 0 else 1
		case 0x16: // SZPS
			v := _vm_pop(vm) or_return
			z := u8(0 if v == 0 else 1)
			vm.gs.zp0, vm.gs.zp1, vm.gs.zp2 = z, z, z
		case 0x17: // SLOOP
			v := _vm_pop(vm) or_return
			vm.gs.loop_count = clamp(v, 0, 4096)
		case 0x18: vm.gs.round_state = .Grid
		case 0x19: vm.gs.round_state = .Half_Grid
		case 0x3D: vm.gs.round_state = .Double_Grid
		case 0x7D: vm.gs.round_state = .Down_To_Grid
		case 0x7C: vm.gs.round_state = .Up_To_Grid
		case 0x7A: vm.gs.round_state = .Off
		case 0x76: // SROUND
			v := _vm_pop(vm) or_return
			_vm_set_super_round(vm, v, false)
		case 0x77: // S45ROUND
			v := _vm_pop(vm) or_return
			_vm_set_super_round(vm, v, true)
		case 0x1A: // SMD
			vm.gs.min_distance = _vm_pop(vm) or_return
		case 0x1D: // SCVTCI
			vm.gs.control_value_cut_in = _vm_pop(vm) or_return
		case 0x1E: // SSWCI
			vm.gs.single_width_cut_in = _vm_pop(vm) or_return
		case 0x1F: // SSW
			v := _vm_pop(vm) or_return
			scale := (vm.ppem * 64.0) / f64(vm.units_per_em)
			vm.gs.single_width_value = i32(math.round(f64(v) * scale))
		case 0x7E: // SANGW
			_ = _vm_pop(vm) or_return
		case 0x4D: vm.gs.auto_flip = true
		case 0x4E: vm.gs.auto_flip = false
		case 0x4F: // DEBUG
			_ = _vm_pop(vm) or_return
		case 0x5E: // SDB
			vm.gs.delta_base = _vm_pop(vm) or_return
		case 0x5F: // SDS
			v := _vm_pop(vm) or_return
			vm.gs.delta_shift = clamp(v, 0, 6)
		case 0x85: // SCANCTRL
			vm.gs.scan_control = _vm_pop(vm) or_return
		case 0x8D: // SCANTYPE
			vm.gs.scan_type = _vm_pop(vm) or_return
		case 0x8E: // INSTCTRL
			sel := _vm_pop(vm) or_return
			val := _vm_pop(vm) or_return
			if sel >= 1 && sel <= 2 {
				bit := u8(1 << uint(sel - 1))
				if val != 0 {
					vm.gs.instruct_control |= bit
				} else {
					vm.gs.instruct_control &= ~bit
				}
			}

		// Stack ops
		case 0x20: // DUP
			top := _vm_peek(vm, 0) or_return
			_vm_push(vm, top) or_return
		case 0x21: // POP
			_ = _vm_pop(vm) or_return
		case 0x22: // CLEAR
			clear(&vm.stack)
		case 0x23: // SWAP
			a := _vm_pop(vm) or_return
			b := _vm_pop(vm) or_return
			_vm_push(vm, a) or_return
			_vm_push(vm, b) or_return
		case 0x24: // DEPTH
			_vm_push(vm, i32(len(vm.stack))) or_return
		case 0x25: // CINDEX
			k := _vm_pop(vm) or_return
			if k < 1 || int(k) > len(vm.stack) { return .Stack_Underflow }
			val := vm.stack[len(vm.stack) - int(k)]
			_vm_push(vm, val) or_return
		case 0x26: // MINDEX
			k := _vm_pop(vm) or_return
			if k < 1 || int(k) > len(vm.stack) { return .Stack_Underflow }
			idx := len(vm.stack) - int(k)
			val := vm.stack[idx]
			for i := idx; i < len(vm.stack) - 1; i += 1 {
				vm.stack[i] = vm.stack[i + 1]
			}
			vm.stack[len(vm.stack) - 1] = val
		case 0x8A: // ROLL
			if len(vm.stack) < 3 { return .Stack_Underflow }
			n := len(vm.stack)
			top := vm.stack[n - 1]
			vm.stack[n - 1] = vm.stack[n - 3]
			vm.stack[n - 3] = vm.stack[n - 2]
			vm.stack[n - 2] = top

		// Storage & CVT
		case 0x42: // WS
			val := _vm_pop(vm) or_return
			idx := _vm_pop(vm) or_return
			if idx >= 0 && int(idx) < len(vm.storage) {
				vm.storage[idx] = val
			}
		case 0x43: // RS
			idx := _vm_pop(vm) or_return
			val := vm.storage[idx] if idx >= 0 && int(idx) < len(vm.storage) else i32(0)
			_vm_push(vm, val) or_return
		case 0x44: // WCVTP
			val := _vm_pop(vm) or_return
			idx := _vm_pop(vm) or_return
			if idx >= 0 && int(idx) < len(vm.cvt) {
				vm.cvt[idx] = val
			}
		case 0x70: // WCVTF
			val := _vm_pop(vm) or_return
			idx := _vm_pop(vm) or_return
			if idx >= 0 && int(idx) < len(vm.cvt) {
				scale := (vm.ppem * 64.0) / f64(vm.units_per_em)
				vm.cvt[idx] = i32(math.round(f64(val) * scale))
			}
		case 0x45: // RCVT
			idx := _vm_pop(vm) or_return
			val := vm.cvt[idx] if idx >= 0 && int(idx) < len(vm.cvt) else i32(0)
			_vm_push(vm, val) or_return

		// Control flow & FDEF/CALL
		case 0x1B: // ELSE
			new_pc, ok := _skip_to_else_or_eif(code, pc, false)
			if !ok { return .Truncated_Data }
			pc = new_pc
		case 0x58: // IF
			cond := _vm_pop(vm) or_return
			if cond == 0 {
				new_pc, ok := _skip_to_else_or_eif(code, pc, true)
				if !ok { return .Truncated_Data }
				pc = new_pc
			}
		case 0x59: // EIF
		case 0x1C: // JMPR
			off := _vm_pop(vm) or_return
			target := (pc - 1) + int(off)
			if off <= 0 {
				if budget.back_jumps_remaining <= 0 {
					return .Step_Limit_Exceeded
				}
				budget.back_jumps_remaining -= 1
			}
			if target < 0 || target > len(code) { return .Offset_Overflow }
			pc = target
		case 0x78: // JROT
			off  := _vm_pop(vm) or_return
			cond := _vm_pop(vm) or_return
			if cond != 0 {
				target := (pc - 1) + int(off)
				if off <= 0 {
					if budget.back_jumps_remaining <= 0 { return .Step_Limit_Exceeded }
					budget.back_jumps_remaining -= 1
				}
				if target < 0 || target > len(code) { return .Offset_Overflow }
				pc = target
			}
		case 0x79: // JROF
			off  := _vm_pop(vm) or_return
			cond := _vm_pop(vm) or_return
			if cond == 0 {
				target := (pc - 1) + int(off)
				if off <= 0 {
					if budget.back_jumps_remaining <= 0 { return .Step_Limit_Exceeded }
					budget.back_jumps_remaining -= 1
				}
				if target < 0 || target > len(code) { return .Offset_Overflow }
				pc = target
			}
		case 0x2C: // FDEF
			fn_id := _vm_pop(vm) or_return
			end_pc, ok := _find_endf(code, pc)
			if !ok { return .Truncated_Data }
			if src != .GLYPH && fn_id >= 0 && int(fn_id) < len(vm.fdefs) {
				vm.fdefs[fn_id] = TT_Func_Def{
					defined = true,
					source  = src,
					start   = u32(pc),
					end     = u32(end_pc - 1),
				}
			}
			pc = end_pc
		case 0x2D: // ENDF
			return .None
		case 0x89: // IDEF
			_ = _vm_pop(vm) or_return
			end_pc, ok := _find_endf(code, pc)
			if !ok { return .Truncated_Data }
			pc = end_pc
		case 0x2B: // CALL
			fn_id := _vm_pop(vm) or_return
			_vm_call_func(vm, fn_id, 1, glyph_pts, end_pts, budget, depth) or_return
		case 0x2A: // LOOPCALL
			fn_id := _vm_pop(vm) or_return
			cnt   := _vm_pop(vm) or_return
			_vm_call_func(vm, fn_id, cnt, glyph_pts, end_pts, budget, depth) or_return

		// Logic & Math
		case 0x50: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a < b else 0) or_return
		case 0x51: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a <= b else 0) or_return
		case 0x52: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a > b else 0) or_return
		case 0x53: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a >= b else 0) or_return
		case 0x54: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a == b else 0) or_return
		case 0x55: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a != b else 0) or_return
		case 0x56: // ODD
			v := _vm_round(vm, _vm_pop(vm) or_return)
			_vm_push(vm, 1 if ((v >> 6) & 1) != 0 else 0) or_return
		case 0x57: // EVEN
			v := _vm_round(vm, _vm_pop(vm) or_return)
			_vm_push(vm, 1 if ((v >> 6) & 1) == 0 else 0) or_return
		case 0x5A: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a != 0 && b != 0 else 0) or_return
		case 0x5B: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a != 0 || b != 0 else 0) or_return
		case 0x5C: a := _vm_pop(vm) or_return; _vm_push(vm, 1 if a == 0 else 0) or_return
		case 0x60: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, i32(i64(a) + i64(b))) or_return
		case 0x61: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, i32(i64(a) - i64(b))) or_return
		case 0x62: // DIV (26.6)
			b := _vm_pop(vm) or_return
			a := _vm_pop(vm) or_return
			if b == 0 {
				_vm_push(vm, 0) or_return
			} else {
				_vm_push(vm, i32((i64(a) * 64) / i64(b))) or_return
			}
		case 0x63: // MUL (26.6)
			b := _vm_pop(vm) or_return
			a := _vm_pop(vm) or_return
			_vm_push(vm, i32((i64(a) * i64(b) + 32) >> 6)) or_return
		case 0x64: // ABS
			a := _vm_pop(vm) or_return
			_vm_push(vm, i32(abs(i64(a)))) or_return
		case 0x65: // NEG
			a := _vm_pop(vm) or_return
			_vm_push(vm, i32(-i64(a))) or_return
		case 0x66: // FLOOR
			a := _vm_pop(vm) or_return
			_vm_push(vm, a & ~i32(63)) or_return
		case 0x67: // CEILING
			a := _vm_pop(vm) or_return
			_vm_push(vm, i32((i64(a) + 63) & ~i64(63))) or_return
		case 0x68..=0x6B: // ROUND[0..3]
			a := _vm_pop(vm) or_return
			_vm_push(vm, _vm_round(vm, a)) or_return
		case 0x6C..=0x6F: // NROUND[0..3]
			a := _vm_pop(vm) or_return
			_vm_push(vm, a) or_return
		case 0x8B: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, max(a, b)) or_return
		case 0x8C: b := _vm_pop(vm) or_return; a := _vm_pop(vm) or_return; _vm_push(vm, min(a, b)) or_return

		// Measurements & Point movements
		case 0x4B: // MPPEM
			_vm_push(vm, i32(math.round(vm.ppem))) or_return
		case 0x4C: // MPS
			_vm_push(vm, i32(math.round(vm.ppem))) or_return
		case 0x88: // GETINFO
			sel := _vm_pop(vm) or_return
			res := i32(0)
			if (sel & 0x01) != 0 { res |= 35 } // TrueType engine version
			_vm_push(vm, res) or_return
		case 0x46, 0x47: // GC[0/1]
			idx := _vm_pop(vm) or_return
			_vm_push(vm, _vm_get_coord(vm, glyph_pts, vm.gs.zp2, idx, op == 0x47)) or_return
		case 0x48: // SCFS
			c := _vm_pop(vm) or_return
			idx := _vm_pop(vm) or_return
			cur := _vm_get_coord(vm, glyph_pts, vm.gs.zp2, idx, false)
			_vm_move_point(vm, glyph_pts, vm.gs.zp2, idx, c - cur)
		case 0x49, 0x4A: // MD[0/1]
			p1 := _vm_pop(vm) or_return
			p2 := _vm_pop(vm) or_return
			c1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p1, op == 0x49)
			c2 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, p2, op == 0x49)
			_vm_push(vm, c2 - c1) or_return
		case 0x2E, 0x2F: // MDAP[r]
			p := _vm_pop(vm) or_return
			if op == 0x2F {
				cur := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, p, false)
				_vm_move_point(vm, glyph_pts, vm.gs.zp0, p, _vm_round(vm, cur) - cur)
			} else {
				_vm_touch_point(vm, glyph_pts, vm.gs.zp0, p)
			}
			up := u32(max(p, 0))
			vm.gs.rp0, vm.gs.rp1 = up, up
		case 0x3E, 0x3F: // MIAP[r]
			cvt_idx := _vm_pop(vm) or_return
			p := _vm_pop(vm) or_return
			cvt_val := vm.cvt[cvt_idx] if cvt_idx >= 0 && int(cvt_idx) < len(vm.cvt) else i32(0)
			if vm.gs.zp0 == 0 {
				_vm_set_twilight_point(vm, p, cvt_val)
			}
			cur := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, p, false)
			target := _vm_round(vm, cvt_val) if op == 0x3F && abs(cvt_val - cur) <= vm.gs.control_value_cut_in else (
				_vm_round(vm, cur) if op == 0x3F else cvt_val)
			_vm_move_point(vm, glyph_pts, vm.gs.zp0, p, target - cur)
			up := u32(max(p, 0))
			vm.gs.rp0, vm.gs.rp1 = up, up
		case 0x3A, 0x3B: // MSIRP[m]
			dist := _vm_pop(vm) or_return
			p := _vm_pop(vm) or_return
			if vm.gs.zp1 == 0 {
				_vm_copy_point(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), 0, p)
			}
			c0 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), false)
			c1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, false)
			_vm_move_point(vm, glyph_pts, vm.gs.zp1, p, (c0 + dist) - c1)
			up := u32(max(p, 0))
			vm.gs.rp1 = vm.gs.rp0
			vm.gs.rp2 = up
			if op == 0x3B { vm.gs.rp0 = up }
		case 0x3C: // ALIGNRP
			cnt := clamp(int(vm.gs.loop_count), 0, 4096)
			vm.gs.loop_count = 1
			c0 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), false)
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				c1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, false)
				_vm_move_point(vm, glyph_pts, vm.gs.zp1, p, c0 - c1)
			}
		case 0x27: // ALIGNPTS
			p1 := _vm_pop(vm) or_return
			p2 := _vm_pop(vm) or_return
			c1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p1, false)
			c2 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, p2, false)
			avg := (c1 + c2) / 2
			_vm_move_point(vm, glyph_pts, vm.gs.zp1, p1, avg - c1)
			_vm_move_point(vm, glyph_pts, vm.gs.zp0, p2, avg - c2)
		case 0x29: // UTP
			p := _vm_pop(vm) or_return
			if pt, ok := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp0, p); ok {
				if vm.gs.freedom_x != 0 { pt.touched_x = false }
				if vm.gs.freedom_y != 0 { pt.touched_y = false }
			}
		case 0x80: // FLIPPT
			cnt := clamp(int(vm.gs.loop_count), 0, 4096)
			vm.gs.loop_count = 1
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				if pt, ok := _vm_get_pt_mut(vm, glyph_pts, 1, p); ok {
					pt.on_curve = !pt.on_curve
				}
			}
		case 0x81, 0x82: // FLIPRGON / FLIPRGOFF
			hi := _vm_pop(vm) or_return
			lo := _vm_pop(vm) or_return
			on := op == 0x81
			lo_c := max(int(lo), 0)
			hi_c := min(int(hi), len(glyph_pts) - 1)
			for idx := lo_c; idx <= hi_c; idx += 1 {
				glyph_pts[idx].on_curve = on
			}
		case 0x32, 0x33: // SHP[a]
			ref := i32(vm.gs.rp2) if op == 0x32 else i32(vm.gs.rp1)
			rz  := vm.gs.zp1 if op == 0x32 else vm.gs.zp0
			shift := _vm_get_coord(vm, glyph_pts, rz, ref, false) - _vm_get_coord(vm, glyph_pts, rz, ref, true)
			cnt := clamp(int(vm.gs.loop_count), 0, 4096)
			vm.gs.loop_count = 1
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				_vm_move_point(vm, glyph_pts, vm.gs.zp2, p, shift)
			}
		case 0x34, 0x35: // SHC[a]
			c_idx := _vm_pop(vm) or_return
			ref := i32(vm.gs.rp2) if op == 0x34 else i32(vm.gs.rp1)
			rz  := vm.gs.zp1 if op == 0x34 else vm.gs.zp0
			shift := _vm_get_coord(vm, glyph_pts, rz, ref, false) - _vm_get_coord(vm, glyph_pts, rz, ref, true)
			if vm.gs.zp2 == 1 && c_idx >= 0 && int(c_idx) < len(end_pts) {
				start := 0 if c_idx == 0 else int(end_pts[c_idx - 1]) + 1
				end   := min(int(end_pts[c_idx]), len(glyph_pts) - 1)
				for idx := start; idx <= end; idx += 1 {
					if i32(idx) != ref || rz != 1 {
						_vm_move_point(vm, glyph_pts, 1, i32(idx), shift)
					}
				}
			}
		case 0x36, 0x37: // SHZ[a]
			z := _vm_pop(vm) or_return
			ref := i32(vm.gs.rp2) if op == 0x36 else i32(vm.gs.rp1)
			rz  := vm.gs.zp1 if op == 0x36 else vm.gs.zp0
			shift := _vm_get_coord(vm, glyph_pts, rz, ref, false) - _vm_get_coord(vm, glyph_pts, rz, ref, true)
			if z == 1 {
				for idx in 0..<len(glyph_pts) {
					if i32(idx) != ref || rz != 1 {
						_vm_move_point(vm, glyph_pts, 1, i32(idx), shift)
					}
				}
			}
		case 0x38: // SHPIX
			d := _vm_pop(vm) or_return
			cnt := clamp(int(vm.gs.loop_count), 0, 4096)
			vm.gs.loop_count = 1
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				_vm_move_point(vm, glyph_pts, vm.gs.zp2, p, d)
			}
		case 0x39: // IP
			cnt := clamp(int(vm.gs.loop_count), 0, 4096)
			vm.gs.loop_count = 1
			o1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp1), true)
			o2 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, i32(vm.gs.rp2), true)
			c1 := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp1), false)
			c2 := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, i32(vm.gs.rp2), false)
			orig_span := i64(o2) - i64(o1)
			cur_span  := i64(c2) - i64(c1)
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				op_c := _vm_get_coord(vm, glyph_pts, vm.gs.zp2, p, true)
				cp_c := _vm_get_coord(vm, glyph_pts, vm.gs.zp2, p, false)
				target := cp_c
				if orig_span != 0 {
					target = i32(i64(c1) + ((i64(op_c) - i64(o1)) * cur_span) / orig_span)
				} else {
					target = i32(i64(c1) + (i64(op_c) - i64(o1)))
				}
				_vm_move_point(vm, glyph_pts, vm.gs.zp2, p, target - cp_c)
			}
		case 0x30, 0x31: // IUP[y/x]
			_vm_iup(glyph_pts, end_pts, op == 0x31)
		case 0xC0..=0xDF: // MDRP[abcde]
			p := _vm_pop(vm) or_return
			_vm_mdrp(vm, glyph_pts, op, p)
		case 0xE0..=0xFF: // MIRP[abcde]
			cvt_idx := _vm_pop(vm) or_return
			p := _vm_pop(vm) or_return
			_vm_mirp(vm, glyph_pts, op, p, cvt_idx)
		case 0x5D, 0x71, 0x72: // DELTAP1/2/3
			n := _vm_pop(vm) or_return
			cnt := clamp(int(n), 0, 4096)
			base := vm.gs.delta_base + (0 if op == 0x5D else (16 if op == 0x71 else 32))
			cur_ppem := i32(math.round(vm.ppem))
			for _ in 0..<cnt {
				p := _vm_pop(vm) or_return
				arg := _vm_pop(vm) or_return
				ppem_off := (arg >> 4) & 0xF
				if cur_ppem == base + ppem_off {
					step := (arg & 0xF) - 8
					if step >= 0 { step += 1 }
					delta := (step * 64) >> uint(vm.gs.delta_shift)
					_vm_move_point(vm, glyph_pts, vm.gs.zp0, p, delta)
				}
			}
		case 0x73, 0x74, 0x75: // DELTAC1/2/3
			n := _vm_pop(vm) or_return
			cnt := clamp(int(n), 0, 4096)
			base := vm.gs.delta_base + (0 if op == 0x73 else (16 if op == 0x74 else 32))
			cur_ppem := i32(math.round(vm.ppem))
			for _ in 0..<cnt {
				idx := _vm_pop(vm) or_return
				arg := _vm_pop(vm) or_return
				ppem_off := (arg >> 4) & 0xF
				if cur_ppem == base + ppem_off && idx >= 0 && int(idx) < len(vm.cvt) {
					step := (arg & 0xF) - 8
					if step >= 0 { step += 1 }
					delta := (step * 64) >> uint(vm.gs.delta_shift)
					vm.cvt[idx] += delta
				}
			}

		case:
			// Unknown/unimplemented opcodes consume no extra operands cleanly? Return unsupported?
			// Better: return .Unsupported_Format rather than corrupting pc.
			return .Unsupported_Format
		}
	}
	return .None
}

// -----------------------------------------------------------------------------
// VM Helpers
// -----------------------------------------------------------------------------

@(private="file", require_results)
_vm_push :: proc(vm: ^TT_VM, val: i32) -> Font_Error {
	if len(vm.stack) >= vm.stack_cap {
		return .Stack_Overflow
	}
	if _, err := append(&vm.stack, val); err != nil {
		return .Out_Of_Budget
	}
	return .None
}

@(private="file", require_results)
_vm_pop :: proc(vm: ^TT_VM) -> (i32, Font_Error) {
	if len(vm.stack) == 0 {
		return 0, .Stack_Underflow
	}
	v := vm.stack[len(vm.stack) - 1]
	pop(&vm.stack)
	return v, .None
}

@(private="file", require_results)
_vm_peek :: proc(vm: ^TT_VM, depth_from_top: int) -> (i32, Font_Error) {
	if depth_from_top < 0 || depth_from_top >= len(vm.stack) {
		return 0, .Stack_Underflow
	}
	return vm.stack[len(vm.stack) - 1 - depth_from_top], .None
}

@(private="file")
_vm_call_func :: proc(
	vm: ^TT_VM,
	fn_id: i32,
	count: i32,
	glyph_pts: []TT_Point,
	end_pts: []u16,
	budget: ^TT_VM_Budget,
	depth: int,
) -> Font_Error {
	if fn_id < 0 || int(fn_id) >= len(vm.fdefs) {
		return .Invalid_Index
	}
	fdef := vm.fdefs[fn_id]
	if !fdef.defined {
		return .Invalid_Index
	}
	src_bytes := vm.fpgm if fdef.source == .FPGM else vm.prep
	if int(fdef.end) > len(src_bytes) || fdef.start > fdef.end {
		return .Offset_Overflow
	}
	body := src_bytes[fdef.start:fdef.end]
	iters := max(int(count), 0)
	for _ in 0..<iters {
		if budget.steps_remaining <= 0 {
			return .Step_Limit_Exceeded
		}
		_tt_vm_exec(vm, body, fdef.source, glyph_pts, end_pts, budget, depth + 1) or_return
	}
	return .None
}

@(private="file")
_opcode_immediate_len :: proc(code: []byte, pc: int, op: u8) -> (skip: int, ok: bool) {
	switch op {
	case 0xB0..=0xB7: return int(op - 0xB0) + 1, true
	case 0xB8..=0xBF: return (int(op - 0xB8) + 1) * 2, true
	case 0x40:
		if pc >= len(code) { return 0, false }
		return 1 + int(code[pc]), true
	case 0x41:
		if pc >= len(code) { return 0, false }
		return 1 + int(code[pc]) * 2, true
	}
	return 0, true
}

@(private="file")
_skip_to_else_or_eif :: proc(code: []byte, start_pc: int, stop_at_else: bool) -> (int, bool) {
	pc := start_pc
	nesting := 1
	for pc < len(code) {
		op := code[pc]
		pc += 1
		skip, ok := _opcode_immediate_len(code, pc, op)
		if !ok || pc + skip > len(code) {
			return 0, false
		}
		pc += skip
		if op == 0x58 {
			nesting += 1
		} else if op == 0x1B && nesting == 1 && stop_at_else {
			return pc, true
		} else if op == 0x59 {
			nesting -= 1
			if nesting == 0 {
				return pc, true
			}
		}
	}
	return 0, false
}

@(private="file")
_find_endf :: proc(code: []byte, start_pc: int) -> (int, bool) {
	pc := start_pc
	for pc < len(code) {
		op := code[pc]
		pc += 1
		skip, ok := _opcode_immediate_len(code, pc, op)
		if !ok || pc + skip > len(code) {
			return 0, false
		}
		pc += skip
		if op == 0x2D {
			return pc, true
		}
	}
	return 0, false
}

@(private="file")
_norm_f2dot14 :: proc "contextless" (x, y: i32) -> (i32, i32) {
	fx := f64(x)
	fy := f64(y)
	len := math.hypot(fx, fy)
	if len <= 0 {
		return 0x4000, 0
	}
	return i32(math.round((fx / len) * 16384.0)), i32(math.round((fy / len) * 16384.0))
}

@(private="file")
_vm_get_pt_mut :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, zone: u8, idx: i32) -> (^TT_Point, bool) {
	if idx < 0 {
		return nil, false
	}
	if zone == 0 {
		if int(idx) >= len(vm.twilight) { return nil, false }
		return &vm.twilight[idx], true
	}
	if int(idx) >= len(glyph_pts) { return nil, false }
	return &glyph_pts[idx], true
}

@(private="file")
_vm_unit_vec :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, z1: u8, p1: i32, z2: u8, p2: i32, perp: bool, orig: bool) -> (i32, i32) {
	pt1, ok1 := _vm_get_pt_mut(vm, glyph_pts, z1, p1)
	pt2, ok2 := _vm_get_pt_mut(vm, glyph_pts, z2, p2)
	if !ok1 || !ok2 {
		return 0x4000, 0
	}
	dx := f64(pt1.ox - pt2.ox) if orig else f64(pt1.x - pt2.x)
	dy := f64(pt1.oy - pt2.oy) if orig else f64(pt1.y - pt2.y)
	if perp {
		dx, dy = -dy, dx
	}
	len := math.hypot(dx, dy)
	if len <= 0 {
		return 0x4000, 0
	}
	return i32(math.round((dx / len) * 16384.0)), i32(math.round((dy / len) * 16384.0))
}

@(private="file")
_vm_get_coord :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, zone: u8, idx: i32, orig: bool) -> i32 {
	pt, ok := _vm_get_pt_mut(vm, glyph_pts, zone, idx)
	if !ok {
		return 0
	}
	px := vm.gs.dual_x if orig else vm.gs.proj_x
	py := vm.gs.dual_y if orig else vm.gs.proj_y
	x := i64(pt.ox) if orig else i64(pt.x)
	y := i64(pt.oy) if orig else i64(pt.y)
	return i32((x * i64(px) + y * i64(py) + 0x2000) >> 14)
}

@(private="file")
_vm_touch_point :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, zone: u8, idx: i32) {
	pt, ok := _vm_get_pt_mut(vm, glyph_pts, zone, idx)
	if !ok { return }
	if vm.gs.freedom_x != 0 { pt.touched_x = true }
	if vm.gs.freedom_y != 0 { pt.touched_y = true }
}

@(private="file")
_vm_move_point :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, zone: u8, idx: i32, dist: i32) {
	pt, ok := _vm_get_pt_mut(vm, glyph_pts, zone, idx)
	if !ok { return }
	dot := i64(vm.gs.proj_x) * i64(vm.gs.freedom_x) + i64(vm.gs.proj_y) * i64(vm.gs.freedom_y)
	if dot == 0 { return }
	if vm.gs.freedom_x != 0 {
		pt.x += i32((i64(dist) * i64(vm.gs.freedom_x) * 0x4000) / dot)
		pt.touched_x = true
	}
	if vm.gs.freedom_y != 0 {
		pt.y += i32((i64(dist) * i64(vm.gs.freedom_y) * 0x4000) / dot)
		pt.touched_y = true
	}
}

@(private="file")
_vm_set_twilight_point :: proc "contextless" (vm: ^TT_VM, idx: i32, coord: i32) {
	if idx < 0 || int(idx) >= len(vm.twilight) { return }
	x := i32((i64(coord) * i64(vm.gs.freedom_x) + 0x2000) >> 14)
	y := i32((i64(coord) * i64(vm.gs.freedom_y) + 0x2000) >> 14)
	vm.twilight[idx].ox, vm.twilight[idx].oy = x, y
	vm.twilight[idx].x, vm.twilight[idx].y   = x, y
}

@(private="file")
_vm_copy_point :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, sz: u8, sp: i32, dz: u8, dp: i32) {
	src, ok1 := _vm_get_pt_mut(vm, glyph_pts, sz, sp)
	dst, ok2 := _vm_get_pt_mut(vm, glyph_pts, dz, dp)
	if !ok1 || !ok2 { return }
	dst.x, dst.y   = src.x, src.y
	dst.ox, dst.oy = src.ox, src.oy
}

@(private="file")
_vm_isect :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, p, a0, a1, b0, b1: i32) {
	pa0, ok1 := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp1, a0)
	pa1, ok2 := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp1, a1)
	pb0, ok3 := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp0, b0)
	pb1, ok4 := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp0, b1)
	dst, ok5 := _vm_get_pt_mut(vm, glyph_pts, vm.gs.zp2, p)
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 { return }

	dax := f64(pa1.x - pa0.x)
	day := f64(pa1.y - pa0.y)
	dbx := f64(pb1.x - pb0.x)
	dby := f64(pb1.y - pb0.y)
	denom := dax * dby - day * dbx
	if abs(denom) < 1e-9 {
		dst.x = i32((i64(pa0.x) + i64(pa1.x) + i64(pb0.x) + i64(pb1.x)) / 4)
		dst.y = i32((i64(pa0.y) + i64(pa1.y) + i64(pb0.y) + i64(pb1.y)) / 4)
	} else {
		rx := f64(pb0.x - pa0.x)
		ry := f64(pb0.y - pa0.y)
		t := (rx * dby - ry * dbx) / denom
		dst.x = i32(math.round(f64(pa0.x) + t * dax))
		dst.y = i32(math.round(f64(pa0.y) + t * day))
	}
	dst.touched_x = true
	dst.touched_y = true
}

@(private="file")
_vm_set_super_round :: proc "contextless" (vm: ^TT_VM, val: i32, s45: bool) {
	vm.gs.round_state = .Super_45 if s45 else .Super
	unit := i32(45) if s45 else i32(64)
	switch (val >> 6) & 3 {
	case 0: vm.gs.round_period = unit / 2
	case 1: vm.gs.round_period = unit
	case 2: vm.gs.round_period = unit * 2
	case 3: vm.gs.round_period = unit
	}
	switch (val >> 4) & 3 {
	case 0: vm.gs.round_phase = 0
	case 1: vm.gs.round_phase = vm.gs.round_period / 4
	case 2: vm.gs.round_phase = vm.gs.round_period / 2
	case 3: vm.gs.round_phase = (vm.gs.round_period * 3) / 4
	}
	thr := val & 0xF
	if thr == 0 {
		vm.gs.round_threshold = vm.gs.round_period - 1
	} else {
		vm.gs.round_threshold = ((thr - 4) * vm.gs.round_period) / 8
	}
}

@(private="file")
_vm_round :: proc "contextless" (vm: ^TT_VM, v: i32) -> i32 {
	if vm.gs.round_state == .Off || v == 0 {
		return v
	}
	sign := i64(1)
	av := i64(v)
	if av < 0 {
		sign = -1
		av = -av
	}
	res: i64
	switch vm.gs.round_state {
	case .Half_Grid:    res = (av & ~i64(63)) + 32
	case .Grid:         res = (av + 32) & ~i64(63)
	case .Double_Grid:  res = (av + 16) & ~i64(31)
	case .Down_To_Grid: res = av & ~i64(63)
	case .Up_To_Grid:   res = (av + 63) & ~i64(63)
	case .Off:          res = av
	case .Super, .Super_45:
		p := i64(max(vm.gs.round_period, i32(1)))
		res = ((av - i64(vm.gs.round_phase) + i64(vm.gs.round_threshold)) / p) * p + i64(vm.gs.round_phase)
		if res < 0 { res = 0 }
	}
	return i32(res * sign)
}

@(private="file")
_vm_mdrp :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, op: u8, p: i32) {
	if vm.gs.zp0 == 0 && vm.gs.zp1 == 0 {
		_vm_copy_point(vm, glyph_pts, 0, i32(vm.gs.rp0), 0, p)
	}
	dist := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, true) - _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), true)
	if abs(dist - vm.gs.single_width_value) < vm.gs.single_width_cut_in {
		dist = vm.gs.single_width_value if dist >= 0 else -vm.gs.single_width_value
	}
	if (op & 0x04) != 0 { dist = _vm_round(vm, dist) }
	if (op & 0x08) != 0 {
		if dist >= 0 { dist = max(dist, vm.gs.min_distance) }
		else         { dist = min(dist, -vm.gs.min_distance) }
	}
	cur := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, false)
	ref := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), false)
	_vm_move_point(vm, glyph_pts, vm.gs.zp1, p, (ref + dist) - cur)
	up := u32(max(p, 0))
	vm.gs.rp1 = vm.gs.rp0
	vm.gs.rp2 = up
	if (op & 0x10) != 0 { vm.gs.rp0 = up }
}

@(private="file")
_vm_mirp :: proc "contextless" (vm: ^TT_VM, glyph_pts: []TT_Point, op: u8, p, cvt_idx: i32) {
	cvt_dist := vm.cvt[cvt_idx] if cvt_idx >= 0 && int(cvt_idx) < len(vm.cvt) else i32(0)
	if abs(cvt_dist - vm.gs.single_width_value) < vm.gs.single_width_cut_in {
		cvt_dist = vm.gs.single_width_value if cvt_dist >= 0 else -vm.gs.single_width_value
	}
	if vm.gs.zp1 == 0 {
		_vm_copy_point(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), 0, p)
	}
	orig_dist := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, true) - _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), true)
	if vm.gs.auto_flip && ((orig_dist < 0) != (cvt_dist < 0)) {
		cvt_dist = -cvt_dist
	}
	dist := cvt_dist
	if (op & 0x04) != 0 {
		if abs(orig_dist - cvt_dist) >= vm.gs.control_value_cut_in {
			dist = orig_dist
		}
		dist = _vm_round(vm, dist)
	}
	if (op & 0x08) != 0 {
		if orig_dist >= 0 { dist = max(dist, vm.gs.min_distance) }
		else              { dist = min(dist, -vm.gs.min_distance) }
	}
	cur := _vm_get_coord(vm, glyph_pts, vm.gs.zp1, p, false)
	ref := _vm_get_coord(vm, glyph_pts, vm.gs.zp0, i32(vm.gs.rp0), false)
	_vm_move_point(vm, glyph_pts, vm.gs.zp1, p, (ref + dist) - cur)
	up := u32(max(p, 0))
	vm.gs.rp1 = vm.gs.rp0
	vm.gs.rp2 = up
	if (op & 0x10) != 0 { vm.gs.rp0 = up }
}

@(private="file")
_vm_iup :: proc "contextless" (pts: []TT_Point, end_pts: []u16, is_x: bool) {
	if len(pts) == 0 || len(end_pts) == 0 {
		return
	}
	start := 0
	for ep in end_pts {
		end := min(int(ep), len(pts) - 1)
		if end < start {
			break
		}
		// Collect touched indices in this contour; interpolate untouched points between neighbors.
		first_touched := -1
		for i := start; i <= end; i += 1 {
			touched := pts[i].touched_x if is_x else pts[i].touched_y
			if touched {
				first_touched = i
				break
			}
		}
		if first_touched >= 0 {
			prev_t := first_touched
			for k := 1; k <= (end - start + 1); k += 1 {
				cur := start + ((first_touched - start + k) % (end - start + 1))
				touched := pts[cur].touched_x if is_x else pts[cur].touched_y
				if touched {
					_iup_span(pts, start, end, prev_t, cur, is_x)
					prev_t = cur
				}
			}
		}
		start = end + 1
	}
}

@(private="file")
_iup_span :: proc "contextless" (pts: []TT_Point, start, end, t1, t2: int, is_x: bool) {
	if t1 == t2 {
		// Single touched point shifts the whole contour identically.
		delta := (pts[t1].x - pts[t1].ox) if is_x else (pts[t1].y - pts[t1].oy)
		for i := start; i <= end; i += 1 {
			if i == t1 { continue }
			if is_x { pts[i].x = pts[i].ox + delta }
			else    { pts[i].y = pts[i].oy + delta }
		}
		return
	}

	o1 := pts[t1].ox if is_x else pts[t1].oy
	o2 := pts[t2].ox if is_x else pts[t2].oy
	c1 := pts[t1].x  if is_x else pts[t1].y
	c2 := pts[t2].x  if is_x else pts[t2].y

	lo_o, hi_o := min(o1, o2), max(o1, o2)
	d1, d2 := c1 - o1, c2 - o2
	d_lo := d1 if o1 <= o2 else d2
	d_hi := d2 if o1 <= o2 else d1

	cnt := end - start + 1
	idx := (t1 - start + 1) % cnt
	scale := i64(c2) - i64(c1)
	span  := i64(o2) - i64(o1)
	for start + idx != t2 {
		p := &pts[start + idx]
		orig := p.ox if is_x else p.oy
		new_val := orig
		if orig <= lo_o {
			new_val = i32(i64(orig) + i64(d_lo))
		} else if orig >= hi_o {
			new_val = i32(i64(orig) + i64(d_hi))
		} else if span != 0 {
			// Linear interpolation between touched points
			new_val = i32(i64(c1) + ((i64(orig) - i64(o1)) * scale) / span)
		}
		if is_x { p.x = new_val }
		else    { p.y = new_val }
		idx = (idx + 1) % cnt
	}
}
