package haydee_conformance_test

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import pdf "../../src/pdf"

CONFORME_DIR :: "/tmp/pdf-arena/out/conforme"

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

@(test)
test_conformance_corpus_all_pdfs_open_and_resolve :: proc(t: ^testing.T) {
	paths, ok := collect_pdf_files(CONFORME_DIR)
	if !ok {
		log.warnf("Skipping /tmp/pdf-arena conformance sweep: directory %s not found", CONFORME_DIR)
		return
	}
	defer {
		for p in paths { delete(p) }
		delete(paths)
	}
	testing.expect(t, len(paths) >= 200)

	opts := pdf.DEFAULT_OPEN_OPTIONS
	opts.max_stream_unpack = 32 * 1024 * 1024

	total_start := time.tick_now()
	passed_pdfs := 0

	for path in paths {
		free_all(context.temp_allocator)
		doc, oerr := pdf.open_file(path, opts)
		if oerr != .None {
			log.errorf("Conformance PDF failed to open: %s -> %v", path, oerr)
			testing.fail(t)
			continue
		}

		pcnt := pdf.page_count(&doc)
		if pcnt < 1 {
			log.errorf("Conformance PDF has 0 pages: %s", path)
			testing.fail(t)
			pdf.close(&doc)
			continue
		}

		page, perr := pdf.get_page(&doc, 0)
		if perr != .None {
			log.errorf("Conformance PDF failed get_page(0): %s -> %v", path, perr)
			testing.fail(t)
			pdf.close(&doc)
			continue
		}

		// Verify page contents can be resolved (and decoded if using core filters)
		if cref, is_ref := page.contents.(pdf.Obj_Ref); is_ref {
			cobj, cerr := pdf.resolve_object(&doc, cref)
			if cerr != .None {
				log.errorf("Conformance PDF failed resolve contents: %s -> %v", path, cerr)
				testing.fail(t)
			} else {
				if stm, is_stm := cobj.(pdf.Stream_Ref); is_stm {
					raw, rerr := pdf.read_stream_decoded(&doc, stm, cref, 32 * 1024 * 1024)
					if rerr == .None {
						if len(raw) > 0 { delete(raw) }
					} else if rerr != .Unsupported_Filter {
						log.errorf("Conformance PDF failed decode contents: %s -> %v", path, rerr)
						testing.fail(t)
					}
				}
				pdf.free_object(&cobj)
			}
		} else if carr, is_arr := page.contents.(pdf.Array); is_arr {
			n := min(len(carr.items), 32)
			for i := 0; i < n; i += 1 {
				if r, rok := carr.items[i].(pdf.Obj_Ref); rok {
					cobj, cerr := pdf.resolve_object(&doc, r)
					if cerr != .None {
						log.errorf("Conformance PDF failed resolve contents[%d]: %s -> %v", i, path, cerr)
						testing.fail(t)
						break
					}
					if stm, is_stm := cobj.(pdf.Stream_Ref); is_stm {
						raw, rerr := pdf.read_stream_decoded(&doc, stm, r, 32 * 1024 * 1024)
						if rerr == .None {
							if len(raw) > 0 { delete(raw) }
						} else if rerr != .Unsupported_Filter {
							log.errorf("Conformance PDF failed decode contents[%d]: %s -> %v", i, path, rerr)
							testing.fail(t)
						}
					}
					pdf.free_object(&cobj)
				}
			}
		}

		pdf.free_page_info(&page)
		pdf.close(&doc)
		passed_pdfs += 1
	}

	total_ms := time.duration_milliseconds(time.tick_since(total_start))
	log.infof("Conformance corpus summary: %d/%d PDFs opened & resolved cleanly in %.2f ms",
		passed_pdfs, len(paths), total_ms)
}

