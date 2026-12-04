# GrowlTest.app embeds ../build/Growl.framework like a real app and talks to
# FakeGrowl.app (a stand-in GrowlHelperApp). `make` (from ../ as `make test`) runs
# fwtest in a logged-in GUI session for the fat app, then for a copy per slice with a
# thin app binary and a thin framework, so dyld really runs that slice of the framework.
PRODUCT := GrowlTest
SRCS    := fwtest.m
GSRC    := $(firstword $(wildcard ../src/growl-*))
CFLAGS  := -F../build
LDFLAGS := -F../build -framework Growl -framework Cocoa
FW      := ../build/Growl.framework
APP     := build/$(PRODUCT).app
FAKE    := build/FakeGrowl.app

all: run

include ../../mk/ppc.mk

build/FakeGrowl: fakegrowl.m
	@mkdir -p $(@D)
	$(CC) $(COMMON) $(CPUFLAGS_g3) -O2 $(WARN) -I$(FW)/Headers -I$(GSRC)/Core/Source -o $@ $< -framework Cocoa

$(FAKE): build/FakeGrowl FakeGrowl-Info.plist
	rm -rf $@
	mkdir -p $@/Contents/MacOS
	cp FakeGrowl-Info.plist $@/Contents/Info.plist
	printf "APPL????" > $@/Contents/PkgInfo
	cp build/FakeGrowl $@/Contents/MacOS/FakeGrowl

$(APP): build/$(PRODUCT) Info.plist $(FW)
	rm -rf $@
	mkdir -p $@/Contents/MacOS $@/Contents/Frameworks
	cp Info.plist $@/Contents/Info.plist
	printf "APPL????" > $@/Contents/PkgInfo
	cp build/$(PRODUCT) $@/Contents/MacOS/$(PRODUCT)
	cp -R $(FW) $@/Contents/Frameworks/

run: $(APP) $(FAKE)
	mkdir -p build/scratch
	../../tools/gui-run -t 90 $$(pwd)/$(APP)/Contents/MacOS/$(PRODUCT) $$(pwd)/$(FAKE) $$(pwd)/build/scratch
	@set -e; for c in $(CPUS); do \
	  t=build/slice-$$c/$(PRODUCT).app; mkdir -p build/slice-$$c; rm -rf $$t; \
	  cp -R $(APP) $$t; cp build/$$c/$(PRODUCT) $$t/Contents/MacOS/$(PRODUCT); \
	  lipo $(FW)/Versions/A/Growl -thin $$(lipo -info build/$$c/$(PRODUCT) | sed 's/.*: //') \
	    -output $$t/Contents/Frameworks/Growl.framework/Versions/A/Growl; \
	  echo "[$$c]"; l=build/slice-$$c/fwtest.log; \
	  ../../tools/gui-run -t 90 $$(pwd)/$$t/Contents/MacOS/$(PRODUCT) $$(pwd)/$(FAKE) $$(pwd)/build/scratch \
	    > $$l 2>&1 || { cat $$l; exit 1; }; tail -1 $$l; \
	done

clean:
	rm -rf build

.PHONY: all run clean
