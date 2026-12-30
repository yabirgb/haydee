ODIN       ?= odin
PYTHON     ?= python3
BUILD_DIR  := build
ARENA_DIR  ?= /tmp/pdf-arena
TEST_DIRS  := $(wildcard tests/unit/*)

MICROARCH  ?= -microarch:native
VET_FLAGS  := -vet -integer-division-by-zero:trap
ASAN_FLAGS := $(VET_FLAGS) -sanitize:address
REL_FLAGS  := $(VET_FLAGS) -o:speed

.PHONY: all arena arena-build arena-asan arena-check release debug test asan test-common test-ir check clean

all: arena-build

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

arena: arena-build

arena-build: $(BUILD_DIR)
	$(ODIN) build src/main_arena.odin -file $(REL_FLAGS) $(MICROARCH) -out:$(BUILD_DIR)/haydee-arena

arena-asan: $(BUILD_DIR)
	$(ODIN) build src/main_arena.odin -file $(ASAN_FLAGS) -out:$(BUILD_DIR)/haydee-arena-asan

arena-check: arena-build arena-asan
	$(ODIN) check src/main_arena.odin -file $(VET_FLAGS)
	bash -n adapters/pdf-arena/build_adapter.sh
	$(PYTHON) tests/e2e/run_arena_checks.py --suite smoke --arena-dir $(ARENA_DIR) --bin $(BUILD_DIR)/haydee-arena --asan-bin $(BUILD_DIR)/haydee-arena-asan

release: arena-build

debug: $(BUILD_DIR)
	$(ODIN) build src/main_arena.odin -file $(VET_FLAGS) -debug -out:$(BUILD_DIR)/haydee-arena-debug

test: $(BUILD_DIR)
	@for dir in $(TEST_DIRS); do \
		if ls "$$dir"/*.odin >/dev/null 2>&1; then \
			name=$$(basename "$$dir"); \
			echo "==> odin test $$dir"; \
			$(ODIN) test "$$dir" $(VET_FLAGS) -out:$(BUILD_DIR)/test_$$name || exit 1; \
		fi; \
	done

asan: arena-asan
	@for dir in $(TEST_DIRS); do \
		if ls "$$dir"/*.odin >/dev/null 2>&1; then \
			name=$$(basename "$$dir"); \
			echo "==> odin test (asan) $$dir"; \
			$(ODIN) test "$$dir" $(ASAN_FLAGS) -out:$(BUILD_DIR)/test_$${name}_asan || exit 1; \
		fi; \
	done

test-common: $(BUILD_DIR)
	$(ODIN) test tests/unit/common $(ASAN_FLAGS) -out:$(BUILD_DIR)/test_common

test-ir: $(BUILD_DIR)
	$(ODIN) test tests/unit/ir $(ASAN_FLAGS) -out:$(BUILD_DIR)/test_ir

check:
	$(ODIN) check src/common -no-entry-point $(VET_FLAGS)
	$(ODIN) check src/ir -no-entry-point $(VET_FLAGS)
	$(ODIN) check src/font -no-entry-point $(VET_FLAGS)
	$(ODIN) check src/main_arena.odin -file $(VET_FLAGS)

clean:
	rm -rf $(BUILD_DIR)
