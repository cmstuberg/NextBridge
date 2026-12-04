# NextBridge (board e56): Nextcloud files, share links and clipboard for PowerPC Macs, 10.4+.
# A menu-bar app (app/) and its engine (engine/, the only part that talks to Nextcloud or the
# Keychain). Fat g3/g4/g5, 10.4 SDK, ObjC 1, manual retain/release; links libppcdav.
#
#   make              build/NextBridge.app (the engine inside, in Resources)
#   make enginetest   the engine against the Nextcloud test account (CONF=...), every slice:
#                     sign-in by app password, shares fetched back through their links
#   make uitest       the app in the GUI session (../tools/gui-run) with --uitest: window
#                     snapshots in build/test/ui-<slice>/, a real share through the engine
#   make handtest     build/NextBridge-<version>-handtest.zip (the app + HANDTEST.txt)
#
# Needs: make -C ../dav (and what it needs), make -C ../growl, make -C ../sparkle.
#   make test         every suite above and below (live, test account; about an hour)
#   make dist         build/NextBridge-<version>.zip (what release.sh signs and publishes)
TOP      := ..
PRODUCT  := nextbridge
SRCS     := engine/main.m engine/sync.c engine/agent.m engine/serve.m engine/home.m engine/drive.m
VERSION  := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" app/Info.plist)
CFLAGS   := -DNEXTBRIDGE_VERSION='"$(VERSION)"'
BUNDLE   := build/NextBridge.app
GROWL_FW := ../growl/build/Growl.framework
SPARKLE_FW := ../sparkle/build/Sparkle.framework
CONF     ?= $(HOME)/.config/ppc/dav-nextcloud.conf
# enginetest: the slice that runs every link check (Nextcloud rate-limits new links)
FULL_SLICE ?= g3

all: tigercheck $(BUNDLE)

# 10.5-only NSString calls that compile fine but throw on the G3 (10.4)
tigercheck:
	@sh test/tigercheck.sh

include ../mk/ppc.mk
include ../mk/ppcdav.mk
LDFLAGS += -framework Foundation -framework Security -framework CoreFoundation

$(foreach c,$(CPUS),$(addprefix build/$(c)/,$(OBJNAMES))): app/Info.plist engine/sync.h engine/engine.h | $(PPCDAV_DIR)/build/libppcdav.a

# ---- the app ----
APP_SRCS := app/main.m app/NBController.m app/NBStatusView.m app/NBPrefs.m app/NBNotifier.m \
            app/NBTask.m app/NBQR.m app/NBUI.m app/NBLoginItem.m app/NBFolders.m app/NBServe.m app/NBBrowser.m app/NBDrive.m app/NBClipboard.m app/NBUITest.m
build/%/vendor/qrcodegen.o: vendor/qrcodegen/qrcodegen.c
	@mkdir -p $(@D)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 -std=c99 -Wall -c -o $@ $<
# (NextBridgeApp: build/<slice>/NextBridge would be the same file as the engine's
#  build/<slice>/nextbridge on a case-insensitive HFS+ disk)
build/%/NextBridgeApp: $(APP_SRCS) $(wildcard app/*.h) app/Info.plist build/%/vendor/qrcodegen.o | $(GROWL_FW) $(SPARKLE_FW)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) -Iapp -Ivendor/qrcodegen -F../growl/build -F../sparkle/build -DNEXTBRIDGE_VERSION='"$(VERSION)"' \
	  -o $@ $(APP_SRCS) build/$*/vendor/qrcodegen.o -framework Cocoa -framework CoreServices -framework SystemConfiguration -framework Growl -framework Sparkle
build/NextBridgeApp: $(foreach c,$(CPUS),build/$(c)/NextBridgeApp)
	lipo -create $^ -output $@
	$(TOP)/tools/check-slices $@
$(GROWL_FW):
	$(MAKE) -C ../growl
$(SPARKLE_FW):
	$(MAKE) -C ../sparkle

# ---- the Finder plugin (right-click items; 10.4/10.5) ----
build/%/NBFinder: finder/NBFinder.c
	@mkdir -p $(@D)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) -bundle -o $@ $< -framework Carbon -framework ApplicationServices -framework CoreFoundation
build/NBFinder.plugin: $(foreach c,$(CPUS),build/$(c)/NBFinder) finder/Info.plist
	rm -rf $@; mkdir -p $@/Contents/MacOS
	cp finder/Info.plist $@/Contents/
	lipo -create $(foreach c,$(CPUS),build/$(c)/NBFinder) -output $@/Contents/MacOS/NBFinder
	$(TOP)/tools/check-slices $@/Contents/MacOS/NBFinder
