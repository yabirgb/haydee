#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

ODIN_BIN="${ODIN:-odin}"
BUILD_DIR="${BUILD_DIR:-${REPO_ROOT}/build}"
MICROARCH_FLAG="${MICROARCH:--microarch:native}"
VET_FLAGS=(-vet -integer-division-by-zero:trap -define:MAX_DIMENSIONS=4294836225)

MODE="release"
ARENA_DIR=""

usage() {
	cat <<'EOF'
Usage: build_adapter.sh [--release|--asan|--all] [--install-arena <pdf-arena-dir>]

Builds the pure-Odin Haydee pdf-arena adapter (`haydee-arena`) with
`-vet -integer-division-by-zero:trap` (and `-o:speed -microarch:native` for release,
`-sanitize:address` for ASan), and optionally installs `haydee`, `haydee` ASan binary,
and `haydee.json` into a local pdf-arena checkout.
EOF
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--release)
			MODE="release"
			shift
			;;
		--asan)
			MODE="asan"
			shift
			;;
		--all)
			MODE="all"
			shift
			;;
		--install-arena)
			[[ $# -ge 2 ]] || { echo "error: --install-arena requires a directory" >&2; exit 2; }
			ARENA_DIR="$2"
			shift 2
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			echo "error: unknown option: $1" >&2
			usage >&2
			exit 2
			;;
	esac
done

mkdir -p "${BUILD_DIR}"

build_release() {
	local out="${BUILD_DIR}/haydee-arena"
	echo "==> Building release adapter: ${out}"
	"${ODIN_BIN}" build "${REPO_ROOT}/src/main_arena.odin" -file \
		"${VET_FLAGS[@]}" -o:speed ${MICROARCH_FLAG} -out:"${out}"
}

build_asan() {
	local out="${BUILD_DIR}/haydee-arena-asan"
	echo "==> Building ASan adapter: ${out}"
	"${ODIN_BIN}" build "${REPO_ROOT}/src/main_arena.odin" -file \
		"${VET_FLAGS[@]}" -sanitize:address -out:"${out}"
}

case "${MODE}" in
	release) build_release ;;
	asan)    build_asan ;;
	all)     build_release; build_asan ;;
esac

if [[ -n "${ARENA_DIR}" ]]; then
	if [[ ! -d "${ARENA_DIR}/medir/contrincantes" ]]; then
		echo "error: ${ARENA_DIR} does not look like a pdf-arena root" >&2
		exit 2
	fi
	mkdir -p "${ARENA_DIR}/lectores/bin" "${ARENA_DIR}/lectores/bin-asan"
	if [[ "${MODE}" == "release" || "${MODE}" == "all" ]]; then
		cp "${BUILD_DIR}/haydee-arena" "${ARENA_DIR}/lectores/bin/haydee"
		chmod +x "${ARENA_DIR}/lectores/bin/haydee"
		echo "==> Installed ${ARENA_DIR}/lectores/bin/haydee"
	fi
	if [[ "${MODE}" == "asan" || "${MODE}" == "all" ]]; then
		cp "${BUILD_DIR}/haydee-arena-asan" "${ARENA_DIR}/lectores/bin-asan/haydee"
		chmod +x "${ARENA_DIR}/lectores/bin-asan/haydee"
		echo "==> Installed ${ARENA_DIR}/lectores/bin-asan/haydee"
	fi
	cp "${SCRIPT_DIR}/haydee.json" "${ARENA_DIR}/medir/contrincantes/haydee.json"
	echo "==> Installed ${ARENA_DIR}/medir/contrincantes/haydee.json"
fi
