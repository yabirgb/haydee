# Haydee PDF Arena Adapter

Pure-Odin adapter targeting the [pdf-arena](https://github.com/devruso-php-caca/pdf-arena) benchmark protocol (`medir/adaptadores/comun.h`), implemented with zero external C/C++/Rust libraries (`core:` only).

## Protocol & Binary Layout

`src/main_arena.odin` compiles to a standalone binary speaking the standard `estandar` adapter contract:

```sh
haydee FICHERO.pdf LADO_PX PREFIJO PAGINA [PAGINA...]
```

- Emits immediate unbuffered JSONL steps to `stdout`:
  - `{"paso":"motor","nombre":"Haydee","version":"..."}`
  - `{"paso":"abrir","s":...,"paginas":...}`
  - `{"paso":"pagina","n":...,"s":...,"pt":[w_pt,h_pt],"px":[w_px,h_px]}` (or `"error":"..."`)
- Writes raw RGB `P6` PPM files (`P6\n<W> <H>\n255\n` + RGB payload via `core:image/netpbm`) to `<PREFIJO>_p<PAGINA>.ppm`, outside the measured `"s"` timing window.

## Clean Odin Build Flags

Build release and ASan binaries directly from the Haydee repository root using `./adapters/pdf-arena/build_adapter.sh` (or `make arena-build` / `make arena-asan`):

- **Release (`lectores/bin/haydee`)**:
  ```sh
  odin build src/main_arena.odin -file -vet -integer-division-by-zero:trap -o:speed -microarch:native -out:build/haydee-arena
  ```
  - `-vet`: strict unused/shadowing/cast/style hygiene.
  - `-integer-division-by-zero:trap`: deterministic hardware/trap guard instead of UB on hostile inputs.
  - `-o:speed -microarch:native`: full LLVM speed optimization tuned for the host CPU (NEON/AVX/etc.). (Override `MICROARCH=""` for portable cross-host builds.)
- **AddressSanitizer (`lectores/bin-asan/haydee`)**:
  ```sh
  odin build src/main_arena.odin -file -vet -integer-division-by-zero:trap -sanitize:address -out:build/haydee-arena-asan
  ```

To install both binaries and `haydee.json` into a local `pdf-arena` checkout:

```sh
./adapters/pdf-arena/build_adapter.sh --all --install-arena /tmp/pdf-arena
```

## Upstream `pdf-arena` Submission Checklist

1. Copy [`haydee.json`](haydee.json) to `medir/contrincantes/haydee.json`.
2. Add the Odin build recipe in `compilar()` in `medir/arena.py` compiling `src/main_arena.odin` with `-vet -integer-division-by-zero:trap -o:speed -microarch:native` into `lectores/bin/haydee`.
3. Add a `haydee` description paragraph in `TEXTO_LECTORES` in `medir/arena.py`.

> **Note:** During pre-integration development (`src/main_arena.odin` stub phase), `haydee-arena` implements the bounded 4-arena lifecycle and full `comun.h` JSONL/PPM protocol; full page-tree + raster pipeline wiring happens when `src/engine` is connected.