build/%/plugintest: finder/plugintest.c
	@mkdir -p $(@D)
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) -o $@ $< -framework Carbon -framework CoreFoundation
plugintest: build/NBFinder.plugin $(foreach c,$(CPUS),build/$(c)/plugintest)
	@set -e; for c in $(CPUS); do rm -rf /tmp/nbplugintest; build/$$c/plugintest $(CURDIR)/build/NBFinder.plugin /tmp/nbplugintest; done

LICENSES := ../growl/build/Growl.framework/Versions/A/Resources/License.txt:Growl.txt \
            ../sparkle/src/Sparkle-*/License.txt:Sparkle.txt \
            ../tls/src/openssl-*/LICENSE.txt:OpenSSL.txt ../tls/src/curl-*/COPYING:curl.txt \
            ../tls/src/zlib-*/LICENSE:zlib.txt ../expat/src/expat-*/COPYING:Expat.txt
$(BUNDLE): build/NextBridgeApp build/$(PRODUCT) build/NBFinder.plugin app/icon/Placeholder.icns app/icon/NextBridge.icns app/Info.plist README.md $(TLS_CACERT) $(GROWL_FW) $(SPARKLE_FW)
	rm -rf $@
	mkdir -p $@/Contents/MacOS $@/Contents/Resources/Licenses $@/Contents/Frameworks
	cp app/Info.plist $@/Contents/Info.plist
	printf "APPLNBrg" > $@/Contents/PkgInfo
	cp build/NextBridgeApp $@/Contents/MacOS/NextBridge
	strip -x $@/Contents/MacOS/NextBridge
	cp -R $(GROWL_FW) $(SPARKLE_FW) $@/Contents/Frameworks/
	cp build/$(PRODUCT) $@/Contents/Resources/nextbridge
	strip -x $@/Contents/Resources/nextbridge
	cp $(TLS_CACERT) $@/Contents/Resources/cacert.pem
	cp -R build/NBFinder.plugin $@/Contents/Resources/NextBridge.plugin
	cp app/icon/Placeholder.icns app/icon/NextBridge.icns $@/Contents/Resources/
	set -e; for l in $(LICENSES); do cp $${l%%:*} "$@/Contents/Resources/Licenses/$${l##*:}"; done
	cp ../LICENSE $@/Contents/Resources/Licenses/NextBridge.txt
	cp README.md $@/Contents/Resources/README.txt
	sed -n '/Copyright (c) Project Nayuki/,/^ \*\//p' vendor/qrcodegen/qrcodegen.h > "$@/Contents/Resources/Licenses/QR Code generator.txt"
	$(TOP)/tools/check-slices $@/Contents/MacOS/NextBridge $@/Contents/Resources/nextbridge $@/Contents/Frameworks/Growl.framework/Versions/A/Growl \
	  $@/Contents/Frameworks/Sparkle.framework/Versions/A/Sparkle
	@du -sh $@

dist: $(BUNDLE)
	rm -f build/NextBridge-$(VERSION).zip
	cd build && ditto -c -k --keepParent NextBridge.app NextBridge-$(VERSION).zip
	@ls -la build/NextBridge-$(VERSION).zip

# ---- tests ----
build/%/synctest: test/synctest.c build/%/engine/sync.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
build/%/syncfuzz: test/syncfuzz.c build/%/engine/sync.o
	$(CC) $(COMMON) $(CPUFLAGS_$*) -O2 $(WARN) $(CFLAGS) -o $@ $^ $(LDFLAGS)
# the sync, situation by situation (test account, a temporary folder)
SYNC_SLICES ?= $(CPUS)
synctest: $(foreach c,$(SYNC_SLICES),build/$(c)/synctest)
	@set -e; for c in $(SYNC_SLICES); do PPC_TLS_CAFILE=$(TLS_CACERT) build/$$c/synctest -c $(CONF); done
# the agent and the synced folders, live (an agent process with a 4-second interval)
AGENT_SLICES ?= $(CPUS)
agenttest: $(foreach c,$(AGENT_SLICES),build/$(c)/$(PRODUCT))
	@set -e; for c in $(AGENT_SLICES); do echo "[$$c]"; PPC_TLS_CAFILE=$(TLS_CACERT) sh test/agenttest.sh build/$$c/$(PRODUCT) $(CONF) ../dav/build/ncfiles; done
# Nextcloud in the Finder: the mirror's commands (placeholders, download/free, links), live
mirrortest: $(foreach c,$(AGENT_SLICES),build/$(c)/$(PRODUCT))
	@set -e; for c in $(AGENT_SLICES); do echo "[$$c]"; PPC_TLS_CAFILE=$(TLS_CACERT) sh test/mirrortest.sh build/$$c/$(PRODUCT) $(CONF) ../dav/build/ncfiles; done
