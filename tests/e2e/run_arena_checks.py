#!/usr/bin/env python3
"""End-to-end pdf-arena runner & protocol verifier for Haydee.

Modes:
  smoke       Fast adapter protocol/JSONL/PPM/ASan verification (used by `make arena-check`).
  conforme    Runs `/tmp/pdf-arena/medir/conformidad.py medir --lectores haydee`.
  hostil      Runs `/tmp/pdf-arena/medir/estabilidad.py medir --lectores haydee [--asan]`.
  corrientes  Runs `/tmp/pdf-arena/medir/paginas_corrientes.py medir --lectores haydee`.
  monstruos   Runs `/tmp/pdf-arena/medir/arena.py medir --lectores haydee` on available singularidad_*.pdf files.
  all         Runs smoke + conforme + hostil + corrientes + monstruos.
"""
import argparse
import glob
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ADAPTER_DIR = os.path.join(REPO_ROOT, "adapters", "pdf-arena")


def validate_contrincante_json():
    path = os.path.join(ADAPTER_DIR, "haydee.json")
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    for key in ("id", "orden", "nota", "autor", "repo", "comando"):
        if key not in data:
            raise AssertionError(f"{path}: missing required key {key!r}")
    if data["id"] != "haydee":
        raise AssertionError(f"{path}: expected id 'haydee', got {data['id']!r}")
    if data["comando"] != "estandar":
        raise AssertionError(f"{path}: expected comando 'estandar', got {data['comando']!r}")
    return data


def read_ppm_header_and_check(ppm_path, expected_px):
    with open(ppm_path, "rb") as f:
        datos = f.read()
    fields = []
    pos = 0
    pat = re.compile(rb"\s*(#[^\n]*\n\s*)*(\S+)")
    while len(fields) < 4:
        m = pat.match(datos, pos)
        if not m:
            raise AssertionError(f"{ppm_path}: malformed PPM header")
        fields.append(m.group(2))
        pos = m.end()
    if fields[0] != b"P6":
        raise AssertionError(f"{ppm_path}: expected magic P6, got {fields[0]!r}")
    w, h, maxval = int(fields[1]), int(fields[2]), int(fields[3])
    if maxval != 255:
        raise AssertionError(f"{ppm_path}: expected maxval 255, got {maxval}")
    if [w, h] != list(expected_px):
        raise AssertionError(f"{ppm_path}: PPM dims {[w, h]} != JSON px {expected_px}")
    payload_len = len(datos) - (pos + 1)
    expected_len = w * h * 3
    if payload_len != expected_len:
        raise AssertionError(f"{ppm_path}: payload size {payload_len} != {expected_len}")


def make_minimal_pdf(path):
    obj1 = b"1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n"
    obj2 = b"2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n"
    obj3 = b"3 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>\nendobj\n"
    hdr = b"%PDF-1.4\n"
    o1 = len(hdr)
    o2 = o1 + len(obj1)
    o3 = o2 + len(obj2)
    xref = o3 + len(obj3)
    table = (
        f"xref\n0 4\n"
        f"0000000000 65535 f \n"
        f"{o1:010d} 00000 n \n"
        f"{o2:010d} 00000 n \n"
        f"{o3:010d} 00000 n \n"
        f"trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n"
    ).encode("ascii")
    with open(path, "wb") as f:
        f.write(hdr + obj1 + obj2 + obj3 + table)


