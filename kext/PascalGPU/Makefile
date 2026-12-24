# Builds PascalGPU.kext: C++ IOKit shell + Rust core (rust/pascal-gpu-ffi).
# Runs on Intel macOS with the Command Line Tools and rustup nightly (see docs/build.md).
#   make            -> build/PascalGPU.kext
#   make test       -> host unit tests of the Rust core
#   make linkcheck  -> link the kext into a scratch Auxiliary KC against the
#                      running system's kernel collections (needs sudo)
KEXT     := PascalGPU
ROOT     := $(abspath ../..)
SDK      ?= $(shell xcrun --sdk macosx --show-sdk-path)
CC       := xcrun clang
CXX      := xcrun clang++
# A build tree without .git can carry the commit in .source-sha.
SOURCE_SHA ?= $(shell git rev-parse --short=12 HEAD 2>/dev/null || cat $(ROOT)/.source-sha 2>/dev/null || echo unknown)
VERSION  ?= 0.9.9
BUILDDIR := build
BUNDLE   := $(BUILDDIR)/$(KEXT).kext

RUST_DIR    := $(ROOT)/rust
RUST_TARGET := $(RUST_DIR)/targets/x86_64-apple-macos-kernel.json
RUST_LIB    := $(RUST_DIR)/target/x86_64-apple-macos-kernel/release/libpascal_gpu_ffi.a
CARGO_FEATURES ?=
CARGO       ?= $(HOME)/.cargo/bin/cargo
# decompressed linux-firmware nvidia/gp108, compiled into the kext (not in git)
PGPU_FW_DIR ?= $(HOME)/pascal-fw/nvidia/gp108

KFLAGS := -arch x86_64 -mmacosx-version-min=15.0 -isysroot $(SDK) \
          -mkernel -nostdinc -fno-builtin -fno-common -fstack-protector \
          -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT \
          -I$(SDK)/System/Library/Frameworks/Kernel.framework/Headers \
          -I$(RUST_DIR)/pascal-gpu-ffi/include -I$(ROOT)/include \
          -Wall -Wextra -Wno-unused-parameter -Wno-deprecated-declarations \
          -Wno-inconsistent-missing-override -Werror -O2 -g
CXXFLAGS := $(KFLAGS) -std=gnu++20 -fapple-kext -fno-rtti -fno-exceptions
CFLAGS   := $(KFLAGS) -std=gnu11 -DKEXT_VERSION='"$(VERSION)"'

all: $(BUNDLE)

$(RUST_LIB): FORCE
	cd $(RUST_DIR) && PGPU_FW_DIR=$(PGPU_FW_DIR) MACOSX_DEPLOYMENT_TARGET=15.0 $(CARGO) build -p pascal-gpu-ffi --release $(CARGO_FEATURES) \
	  --target $(RUST_TARGET) -Zbuild-std=core,compiler_builtins -Zjson-target-spec

$(BUILDDIR)/%.o: %.cpp $(RUST_DIR)/pascal-gpu-ffi/include/pascal_gpu_ffi.h | $(BUILDDIR)
	$(CXX) $(CXXFLAGS) -c $< -o $@
$(BUILDDIR)/%.o: %.c | $(BUILDDIR)
	$(CC) $(CFLAGS) -c $< -o $@
$(BUILDDIR):
	mkdir -p $@

# Cargo can restore a cached feature variant with an older archive timestamp.
$(BUILDDIR)/$(KEXT): $(BUILDDIR)/PascalGPU.o $(BUILDDIR)/kmod_info.o $(RUST_LIB) FORCE
	$(CXX) -arch x86_64 -mmacosx-version-min=15.0 -isysroot $(SDK) -mkernel -nostdlib \
	  -Xlinker -kext -Xlinker -dead_strip -o $@ $(BUILDDIR)/PascalGPU.o $(BUILDDIR)/kmod_info.o \
	  $(RUST_LIB) -lkmodc++ -lkmod -lcc_kext

$(BUNDLE): $(BUILDDIR)/$(KEXT) Info.plist $(wildcard $(ROOT)/.source-sha)
	rm -rf $@
	mkdir -p $@/Contents/MacOS
	cp $(BUILDDIR)/$(KEXT) $@/Contents/MacOS/$(KEXT)
	sed 's/@VERSION@/$(VERSION)/' Info.plist > $@/Contents/Info.plist
	plutil -insert PascalGPUBuild -string "$(SOURCE_SHA)" $@/Contents/Info.plist
	plutil -lint $@/Contents/Info.plist
	codesign --force --sign - $@ 2>/dev/null || true

test:
	cd $(RUST_DIR) && NVHW_VBIOS=$(NVHW_VBIOS) $(CARGO) test -p nvhw

check: $(BUNDLE)
	@nm -u $(BUILDDIR)/$(KEXT) | sort > $(BUILDDIR)/undefined.txt; wc -l < $(BUILDDIR)/undefined.txt | sed 's/^/undefined symbols: /'
	@echo "SIMD instructions in kext: $$(otool -tv $(BUILDDIR)/$(KEXT) | grep -c -E '%[xy]mm' || true)"
	@file $(BUILDDIR)/$(KEXT)

linkcheck: $(BUNDLE)
	sudo rm -rf /tmp/kc-$(KEXT) && mkdir -p /tmp/kc-$(KEXT)/repo
	cp -R $(BUNDLE) /tmp/kc-$(KEXT)/repo/
	sudo chown -R root:wheel /tmp/kc-$(KEXT)/repo
	sudo kmutil create -n aux --allow-missing-kdk -a x86_64 --volume-root / \
	  -B /System/Library/KernelCollections/BootKernelExtensions.kc \
	  -S /System/Library/KernelCollections/SystemKernelExtensions.kc \
	  --repository /tmp/kc-$(KEXT)/repo -p /tmp/kc-$(KEXT)/repo/$(KEXT).kext \
	  -A /tmp/kc-$(KEXT)/aux.kc
	@echo "linkcheck OK: all symbols resolve against this system's kernel collections"

clean:
	rm -rf $(BUILDDIR)

.PHONY: all test check linkcheck clean FORCE
FORCE:
