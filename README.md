# Haydee

Pure-Odin ISO 32000-1 PDF reader and rendering engine with zero external dependencies (Odin `core:` only).

Designed for [pdf-arena](https://pdf-arena.com/) with bounded memory, resilience against malformed PDFs, fast interactive rendering, and built-in semantic accessibility extraction + OKLab perceptual color-vision lens.

## Architecture Highlights

- **Bounded memory & resilience:** 4 explicit arenas (Document, Page, Scratch, Tile), lazy XRef/ObjStm pinning, iterative PageTree traversal, and hard recursion/resource caps.
- **SoA Display Ledger & tiled rasterizer:** compact SoA command chunks (`src/ir/`), Shortcut Tree BVH culling, Sparse Strips, and `#soa` analytic anti-aliasing (`src/raster/`).
- **Parallel codecs & PostScript Type 4:** multi-threaded DEFLATE, streaming JBIG2/JPEG 2000 (`src/codec/`), and Type 4 SSA compiler/VM/AArch64 JIT with sound tile-level Reduced Affine Arithmetic pruning (`src/ps4/`).
- **Accessibility & Perceptual Lens:** StructTree + XY-Cut untagged reading-order reconstruction (`src/semantic/`) and OKLab CVD/contrast transforms (`src/perceptual/`).

See [docs/haydee.md](docs/haydee.md) for the full design and ADRs.

## Build & Test

Requires the Odin compiler (`dev-2026-12` or compatible).

```sh
# Build pdf-arena release binary (build/haydee-arena)
make arena-build

# Build CLI (build/haydee)
odin build src/main_cli.odin -file -vet -integer-division-by-zero:trap -o:speed -define:MAX_DIMENSIONS=4294836225 -out:build/haydee

# Run unit tests (or `make asan` for AddressSanitizer)
make test
```

## PDF Arena Adapter

```sh
./adapters/pdf-arena/build_adapter.sh --all --install-arena /tmp/pdf-arena
```

Protocol and submission details are in [adapters/pdf-arena/README.md](adapters/pdf-arena/README.md).

## License & Notice

- Licensed under the **MIT + No Capture License (MITNC-1.1)** — see [LICENSE](LICENSE).
- Third-party/fallback notices (embedded CJK fallback font data) — see [NOTICE](NOTICE).