def verify_binary_smoke(bin_path, label, arena_dir):
    if not bin_path or not os.path.exists(bin_path):
        raise AssertionError(f"{label} binary not found: {bin_path}")

    conforme_dir = os.path.join(arena_dir, "out", "conforme")
    conforme_sample = os.path.join(conforme_dir, "base_devicergb.pdf")
    if not os.path.exists(conforme_sample) and os.path.isdir(conforme_dir):
        pdfs = sorted(glob.glob(os.path.join(conforme_dir, "*.pdf")))
        if pdfs:
            conforme_sample = pdfs[0]
    hostil_ciclo = os.path.join(arena_dir, "out", "hostil", "arbol_ciclo.pdf")

    with tempfile.TemporaryDirectory(prefix="haydee_e2e_") as tmp:
        test_pdf = conforme_sample if os.path.exists(conforme_sample) else os.path.join(tmp, "mini.pdf")
        if not os.path.exists(test_pdf):
            make_minimal_pdf(test_pdf)

        prefix = os.path.join(tmp, "out")
        lado = 256
        cmd = [bin_path, test_pdf, str(lado), prefix, "1"]
        t0 = time.perf_counter()
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        dt = time.perf_counter() - t0
        if proc.returncode != 0:
            raise AssertionError(f"[{label}] exited {proc.returncode}: stderr={proc.stderr!r}")

        lines = [json.loads(l) for l in proc.stdout.splitlines() if l.strip()]
        if len(lines) < 3:
            raise AssertionError(f"[{label}] expected >=3 JSONL events, got {len(lines)}: {proc.stdout!r}")
        if lines[0].get("paso") != "motor" or not lines[0].get("nombre"):
            raise AssertionError(f"[{label}] invalid motor event: {lines[0]!r}")
        if lines[1].get("paso") != "abrir" or not isinstance(lines[1].get("s"), (int, float)):
            raise AssertionError(f"[{label}] invalid abrir event: {lines[1]!r}")

        pag = lines[2]
        if pag.get("paso") != "pagina" or pag.get("n") != 1:
            raise AssertionError(f"[{label}] invalid pagina event: {pag!r}")
        if "error" not in pag:
            px = pag.get("px")
            pt = pag.get("pt")
            s_val = pag.get("s")
            if not isinstance(px, list) or len(px) != 2 or max(px) != lado:
                raise AssertionError(f"[{label}] invalid px={px!r} for lado={lado}")
            if not isinstance(pt, list) or len(pt) != 2 or any(not math.isfinite(float(x)) for x in pt):
                raise AssertionError(f"[{label}] invalid pt={pt!r}")
            if not isinstance(s_val, (int, float)) or s_val < 0:
                raise AssertionError(f"[{label}] invalid duration s={s_val!r}")
            ppm_path = f"{prefix}_p1.ppm"
            read_ppm_header_and_check(ppm_path, px)

            # Verify compatibility with pdf-arena's exact `arena.leer_ppm` if numpy + arena are available.
            arena_py = os.path.join(arena_dir, "medir", "arena.py")
            if os.path.exists(arena_py):
                try:
                    sys.path.insert(0, os.path.join(arena_dir, "medir"))
                    import arena as pdf_arena  # type: ignore
                    arr = pdf_arena.leer_ppm(ppm_path)
                    if list(arr.shape) != [px[1], px[0], 3]:
                        raise AssertionError(f"[{label}] arena.leer_ppm shape {arr.shape} != {[px[1], px[0], 3]}")
                except ImportError:
                    pass

        if os.path.exists(hostil_ciclo):
            h_prefix = os.path.join(tmp, "hostil")
            h_proc = subprocess.run([bin_path, hostil_ciclo, "128", h_prefix, "1"],
                                    capture_output=True, text=True, timeout=15)
            if h_proc.returncode < 0:
                raise AssertionError(f"[{label}] crashed on hostile PDF with signal {-h_proc.returncode}")
            if "AddressSanitizer" in h_proc.stderr or "runtime error:" in h_proc.stderr:
                raise AssertionError(f"[{label}] sanitizer error on hostile PDF: {h_proc.stderr!r}")

        print(f"[OK] smoke ({label}): {os.path.basename(test_pdf)} in {dt * 1000:.1f} ms")


def install_adapter(arena_dir, bin_path, asan_bin):
    cmd = [os.path.join(ADAPTER_DIR, "build_adapter.sh"), "--install-arena", arena_dir]
    if bin_path and asan_bin:
        os.makedirs(os.path.join(arena_dir, "lectores", "bin"), exist_ok=True)
        os.makedirs(os.path.join(arena_dir, "lectores", "bin-asan"), exist_ok=True)
        shutil.copy2(bin_path, os.path.join(arena_dir, "lectores", "bin", "haydee"))
        os.chmod(os.path.join(arena_dir, "lectores", "bin", "haydee"), 0o755)
        if os.path.exists(asan_bin):
            shutil.copy2(asan_bin, os.path.join(arena_dir, "lectores", "bin-asan", "haydee"))
            os.chmod(os.path.join(arena_dir, "lectores", "bin-asan", "haydee"), 0o755)
        shutil.copy2(os.path.join(ADAPTER_DIR, "haydee.json"),
                     os.path.join(arena_dir, "medir", "contrincantes", "haydee.json"))
        print(f"[OK] installed prebuilt binaries + haydee.json into {arena_dir}")
        return
    subprocess.run(cmd, check=True)


def run_arena_evaluator(arena_dir, rel_script, extra_args):
    script = os.path.join(arena_dir, rel_script)
    uv = shutil.which("uv")
    if uv:
        cmd = [uv, "run", "--with", "numpy", "--with", "pillow", "python3", script, *extra_args]
    else:
        cmd = [sys.executable, script, *extra_args]
    print(f"==> Running: {' '.join(cmd)}")
    proc = subprocess.run(cmd, cwd=arena_dir)
    if proc.returncode != 0:
        raise SystemExit(proc.returncode)


