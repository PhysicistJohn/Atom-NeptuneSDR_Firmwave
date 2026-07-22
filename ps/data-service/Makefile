CC ?= cc
PYTHON ?= python3
CPPFLAGS ?=
CFLAGS ?= -O2 -g
WARNINGS := -Wall -Wextra -Werror -Wpedantic
STANDARD := -std=c11
INCLUDES := -Iinclude -I../include -I../../protocol/generated
COMMON_SOURCES := src/packet.c src/dma_ring_linux.c src/dma_ring_mock.c src/udp_sink.c \
	          src/service.c src/state_source.c ../common/neptune_state_snapshot_v1.c
BUILD_DIR := build
SERVICE := $(BUILD_DIR)/neptune-data-service
TEST := $(BUILD_DIR)/test-data-service
ASAN_TEST := $(BUILD_DIR)/test-data-service-asan
PRODUCT_TEST := $(BUILD_DIR)/test-product-packets
PRODUCT_ASAN_TEST := $(BUILD_DIR)/test-product-packets-asan
PRODUCT_EMITTER := $(BUILD_DIR)/emit-product-fixtures
EMITTER := $(BUILD_DIR)/emit-packet-fixture
SANITIZER_FLAGS := -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer

.PHONY: all test clean

all: $(SERVICE)

$(BUILD_DIR):
	mkdir -p $@

HEADERS := include/neptune_data_service.h ../include/neptune_product_record_v1.h \
	../include/neptune_stream_uapi.h ../include/neptune_state_snapshot_v1.h \
	../../protocol/generated/neptune_edge_v1.h

$(SERVICE): $(COMMON_SOURCES) src/main.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) $(COMMON_SOURCES) src/main.c -o $@

$(TEST): $(COMMON_SOURCES) tests/test_data_service.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) $(COMMON_SOURCES) tests/test_data_service.c -o $@

$(ASAN_TEST): $(COMMON_SOURCES) tests/test_data_service.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) $(SANITIZER_FLAGS) $(COMMON_SOURCES) tests/test_data_service.c -o $@

$(EMITTER): src/packet.c tests/emit_packet_fixture.c include/neptune_data_service.h ../../protocol/generated/neptune_edge_v1.h | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) src/packet.c tests/emit_packet_fixture.c -o $@
$(PRODUCT_TEST): src/packet.c tests/test_product_packets.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) src/packet.c tests/test_product_packets.c -o $@

$(PRODUCT_ASAN_TEST): src/packet.c tests/test_product_packets.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) $(SANITIZER_FLAGS) src/packet.c tests/test_product_packets.c -o $@

$(PRODUCT_EMITTER): src/packet.c tests/emit_product_fixtures.c $(HEADERS) | $(BUILD_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) $(STANDARD) $(INCLUDES) src/packet.c tests/emit_product_fixtures.c -o $@

test: $(TEST) $(ASAN_TEST) $(PRODUCT_TEST) $(PRODUCT_ASAN_TEST) $(PRODUCT_EMITTER) $(SERVICE) $(EMITTER)
	$(TEST)
	ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1 $(ASAN_TEST)
	$(PRODUCT_TEST)
	ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1 $(PRODUCT_ASAN_TEST)
	$(PRODUCT_EMITTER) | $(PYTHON) tests/check_product_fixtures.py
	$(EMITTER) | $(PYTHON) tests/check_packet_fixture.py
	$(SERVICE) --help >/dev/null

clean:
	rm -rf $(BUILD_DIR)
