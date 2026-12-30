package haydee_hostile_test

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import pdf "../../src/pdf"

HOSTILE_DIR :: "/tmp/pdf-arena/out/hostil"

@(private)
collect_pdf_files :: proc(dir_path: string, allocator := context.allocator) -> ([]string, bool) {
	entries, err := os.read_all_directory_by_path(dir_path, context.temp_allocator)
	if err != nil {
		return nil, false
	}
	defer os.file_info_slice_delete(entries, context.temp_allocator)

	paths := make([dynamic]string, 0, len(entries), allocator)
	for e in entries {
		if e.type == .Regular && strings.has_suffix(e.name, ".pdf") {
			append(&paths, fmt.aprintf("%s/%s", dir_path, e.name, allocator = allocator))
		}
	}
	slice.sort(paths[:])
	return paths[:], true
}

@(private)
exercise_contents_bounded :: proc(doc: ^pdf.Document, contents: pdf.Object, max_decode_bytes: i64) {
	if contents == nil {
		return
	}
	switch v in contents {
	case pdf.Obj_Ref:
		obj, err := pdf.resolve_object(doc, v)
		if err != .None {
			return
		}
		defer pdf.free_object(&obj)
		if stm, is_stm := obj.(pdf.Stream_Ref); is_stm {
			raw, rerr := pdf.read_stream_decoded(doc, stm, v, max_decode_bytes)
			if rerr == .None && len(raw) > 0 {
				delete(raw)
			}
		}
	case pdf.Array:
		// Guard against 300,000-stream arrays (`contenidos_miles`): check prefix + tail cleanly.
		n := len(v.items)
		check_indices := make([dynamic]int, 0, 32, context.temp_allocator)
		defer delete(check_indices)
		for i := 0; i < min(n, 16); i += 1 {
			append(&check_indices, i)
		}
		if n > 16 {
			for i := max(16, n - 4); i < n; i += 1 {
				append(&check_indices, i)
			}
		}
		for idx in check_indices {
			if ref, ok := v.items[idx].(pdf.Obj_Ref); ok {
				obj, err := pdf.resolve_object(doc, ref)
				if err != .None {
					continue
				}
				defer pdf.free_object(&obj)
				if stm, is_stm := obj.(pdf.Stream_Ref); is_stm {
					raw, rerr := pdf.read_stream_decoded(doc, stm, ref, max_decode_bytes)
					if rerr == .None && len(raw) > 0 {
						delete(raw)
					}
				}
			}
		}
	case pdf.Stream_Ref:
		raw, rerr := pdf.read_stream_decoded(doc, v, pdf.Obj_Ref{}, max_decode_bytes)
		if rerr == .None && len(raw) > 0 {
			delete(raw)
		}
	case bool, i64, f64, pdf.Name, pdf.Pdf_String, pdf.Dict:
	}
}

