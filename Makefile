# Build a Lilu plugin kext with the Xcode toolchain (no Xcode project needed).
#
#   make            build build/AMFIPresence.kext (Release)
#   make clean      remove build artefacts
#
# Requirements: Xcode (or the Command Line Tools with the macOS SDK and a
# kernel-capable clang). Lilu and MacKernelSDK are expected in deps/, run
# `make deps` to fetch them.

PRODUCT       := AMFIPresence
VERSION       := 1.6.5
BUNDLE        := build/$(PRODUCT).kext
OBJDIR        := build/obj
SDK           ?= $(shell xcrun --sdk macosx --show-sdk-path)
MKS           ?= deps/MacKernelSDK
LILU          ?= deps/Lilu/Lilu
ARCH          ?= x86_64

CXX           := xcrun --sdk macosx clang++
LD            := xcrun --sdk macosx clang++

INCLUDES := -I$(LILU) -I$(MKS)/Headers -IAMFIPresence

# LILU_CUSTOM_IOKIT_INIT: probe() is the only plugin entry point observed to run on 25.6.0. It only
# records that it ran; arming thread_calls from there is what made 1.3.8 boot-loop.
DEFINES := -DKERNEL=1 -DPRODUCT_NAME=$(PRODUCT) -DMODULE_VERSION='"$(VERSION)"' \
           -DAPPLE_KEXT_ASSERTIONS=1 -DLILU_CUSTOM_IOKIT_INIT

CXXFLAGS := -arch $(ARCH) -mkernel -static -nostdinc++ -std=c++17 \
            -fno-rtti -fno-exceptions -fno-builtin -fno-common \
            -fno-non-call-exceptions -fno-asynchronous-unwind-tables \
            -mmmx -msse -msse2 -msse3 -mssse3 -mfpmath=sse -ftree-vectorize \
            -O2 -g -Wall -Wextra -Wno-unused-parameter -Wno-unknown-warning-option \
            -Wno-vla -Wno-ossharedptr-misuse \
            $(DEFINES) $(INCLUDES)

SOURCES := AMFIPresence/kern_amfipresence.cpp $(LILU)/Library/plugin_start.cpp
OBJECTS := $(patsubst %.cpp,$(OBJDIR)/%.o,$(notdir $(SOURCES))) $(OBJDIR)/kern_info.o

LDFLAGS := -arch $(ARCH) -static -nostdlib -Wl,-kext -L$(MKS)/Library/$(ARCH) -lkmod

.PHONY: all clean deps

all: $(BUNDLE)

$(BUNDLE): $(OBJECTS) AMFIPresence/Info.plist
	@mkdir -p $(BUNDLE)/Contents/MacOS
	cp AMFIPresence/Info.plist $(BUNDLE)/Contents/Info.plist
	$(LD) $(LDFLAGS) -o $(BUNDLE)/Contents/MacOS/$(PRODUCT) $(OBJECTS)
	codesign --force --sign - --timestamp=none $(BUNDLE)
	@echo "built $(BUNDLE)"

$(OBJDIR)/%.o: AMFIPresence/%.cpp
	@mkdir -p $(OBJDIR)
	$(CXX) $(CXXFLAGS) -c $< -o $@

$(OBJDIR)/kern_info.o: AMFIPresence/kern_info.c
	@mkdir -p $(OBJDIR)
	xcrun --sdk macosx clang -arch $(ARCH) -mkernel -static -fno-builtin -fno-common \
		-O2 -g -Wall -Wextra $(DEFINES) -I$(MKS)/Headers -c $< -o $@

$(OBJDIR)/plugin_start.o: $(LILU)/Library/plugin_start.cpp
	@mkdir -p $(OBJDIR)
	$(CXX) $(CXXFLAGS) -c $< -o $@

deps:
	git clone --depth 1 https://github.com/acidanthera/Lilu.git deps/Lilu
	git clone --depth 1 https://github.com/acidanthera/MacKernelSDK.git deps/MacKernelSDK

clean:
	rm -rf build
