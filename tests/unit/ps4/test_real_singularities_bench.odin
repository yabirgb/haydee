package tests_ps4

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import pdf "../../../src/pdf"
import ps4 "../../../src/ps4"

@(private)
Real_PS4_Stream :: struct {
	source: []u8,
	domain: []f64,
	rng:    []f64,
}

@(private)
resolve_pdf_obj :: proc(doc: ^pdf.Document, obj: pdf.Object, owned: ^[dynamic]pdf.Object) -> (pdf.Object, pdf.Obj_Ref, bool) {
	if ref, is_ref := pdf.obj_as_ref(obj); is_ref {
		resolved, err := pdf.resolve_object(doc, ref)
		if err != .None {
			return nil, {}, false
		}
		append(owned, resolved)
		return resolved, ref, true
	}
	return obj, {}, true
}

@(private)
extract_f64_array :: proc(doc: ^pdf.Document, dict: pdf.Dict, key: string, owned: ^[dynamic]pdf.Object) -> ([]f64, bool) {
	raw_obj, has_key := pdf.dict_get(dict, key)
	if !has_key {
		return nil, false
	}
	obj, _, ok := resolve_pdf_obj(doc, raw_obj, owned)
	if !ok {
		return nil, false
	}
	arr, is_arr := obj.(pdf.Array)
	if !is_arr || len(arr.items) == 0 {
		return nil, false
	}
	out := make([]f64, len(arr.items))
	for item, i in arr.items {
		elem, _, ok_e := resolve_pdf_obj(doc, item, owned)
		if !ok_e {
			delete(out)
			return nil, false
		}
		val, ok_num := pdf.obj_as_f64(elem)
		if !ok_num {
			delete(out)
			return nil, false
		}
		out[i] = val
	}
	return out, true
}

@(private)
extract_ps4_from_fn_obj :: proc(doc: ^pdf.Document, fn_obj: pdf.Object, owned: ^[dynamic]pdf.Object, out: ^[dynamic]Real_PS4_Stream) {
	resolved, owner, ok := resolve_pdf_obj(doc, fn_obj, owned)
	if !ok {
		return
	}
	switch v in resolved {
	case pdf.Stream_Ref:
		ft, has_ft := pdf.dict_get_int(v.dict, "FunctionType")
		if !has_ft || ft != 4 {
			return
		}
		dom, ok_dom := extract_f64_array(doc, v.dict, "Domain", owned)
		if !ok_dom {
			return
		}
		rng, ok_rng := extract_f64_array(doc, v.dict, "Range", owned)
		if !ok_rng {
			delete(dom)
			return
		}
		src, serr := pdf.read_stream_decoded(doc, v, owner)
		if serr != .None {
			delete(dom)
			delete(rng)
			return
		}
		append(out, Real_PS4_Stream{source = src, domain = dom, rng = rng})
	case pdf.Array:
		for item in v.items {
			extract_ps4_from_fn_obj(doc, item, owned, out)
		}
	case bool, i64, f64, pdf.Name, pdf.Pdf_String, pdf.Dict, pdf.Obj_Ref:
	}
}

@(private)
extract_ps4_from_shading_obj :: proc(doc: ^pdf.Document, sh_obj: pdf.Object, owned: ^[dynamic]pdf.Object, out: ^[dynamic]Real_PS4_Stream) {
	resolved, _, ok := resolve_pdf_obj(doc, sh_obj, owned)
	if !ok {
		return
	}
	dict: pdf.Dict
	switch v in resolved {
	case pdf.Dict:
		dict = v
	case pdf.Stream_Ref:
		dict = v.dict
	case bool, i64, f64, pdf.Name, pdf.Pdf_String, pdf.Array, pdf.Obj_Ref:
		return
	}
	if fn_obj, has_fn := pdf.dict_get(dict, "Function"); has_fn {
		extract_ps4_from_fn_obj(doc, fn_obj, owned, out)
	}
}