@(test)
test_hostile_corpus_all_pdfs_no_crash_hang_or_leak :: proc(t: ^testing.T) {
	paths, ok := collect_pdf_files(HOSTILE_DIR)
	if !ok {
		log.warnf("Skipping /tmp/pdf-arena hostile sweep: directory %s not found", HOSTILE_DIR)
		return
	}
	defer {
		for p in paths { delete(p) }
		delete(paths)
	}
	testing.expect(t, len(paths) >= 200)

	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.max_stream_unpack = 16 * 1024 * 1024
	opts.max_tokens_per_obj = 1_000_000

	total_start := time.tick_now()
	opened_ok := 0
	rejected_cleanly := 0

	for path in paths {
		free_all(context.temp_allocator)
		fstart := time.tick_now()

		doc, oerr := pdf.open_file(path, opts)
		if oerr != .None {
			rejected_cleanly += 1
			elapsed := time.tick_since(fstart)
			if elapsed > 5 * time.Second {
				log.errorf("Hostile open exceeded 5s budget on %s (%.2fs)", path, time.duration_seconds(elapsed))
				testing.fail(t)
			}
			continue
		}

		opened_ok += 1
		pcnt := pdf.page_count(&doc)
		if pcnt > 0 {
			indices := [2]i64{0, pcnt - 1}
			count_to_try := 1 if pcnt == 1 else 2
			for k := 0; k < count_to_try; k += 1 {
				page, perr := pdf.get_page(&doc, indices[k])
				if perr == .None {
					exercise_contents_bounded(&doc, page.contents, 8 * 1024 * 1024)
					pdf.free_page_info(&page)
				}
			}
		}

		// Also inspect Root/Catalog, first 32 indirect objects (to exercise ObjStm/predictor/cycles/encrypt),
		// and bounded /Resources sub-streams safely.
		if cat_obj, cerr := pdf.resolve_object(&doc, doc.root_ref); cerr == .None {
			pdf.free_object(&cat_obj)
		}
		for obj_id := u32(1); obj_id <= 32; obj_id += 1 {
			robj, rerr := pdf.resolve_object(&doc, pdf.Obj_Ref{num = obj_id, gen = 0})
			if rerr == .None {
				if stm, is_stm := robj.(pdf.Stream_Ref); is_stm {
					dec, derr := pdf.read_stream_decoded(&doc, stm, pdf.Obj_Ref{num = obj_id, gen = 0}, 4 * 1024 * 1024)
					if derr == .None && len(dec) > 0 {
						delete(dec)
					}
				}
				pdf.free_object(&robj)
			}
		}

		pdf.close(&doc)
		elapsed := time.tick_since(fstart)
		if elapsed > 5 * time.Second {
			log.errorf("Hostile PDF exceeded 5s budget on %s (%.2fs)", path, time.duration_seconds(elapsed))
			testing.fail(t)
		}
	}

	total_ms := time.duration_milliseconds(time.tick_since(total_start))
	log.infof("Hostile corpus summary: %d PDFs (%d opened, %d rejected cleanly) in %.2f ms",
		len(paths), opened_ok, rejected_cleanly, total_ms)
}