ARENA_MONSTER_NAMES = {
    "fractal", "gigapixel", "abismo", "malla", "infinito", "babel",
    "oraculo", "firmamento", "enigma", "guiones", "ovillo", "cebolla", "helipuerto",
}


def run_monstruos(arena_dir, limit_s, only_pdfs=None):
    out_dir = os.path.join(arena_dir, "out")
    pdfs = sorted(glob.glob(os.path.join(out_dir, "singularidad_*.pdf")))
    if not pdfs:
        raise SystemExit(f"no singularidad_*.pdf files found under {out_dir}; generate them with generar.py")
    names = []
    for p in pdfs:
        base = os.path.basename(p)
        m = re.match(r"singularidad_(.+)\.pdf$", base)
        if m and m.group(1) in ARENA_MONSTER_NAMES:
            if not only_pdfs or m.group(1) in only_pdfs:
                names.append(m.group(1))
    if not names:
        raise SystemExit(f"no matching arena.py monster PDFs found under {out_dir}")
    print(f"==> Running arena.py for {len(names)} monster PDFs: {', '.join(names)}")
    run_arena_evaluator(arena_dir, os.path.join("medir", "arena.py"),
                        ["medir", "--lectores", "haydee", "--pdfs", *names, "--limite", str(limit_s)])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--suite", choices=("smoke", "conforme", "hostil", "corrientes", "monstruos", "interactividad", "all"),
                    default="smoke")
    ap.add_argument("--arena-dir", default="/tmp/pdf-arena")
    ap.add_argument("--bin", default=os.path.join(REPO_ROOT, "build", "haydee-arena"))
    ap.add_argument("--asan-bin", default=os.path.join(REPO_ROOT, "build", "haydee-arena-asan"))
    ap.add_argument("--install", action="store_true",
                    help="Install binary and haydee.json into --arena-dir before running evaluators")
    ap.add_argument("--asan", action="store_true", help="Run hostil stability with --asan binary")
    ap.add_argument("--sin-fuzz", action="store_true", help="Skip fuzz corpus in hostil suite")
    ap.add_argument("--limite", type=int, default=30, help="Per-session timeout in seconds for arena evaluators")
    ap.add_argument("--pruebas", nargs="+", default=None, help="Subset of conformance pruebas")
    ap.add_argument("--casos", nargs="+", default=None, help="Subset of hostile cases")
    ap.add_argument("--pdfs", nargs="+", default=None, help="Subset of monster PDFs")
    args = ap.parse_args()

    validate_contrincante_json()
    print("[OK] validated adapters/pdf-arena/haydee.json")

    if args.suite in ("smoke", "all"):
        verify_binary_smoke(args.bin, "release", args.arena_dir)
        if args.asan_bin and os.path.exists(args.asan_bin):
            verify_binary_smoke(args.asan_bin, "asan", args.arena_dir)

    if args.suite != "smoke" and (args.install or not os.path.exists(
            os.path.join(args.arena_dir, "medir", "contrincantes", "haydee.json"))):
        install_adapter(args.arena_dir, args.bin, args.asan_bin)

    if args.suite in ("conforme", "all"):
        extra = ["medir", "--lectores", "haydee", "--limite", str(args.limite)]
        if args.pruebas:
            extra.extend(["--pruebas", *args.pruebas])
        run_arena_evaluator(args.arena_dir, os.path.join("medir", "conformidad.py"), extra)

    if args.suite in ("hostil", "all"):
        extra = ["medir", "--lectores", "haydee", "--limite", str(args.limite)]
        if args.asan:
            extra.append("--asan")
        if args.sin_fuzz:
            extra.append("--sin-fuzz")
        if args.casos:
            extra.extend(["--casos", *args.casos])
        run_arena_evaluator(args.arena_dir, os.path.join("medir", "estabilidad.py"), extra)

    if args.suite in ("corrientes", "all"):
        run_arena_evaluator(args.arena_dir, os.path.join("medir", "paginas_corrientes.py"),
                            ["medir", "--lectores", "haydee"])

    if args.suite in ("monstruos", "all"):
        run_monstruos(args.arena_dir, args.limite, args.pdfs)

    if args.suite in ("interactividad", "all"):
        run_arena_evaluator(args.arena_dir, os.path.join("medir", "interactividad.py"),
                            ["medir", "--lectores", "haydee", "--limite", str(args.limite)])


if __name__ == "__main__":
    main()