@(private)
collect_from_resources :: proc(
	doc: ^pdf.Document,
	res_obj: pdf.Object,
	owned: ^[dynamic]pdf.Object,
	visited: ^[dynamic]u64,
	out: ^[dynamic]Real_PS4_Stream,
) {
	resolved, _, ok_res := resolve_pdf_obj(doc, res_obj, owned)
	if !ok_res {
		return
	}
	res_dict, is_res_dict := resolved.(pdf.Dict)
	if !is_res_dict {
		return
	}

	if sh_entry, has_sh := pdf.dict_get(res_dict, "Shading"); has_sh {
		sh_map_obj, _, ok_sm := resolve_pdf_obj(doc, sh_entry, owned)
		if ok_sm {
			if sh_dict, is_d := sh_map_obj.(pdf.Dict); is_d {
				for entry in sh_dict.entries {
					extract_ps4_from_shading_obj(doc, entry.value, owned, out)
				}
			}
		}
	}

	if pat_entry, has_pat := pdf.dict_get(res_dict, "Pattern"); has_pat {
		pat_map_obj, _, ok_pm := resolve_pdf_obj(doc, pat_entry, owned)
		if ok_pm {
			if pat_dict, is_d := pat_map_obj.(pdf.Dict); is_d {
				for entry in pat_dict.entries {
					p_obj, _, ok_p := resolve_pdf_obj(doc, entry.value, owned)
					if !ok_p {
						continue
					}
					if p_dict, is_pd := p_obj.(pdf.Dict); is_pd {
						if p_sh, has_psh := pdf.dict_get(p_dict, "Shading"); has_psh {
							extract_ps4_from_shading_obj(doc, p_sh, owned, out)
						}
					}
				}
			}
		}
	}

	if xo_entry, has_xo := pdf.dict_get(res_dict, "XObject"); has_xo {
		xo_map_obj, _, ok_xm := resolve_pdf_obj(doc, xo_entry, owned)
		if ok_xm {
			if xo_dict, is_xd := xo_map_obj.(pdf.Dict); is_xd {
				for entry in xo_dict.entries {
					if ref, is_ref := pdf.obj_as_ref(entry.value); is_ref {
						key := (u64(ref.num) << 16) | u64(ref.gen)
						already := false
						for v in visited^ {
							if v == key {
								already = true
								break
							}
						}
						if already {
							continue
						}
						append(visited, key)
					}
					x_obj, _, ok_x := resolve_pdf_obj(doc, entry.value, owned)
					if !ok_x {
						continue
					}
					if x_stm, is_stm := x_obj.(pdf.Stream_Ref); is_stm {
						if sub_res, has_sr := pdf.dict_get(x_stm.dict, "Resources"); has_sr {
							collect_from_resources(doc, sub_res, owned, visited, out)
						}
					}
				}
			}
		}
	}
}

@(private)
collect_page0_ps4_streams :: proc(t: ^testing.T, pdf_path: string) -> []Real_PS4_Stream {
	doc, derr := pdf.open_file(pdf_path)
	testing.expect_value(t, derr, pdf.Error.None)
	defer pdf.close(&doc)

	page, perr := pdf.get_page(&doc, 0)
	testing.expect_value(t, perr, pdf.Error.None)
	defer pdf.free_page_info(&page)

	owned := make([dynamic]pdf.Object, 0, 32)
	visited := make([dynamic]u64, 0, 16)
	defer {
		for &o in owned {
			pdf.free_object(&o)
		}
		delete(owned)
		delete(visited)
	}

	out := make([dynamic]Real_PS4_Stream, 0, 4)
	collect_from_resources(&doc, page.resources, &owned, &visited, &out)
	return out[:]
}