# the home route (straight over the home network), live; the address is kept outside the repo
HOMECONF ?= $(HOME)/.config/ppc/nextcloud-home.txt
hometest: $(foreach c,$(AGENT_SLICES),build/$(c)/$(PRODUCT))
	@set -e; for c in $(AGENT_SLICES); do echo "[$$c]"; PPC_TLS_CAFILE=$(TLS_CACERT) sh test/hometest.sh build/$$c/$(PRODUCT) $(CONF) ../dav/build/ncfiles $(HOMECONF); done
# the Nextcloud disk (drive serve: requests, the Mac's own files, a real mount), live
drivetest: $(foreach c,$(AGENT_SLICES),build/$(c)/$(PRODUCT))
	@set -e; for c in $(AGENT_SLICES); do echo "[$$c]"; PPC_TLS_CAFILE=$(TLS_CACERT) sh test/drivetest.sh build/$$c/$(PRODUCT) $(CONF) ../dav/build/ncfiles; done
# the agent as users get it: a LaunchAgent in the GUI session (10.5), FSEvents, Sync Now, pause
agentgui: build/$(PRODUCT)
	../tools/gui-run -t 200 /bin/sh $(CURDIR)/test/agentgui.sh $(CURDIR)/build/$(PRODUCT) $(CONF) $(CURDIR)/../dav/build/ncfiles $(abspath $(TLS_CACERT))
# the data-safety test: random edits on both sides, syncs made to fail (EDITS, SEED, FAILS %)
EDITS ?= 1000
SEED ?= 20261202
FAILS ?= 15
syncfuzz: build/g5/syncfuzz
	PPC_TLS_CAFILE=$(TLS_CACERT) build/g5/syncfuzz -c $(CONF) -n $(EDITS) -s $(SEED) -f $(FAILS)

enginetest: build/$(PRODUCT) $(foreach c,$(CPUS),build/$(c)/$(PRODUCT))
	@set -e; for c in $(CPUS); do m=light; [ $$c = $(FULL_SLICE) ] && m=full; echo "[$$c, $$m]"; \
	  PPC_TLS_CAFILE=$(TLS_CACERT) sh test/enginetest.sh build/$$c/$(PRODUCT) $(CONF) ../dav/build/ncfiles $$m; done

UI_RUNS ?= fat $(CPUS)
uitest: $(BUNDLE)
	@set -e; for c in $(UI_RUNS); do \
	  d=$(CURDIR)/build/test/ui-$$c; t=$$d/NextBridge.app; rm -rf $(CURDIR)/build/test/ui-$$c; mkdir -p $$d/support $$d/secrets; chmod 700 $$d/secrets; cp -R $(BUNDLE) $$t; \
	  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier io.github.cmstuberg.NextBridge.uitest" $$t/Contents/Info.plist; \
	  if [ $$c != fat ]; then \
	    cp build/$$c/NextBridgeApp $$t/Contents/MacOS/NextBridge; cp build/$$c/$(PRODUCT) $$t/Contents/Resources/nextbridge; a=$$(lipo -info build/$$c/NextBridgeApp | sed 's/.*: //'); \
	    for f in Growl Sparkle; do lipo $$t/Contents/Frameworks/$$f.framework/Versions/A/$$f -thin $$a -output $$d/$$f.thin; \
	      mv $$d/$$f.thin $$t/Contents/Frameworks/$$f.framework/Versions/A/$$f; done; \
	  fi; \
	  echo "[$$c]"; ../tools/gui-run -t 300 /bin/sh $(CURDIR)/test/uitest.sh $$t $$d $(CONF) > $$d/log 2>&1 || { cat $$d/log; exit 1; }; \
	  if [ $$c = fat ]; then cat $$d/log; else tail -1 $$d/log; fi; \
	done

# every suite (live against the test account; uitest and agentgui need the GUI session)
test: enginetest synctest plugintest agenttest mirrortest hometest drivetest uitest agentgui

handtest: $(BUNDLE) handtest/HANDTEST.txt
	rm -rf build/ht build/NextBridge-$(VERSION)-handtest.zip; mkdir -p build/ht/NextBridge-$(VERSION)
	ditto $(BUNDLE) build/ht/NextBridge-$(VERSION)/NextBridge.app
	cp handtest/HANDTEST.txt build/ht/NextBridge-$(VERSION)/
	cd build/ht && ditto -c -k --keepParent NextBridge-$(VERSION) ../NextBridge-$(VERSION)-handtest.zip
	@ls -l build/NextBridge-$(VERSION)-handtest.zip

# the app icon: the artwork (app/icon/NextBridge.png, 1024 px, transparent) -> a Tiger-readable icns
icon:
	../tools/make-icns.sh app/icon/NextBridge.png app/icon/NextBridge.icns

clean:
	rm -rf build
.PHONY: all tigercheck test dist icon plugintest mirrortest hometest drivetest enginetest agenttest agentgui synctest syncfuzz uitest handtest clean