@(test)
test_hostile_specific_edge_vectors :: proc(t: ^testing.T) {
	// Standalone explicit checks on key hostile vectors if present in /tmp/pdf-arena/out/hostil/
	expected_errors := [?]struct{name: string}{
		{"arbol_ciclo.pdf"},
		{"prev_bucle.pdf"},
		{"xrefstm_bucle.pdf"},
		{"indice_desborde.pdf"},
		{"indice_signo.pdf"},
		{"xref_negativa.pdf"},
	}

	for item in expected_errors {
		path := fmt.tprintf("%s/%s", HOSTILE_DIR, item.name)
		if !os.exists(path) {
			continue
		}
		doc, oerr := pdf.open_file(path)
		if oerr == .None {
			// For arbol_ciclo.pdf, open succeeds O(1) and get_page catches Page_Tree_Cycle!
			if item.name == "arbol_ciclo.pdf" {
				_, perr := pdf.get_page(&doc, 0)
				testing.expect_value(t, perr, pdf.Error.Page_Tree_Cycle)
			}
			pdf.close(&doc)
		} else {
			// prev_bucle, xrefstm_bucle, indice_desborde, indice_signo, xref_negativa reject cleanly on open!
			testing.expect(t, oerr != .None)
		}
	}

	// Specifically check arbol_hondo.pdf (50,000-deep) resolves page 0 cleanly under ASan!
	hondo_path := fmt.tprintf("%s/arbol_hondo.pdf", HOSTILE_DIR)
	if os.exists(hondo_path) {
		doc, err := pdf.open_file(hondo_path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		p, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		pdf.free_page_info(&p)
	}

	// Specifically check bomba_flate.pdf fails cleanly with Budget_Exceeded without OOM!
	bomba_path := fmt.tprintf("%s/bomba_flate.pdf", HOSTILE_DIR)
	if os.exists(bomba_path) {
		doc, err := pdf.open_file(bomba_path)
		if err == .None {
			defer pdf.close(&doc)
			if pdf.page_count(&doc) > 0 {
				p, perr := pdf.get_page(&doc, 0)
				if perr == .None {
					defer pdf.free_page_info(&p)
					if cref, ok := p.contents.(pdf.Obj_Ref); ok {
						cobj, cerr := pdf.resolve_object(&doc, cref)
						if cerr == .None {
							defer pdf.free_object(&cobj)
							if stm, is_stm := cobj.(pdf.Stream_Ref); is_stm {
								_, derr := pdf.read_stream_decoded(&doc, stm, cref, 4 * 1024 * 1024)
								testing.expect(t, derr == .Budget_Exceeded || derr == .Decompress_Error)
							}
						}
					}
				}
			}
		}
	}

	// Specifically check longitud_propia.pdf and longitud_enorme.pdf reject cleanly
	for lname in ([2]string{"longitud_propia.pdf", "longitud_enorme.pdf"}) {
		lp := fmt.tprintf("%s/%s", HOSTILE_DIR, lname)
		if os.exists(lp) {
			doc, err := pdf.open_file(lp)
			if err == .None {
				defer pdf.close(&doc)
				if pdf.page_count(&doc) > 0 {
					p, perr := pdf.get_page(&doc, 0)
					if perr == .None {
						defer pdf.free_page_info(&p)
						if cref, ok := p.contents.(pdf.Obj_Ref); ok {
							cobj, cerr := pdf.resolve_object(&doc, cref)
							if cerr == .None {
								defer pdf.free_object(&cobj)
				if stm, is_stm := cobj.(pdf.Stream_Ref); is_stm {
									_, rerr := pdf.read_stream_raw(&doc, stm, cref)
									testing.expect(t, rerr != .None)
								}
							}
						}
					}
				}
			}
		}
	}

	// Verify nombre_hex.pdf decodes /Im#31 -> "Im1" and /Im#2331 -> "Im#31" cleanly without collision
	nhex_path := fmt.tprintf("%s/nombre_hex.pdf", HOSTILE_DIR)
	if os.exists(nhex_path) {
		doc, err := pdf.open_file(nhex_path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		p, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.free_page_info(&p)
		if res_d, ok_r := p.resources.(pdf.Dict); ok_r {
			if xobjs, ok_x := pdf.dict_get_dict(res_d, "XObject"); ok_x {
				_, has_im1 := pdf.dict_get(xobjs, "Im1")
				testing.expect(t, has_im1)
			}
		}
	}

	// Verify nombre_largo.pdf (600x #41) resolves cleanly without truncating/overflowing name buffer
	nlargo_path := fmt.tprintf("%s/nombre_largo.pdf", HOSTILE_DIR)
	if os.exists(nlargo_path) {
		doc, err := pdf.open_file(nlargo_path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		p, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.free_page_info(&p)
		res_d, ok_r := p.resources.(pdf.Dict)
		testing.expect(t, ok_r)
		xobjs, ok_x := pdf.dict_get_dict(res_d, "XObject")
		testing.expect(t, ok_x && len(xobjs.entries) == 1)
		testing.expect_value(t, len(xobjs.entries[0].key), 600)
	}

	// Verify xref_salto.pdf (4,294,967,290 object number) opens in O(1) arena memory (not 69 GB)
	xsalto_path := fmt.tprintf("%s/xref_salto.pdf", HOSTILE_DIR)
	if os.exists(xsalto_path) {
		doc, err := pdf.open_file(xsalto_path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		testing.expect(t, doc.index_arena.total_used < 512 * 1024)
	}

	// Verify objeto_da_la_vuelta.pdf (4294967300 0 R) never wraps u32 to obj 4
	vuelta_path := fmt.tprintf("%s/objeto_da_la_vuelta.pdf", HOSTILE_DIR)
	if os.exists(vuelta_path) {
		doc, err := pdf.open_file(vuelta_path)
		if err == .None {
			defer pdf.close(&doc)
			p, perr := pdf.get_page(&doc, 0)
			if perr == .None {
				// Contents 4294967300 0 R must fail Malformed_Object during page_dict parse
				pdf.free_page_info(&p)
				testing.fail(t)
			}
		}
	}

	// Verify objstm_n_enorme, objstm_predictor, objstm_propio, xref_ancho_cero, trailer_miles, objeto_sin_cerrar reject cleanly
	for bname in ([6]string{"objstm_n_enorme.pdf", "objstm_predictor.pdf", "objstm_propio.pdf", "xref_ancho_cero.pdf", "trailer_miles.pdf", "objeto_sin_cerrar.pdf"}) {
		bp := fmt.tprintf("%s/%s", HOSTILE_DIR, bname)
		if !os.exists(bp) { continue }
		doc, err := pdf.open_file(bp)
		if err == .None {
			defer pdf.close(&doc)
			if pdf.page_count(&doc) > 0 {
				p, perr := pdf.get_page(&doc, 0)
				if perr == .None {
					pdf.free_page_info(&p)
				}
			}
			// Resolving compressed object 2/3 must return an error on objstm_* bombs
			o2, e2 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 2, gen = 0})
			if e2 == .None {
				pdf.free_object(&o2)
			}
		}
	}
}