@(test)
test_benchmark_real_singularidad_ps4_pdfs :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		path: string,
	}
	cases := []Case{
		{"oraculo", "/tmp/pdf-arena/out/singularidad_oraculo.pdf"},
		{"firmamento", "/tmp/pdf-arena/out/singularidad_firmamento.pdf"},
		{"enigma", "/tmp/pdf-arena/out/singularidad_enigma.pdf"},
	}

	found_any := false
	opts_t1 := ps4.DEFAULT_COMPILE_OPTIONS
	opts_t1.enable_jit = false
	sc1, sc2: ps4.Eval_Scratch
	defer {
		ps4.eval_scratch_destroy(&sc1)
		ps4.eval_scratch_destroy(&sc2)
	}

	for c in cases {
		if !os.exists(c.path) {
			continue
		}
		found_any = true

		streams := collect_page0_ps4_streams(t, c.path)
		defer {
			for s in streams {
				delete(s.source)
				delete(s.domain)
				delete(s.rng)
			}
			delete(streams)
		}
		testing.expect(t, len(streams) > 0)

		for s, s_idx in streams {
			m := len(s.domain) / 2
			k := len(s.rng) / 2
			testing.expect(t, m > 0 && k > 0)

			tc1_0 := time.tick_now()
			fn_t1, e1 := ps4.compile(s.source, s.domain, s.rng, opts_t1)
			dt_c1 := time.tick_since(tc1_0)
			defer ps4.destroy(&fn_t1)
			testing.expect_value(t, e1, ps4.Compile_Error.None)

			tc2_0 := time.tick_now()
			fn_t2, e2 := ps4.compile(s.source, s.domain, s.rng)
			dt_c2 := time.tick_since(tc2_0)
			defer ps4.destroy(&fn_t2)
			testing.expect_value(t, e2, ps4.Compile_Error.None)

			ast, aerr := ps4.parse_program(s.source)
			defer ps4.destroy_ast(&ast)
			testing.expect_value(t, aerr, ps4.Compile_Error.None)

			SAMPLES :: 64
			SAMPLES_BENCH :: 1024
			inp := make([]f64, SAMPLES * m)
			out_t1 := make([]f64, SAMPLES * k)
			inp_big := make([]f64, SAMPLES_BENCH * m)
			out_t2_big := make([]f64, SAMPLES_BENCH * k)
			out_mt_big := make([]f64, SAMPLES_BENCH * k)
			defer {
				delete(inp)
				delete(out_t1)
				delete(inp_big)
				delete(out_t2_big)
				delete(out_mt_big)
			}

			for i in 0 ..< SAMPLES {
				gx := i % 8
				gy := i / 8
				for ch in 0 ..< m {
					lo := s.domain[2 * ch]
					hi := s.domain[2 * ch + 1]
					coord := (f64(gx) + 0.5) / 8.0 if ch % 2 == 0 else (f64(gy) + 0.5) / 8.0
					inp[i*m + ch] = lo + (hi - lo) * coord
				}
			}
			for i in 0 ..< SAMPLES_BENCH {
				base := i % SAMPLES
				for ch in 0 ..< m {
					inp_big[i*m + ch] = inp[base*m + ch]
				}
			}

			t0 := time.tick_now()
			testing.expect_value(t, ps4.eval_batch(&fn_t1, inp, out_t1, &sc1), ps4.Eval_Error.None)
			dt_t1 := time.tick_since(t0)

			// One 16-sample warmup so JIT RX pages are faulted in before measuring 1c steady-state
			warm_out := make([]f64, 16 * k)
			defer delete(warm_out)
			testing.expect_value(t, ps4.eval_batch(&fn_t2, inp[:16*m], warm_out, &sc2), ps4.Eval_Error.None)

			t1 := time.tick_now()
			testing.expect_value(t, ps4.eval_batch(&fn_t2, inp_big, out_t2_big, &sc2), ps4.Eval_Error.None)
			dt_t2 := time.tick_since(t1)

			dt_mt, mt_err := run_eval_multicore(&fn_t2, inp_big, out_mt_big, 8, m, k)
			testing.expect_value(t, mt_err, ps4.Eval_Error.None)

			// Verify bit-for-bit parity against Tier-1 SIMD across all samples
			for i in 0 ..< SAMPLES_BENCH {
				base := i % SAMPLES
				for ch in 0 ..< k {
					testing.expect_value(t, transmute(u64)out_t2_big[i*k + ch], transmute(u64)out_t1[base*k + ch])
					testing.expect_value(t, transmute(u64)out_mt_big[i*k + ch], transmute(u64)out_t1[base*k + ch])
				}
			}

			// Spot-check exact ISO 32000-1 reference parity on 8 spread samples
			ref_out := make([]f64, k)
			defer delete(ref_out)
			for idx in 0 ..< 8 {
				si := idx * 8 + (idx % 8)
				testing.expect_value(t, ps4.eval_reference(&ast, s.domain, s.rng, inp[si*m : si*m+m], ref_out), ps4.Eval_Error.None)
				for ch in 0 ..< k {
					testing.expect_value(t, transmute(u64)out_t2_big[si*k + ch], transmute(u64)ref_out[ch])
				}
			}

			scale_1m :: 1_000_000.0 / 1000.0
			fmt.printf("[REAL-BENCH] %s#%d(bytes=%d, tokens=%d, instrs=%d, blocks=%d, m=%d, k=%d, nT1=%d, nT2=%d): cT1=%.2fms cT2=%.2fms | eT1=%.3fms eT2=%.3fms eT2_8c=%.3fms (jit=%v,lanes=%d,kb=%d,phys=%d) | 1M_1c=%.2fs 1M_8c=%.2fs\n",
				c.name, s_idx, len(s.source), fn_t2.ast_token_count, len(fn_t2.instrs), len(fn_t2.blocks), m, k, SAMPLES, SAMPLES_BENCH,
				time.duration_milliseconds(dt_c1), time.duration_milliseconds(dt_c2),
				time.duration_milliseconds(dt_t1), time.duration_milliseconds(dt_t2), time.duration_milliseconds(dt_mt),
				fn_t2.jit.active, fn_t2.jit.vec_lanes, fn_t2.jit.code_len / 1024, fn_t2.num_phys_regs,
				(time.duration_milliseconds(dt_t2) / f64(SAMPLES_BENCH)) * scale_1m,
				(time.duration_milliseconds(dt_mt) / f64(SAMPLES_BENCH)) * scale_1m)
		}
	}

	if !found_any {
		fmt.println("[REAL-BENCH] skipped: no /tmp/pdf-arena/out/singularidad_{oraculo,firmamento,enigma}.pdf present")
	}
}
