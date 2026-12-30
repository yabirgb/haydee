# Haydee End-to-End & PDF-Arena Harness Tests

`run_arena_checks.py` validates the `haydee-arena` binary against the [pdf-arena](https://github.com/devruso-php-caca/pdf-arena) contract and evaluators (`medir/conformidad.py`, `medir/estabilidad.py`, `medir/paginas_corrientes.py`, `medir/arena.py`).

## Suites

- `smoke` (default in `make arena-check`):
  - Validates `adapters/pdf-arena/haydee.json` schema.
  - Runs both release and ASan binaries on a sample conformance PDF and hostile `arbol_ciclo.pdf`.
  - Verifies JSONL events (`motor`, `abrir`, `pagina`) and exact `P6` PPM output via `arena.leer_ppm`.
- `conforme`: evaluates all `out/conforme/*.pdf` feature probes via `medir/conformidad.py --lectores haydee`.
- `hostil`: evaluates `out/hostil/*.pdf` (plus optional `--asan`) via `medir/estabilidad.py --lectores haydee`.
- `corrientes`: evaluates all 400 pages in `out/corrientes/` via `medir/paginas_corrientes.py --lectores haydee`.
- `monstruos`: runs `medir/arena.py medir --lectores haydee` across generated `out/singularidad_*.pdf` files.

## Examples

```sh
# Fast build + ASan + protocol/PPM check
make arena-check

# Install adapter into /tmp/pdf-arena and run conformance & hostile sweeps
./adapters/pdf-arena/build_adapter.sh --all --install-arena /tmp/pdf-arena
uv run --with numpy python3 tests/e2e/run_arena_checks.py --suite conforme --arena-dir /tmp/pdf-arena
uv run --with numpy python3 tests/e2e/run_arena_checks.py --suite hostil --asan --sin-fuzz --arena-dir /tmp/pdf-arena
```