@(test)
test_conformance_targeted_features :: proc(t: ^testing.T) {
	// 1. cifrado_rc4.pdf and cifrado_aes.pdf: verify encryption, decrypted contents, and decrypted Indexed palette string
	for cname in ([2]string{"cifrado_rc4.pdf", "cifrado_aes.pdf"}) {
		path := fmt.tprintf("%s/%s", CONFORME_DIR, cname)
		if !os.exists(path) { continue }
		doc, oerr := pdf.open_file(path)
		testing.expect_value(t, oerr, pdf.Error.None)
		defer pdf.close(&doc)
		testing.expect(t, doc.security.enabled)
		testing.expect(t, doc.security.authenticated)

		page, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.free_page_info(&page)

		cref := page.contents.(pdf.Obj_Ref)
		cobj, cerr := pdf.resolve_object(&doc, cref)
		testing.expect_value(t, cerr, pdf.Error.None)
		defer pdf.free_object(&cobj)
		dec, derr := pdf.read_stream_decoded(&doc, cobj.(pdf.Stream_Ref), cref)
		testing.expect_value(t, derr, pdf.Error.None)
		defer delete(dec)
		testing.expect(t, strings.contains(string(dec), "re f"))

		// Object 5 is [/Indexed /DeviceRGB 0 <encrypted 3-byte palette>]
		p5, e5 := pdf.resolve_object(&doc, pdf.Obj_Ref{num = 5, gen = 0})
		testing.expect_value(t, e5, pdf.Error.None)
		defer pdf.free_object(&p5)
		parr, is_arr := p5.(pdf.Array)
		testing.expect(t, is_arr)
		testing.expect_value(t, len(parr.items), 4)
		pstr, is_str := parr.items[3].(pdf.Pdf_String)
		testing.expect(t, is_str)
		testing.expect_value(t, len(pstr.bytes), 3)
	}

	// 2. cropbox.pdf: verify explicit /CropBox differs from /MediaBox
	{
		path := fmt.tprintf("%s/cropbox.pdf", CONFORME_DIR)
		if os.exists(path) {
			doc, err := pdf.open_file(path)
			testing.expect_value(t, err, pdf.Error.None)
			defer pdf.close(&doc)
			p, perr := pdf.get_page(&doc, 0)
			testing.expect_value(t, perr, pdf.Error.None)
			defer pdf.free_page_info(&p)
			testing.expect(t, p.has_media_box)
			testing.expect(t, p.has_explicit_crop_box)
			testing.expect(t, p.crop_box != p.media_box)
		}
	}

	// 3. type0_cmap.pdf & identity_v.pdf: verify Type0 /Font resources & CMap streams resolve
	for fname in ([2]string{"type0_cmap.pdf", "identity_v.pdf"}) {
		path := fmt.tprintf("%s/%s", CONFORME_DIR, fname)
		if !os.exists(path) { continue }
		doc, err := pdf.open_file(path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		p, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.free_page_info(&p)
		testing.expect(t, p.has_resources)
		res_dict, is_rd := p.resources.(pdf.Dict)
		testing.expect(t, is_rd)
		fonts, has_f := pdf.dict_get_dict(res_dict, "Font")
		testing.expect(t, has_f && len(fonts.entries) > 0)
	}

	// 4. filtro_ascii85.pdf, filtro_asciihex.pdf, filtro_flate_pred.pdf, filtro_indirecto.pdf
	for sname in ([4]string{"filtro_ascii85.pdf", "filtro_asciihex.pdf", "filtro_flate_pred.pdf", "filtro_indirecto.pdf"}) {
		path := fmt.tprintf("%s/%s", CONFORME_DIR, sname)
		if !os.exists(path) { continue }
		doc, err := pdf.open_file(path)
		testing.expect_value(t, err, pdf.Error.None)
		defer pdf.close(&doc)
		p, perr := pdf.get_page(&doc, 0)
		testing.expect_value(t, perr, pdf.Error.None)
		defer pdf.free_page_info(&p)
		cref := p.contents.(pdf.Obj_Ref)
		cobj, cerr := pdf.resolve_object(&doc, cref)
		testing.expect_value(t, cerr, pdf.Error.None)
		defer pdf.free_object(&cobj)
		dec, derr := pdf.read_stream_decoded(&doc, cobj.(pdf.Stream_Ref), cref)
		testing.expect_value(t, derr, pdf.Error.None)
		defer delete(dec)
		testing.expect(t, len(dec) > 0)
	}
}
