ARCHS = -arch arm64 -arch x86_64 -Xarch_arm64 -mmacosx-version-min=11.0 -Xarch_x86_64 -mmacosx-version-min=10.15
OBJC = xcrun clang -Wall -Wextra -Werror -fobjc-arc $(ARCHS)
USB = -framework Foundation -framework IOKit -framework IOUSBHost
# A recipe that fails (a compiler or codesign error) leaves no target behind
# that would look up to date.
.DELETE_ON_ERROR:
# The driver's sources, shared with scripts/build-driver.sh.
include scripts/driver-sources.mk
# The driver's objects, named one by one: a stale object left in build/obj
# from a removed or renamed source must never be linked in. tests/reconnect.mm
# compiles src/driver.mm itself and stands in for the USB transport.
ASPL_OBJS = $(patsubst build/libASPL/src/%.cpp,build/obj/%.o,$(wildcard build/libASPL/src/*.cpp))
DRIVER_OBJS = $(ASPL_OBJS) $(patsubst %,build/obj/%.o,$(DRIVER_OBJC) $(DRIVER_C))
# The USB transport (its sources from scripts/driver-sources.mk) and the
# headers it includes, for the tools.
TRANSPORT = $(patsubst %,src/%.m,$(DRIVER_TRANSPORT)) src/playback.h src/transfer-settings.h src/pcm24.h src/denormals.h src/diagnostic-events.h
# Unit tests of the C sources, built for both architectures.
UNIT = xcrun clang $(ARCHS) -O3 -Wall -Wextra -Werror
# The tests built for both architectures: make check runs their Intel slices too.
UNIVERSAL_TESTS = test-playback test-reconnect test-driver-dsp test-pcm-dsp test-driver-settings test-panel-apply
all: build/probe build/bootstrap build/test-stream build/dsdac-diag

build/probe: src/probe.m src/playback.h
	@mkdir -p build
	$(OBJC) $(USB) $< -o $@
	codesign --force --sign - $@

build/bootstrap: src/bootstrap.m src/usb.m src/playback.h
	@mkdir -p build
	$(OBJC) $(USB) $(filter %.m,$^) -o $@
	codesign --force --sign - $@

build/test-stream: src/test-stream.m $(TRANSPORT)
	@mkdir -p build
	$(OBJC) $(USB) $(filter %.m,$^) -o $@
	codesign --force --sign - $@

build/dsdac-diag: src/diag.m src/driver-client.m src/driver-client.h src/diagnostic-events.h src/driver-settings.h
	@mkdir -p build
	$(OBJC) -framework Foundation -framework CoreAudio $(filter %.m,$^) -o $@
	codesign --force --sign - $@

build/test-system: src/test-system.c
	@mkdir -p build
	xcrun clang $(ARCHS) -framework CoreFoundation -framework CoreAudio $< -o $@

build/test-hal: src/test-hal.m
	@mkdir -p build
	$(OBJC) -Wno-unused-parameter -framework Foundation -framework CoreAudio $< -o $@

# The compiled driver, without KORG's firmware and not signed (build/kit/DSDAC.driver).
.PHONY: driver
driver:
	scripts/build-driver.sh

.PHONY: package
package: all driver-panel driver
	scripts/package.sh
	install -m 755 build/dsdac-diag dist/dsdac-diag

.PHONY: check
check: package tests

# The tests alone: they need the compiled driver, not KORG's firmware.
.PHONY: tests
tests: driver build/dsdac-diag
	xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror tests/driver-clock.cpp -o build/test-driver-clock
	build/test-driver-clock
	xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror tests/input-watch.cpp -o build/test-input-watch
	build/test-input-watch
	$(OBJC) $(USB) tests/playback.m -o build/test-playback
	xcrun clang++ -std=c++17 -fobjc-arc $(ARCHS) -Ibuild/libASPL/include tests/reconnect.mm $(DRIVER_OBJS) $(USB) -framework CoreAudio -o build/test-reconnect
	build/test-playback
	build/test-reconnect
	$(UNIT) tests/driver-dsp.c src/driver-dsp.c -o build/test-driver-dsp
	build/test-driver-dsp
	$(UNIT) tests/pcm-dsp.c src/pcm-dsp.c -o build/test-pcm-dsp
	build/test-pcm-dsp
	$(OBJC) -framework Foundation -framework CoreAudio tests/driver-settings.m src/driver-settings.m -o build/test-driver-settings
	build/test-driver-settings
	$(OBJC) -framework Foundation tests/panel-apply.m src/panel-apply.m -o build/test-panel-apply
	build/test-panel-apply
	tests/kit.sh
	tests/diag-collect.sh
	# The Intel slices too, under Rosetta on Apple silicon when it is installed:
	# subnormals are flushed on Intel only (src/denormals.h), and the C sources'
	# arithmetic is compiled anew for each architecture.
	@if [ "$$(uname -m)" = arm64 ] && arch -x86_64 /usr/bin/true 2>/dev/null; then \
		for test in $(UNIVERSAL_TESTS); do echo "arch -x86_64 build/$$test"; arch -x86_64 build/$$test || exit 1; done; \
	elif [ "$$(uname -m)" = arm64 ]; then echo "Intel slices skipped: Rosetta is not installed"; fi

PANEL = dist/DS-DAC-100 Settings.app
.PHONY: driver-panel
driver-panel: build/dsdac-settings
	mkdir -p "$(PANEL)/Contents/MacOS" "$(PANEL)/Contents/Resources"
	cp src/DriverPanel.plist "$(PANEL)/Contents/Info.plist"
	cp config/DriverSettings.plist assets/SettingsIcon.icns "$(PANEL)/Contents/Resources/"
	ditto assets/NotoSansJP "$(PANEL)/Contents/Resources/NotoSansJP"
	ditto assets/Heroicons "$(PANEL)/Contents/Resources/Heroicons"
	# What the About window shows: this project's licence, then the font's and the icons'.
	{ cat LICENSE; \
	  printf '\n\n%s\n\n' '---- Noto Sans JP (the text in this app): SIL Open Font License 1.1 ----'; cat assets/NotoSansJP/OFL.txt; \
	  printf '\n\n%s\n\n' '---- Heroicons (the icons in this app): MIT License ----'; cat assets/Heroicons/LICENSE.txt; \
	} > "$(PANEL)/Contents/Resources/Licenses.txt"
	cp build/dsdac-settings "$(PANEL)/Contents/MacOS/"
	xattr -cr "$(PANEL)"
	codesign --force --sign - "$(PANEL)"
	codesign --verify --strict --all-architectures "$(PANEL)"
	ditto -c -k --sequesterRsrc --keepParent "$(PANEL)" dist/DS-DAC-100-Settings.zip

# The installer app, for people who do not build the driver: a compiled driver
# without KORG's firmware, and scripts/kit.sh, which makes the installer on the
# user's Mac from KORG's image. It holds nothing of KORG's, so it can be passed
# on (dist/DS-DAC-100-Installer.zip); the version numbers are the driver's.
INSTALLER = dist/DS-DAC-100 Installer.app
.PHONY: installer
installer: build/dsdac-installer driver
	rm -rf "$(INSTALLER)"
	mkdir -p "$(INSTALLER)/Contents/MacOS" "$(INSTALLER)/Contents/Resources"
	cp src/Installer.plist "$(INSTALLER)/Contents/Info.plist"
	for key in CFBundleShortVersionString CFBundleVersion; do \
	  /usr/libexec/PlistBuddy -c "Set :$$key $$(/usr/libexec/PlistBuddy -c "Print :$$key" src/Info.plist)" "$(INSTALLER)/Contents/Info.plist" || exit 1; done
	cp scripts/kit.sh assets/SettingsIcon.icns "$(INSTALLER)/Contents/Resources/"
	ditto build/kit/DSDAC.driver "$(INSTALLER)/Contents/Resources/DSDAC.driver"
	# What the About window shows: this project's licence, then libASPL's (in the driver).
	{ cat LICENSE; for f in build/libASPL/LICENSE*; do \
	    printf '\n\n%s\n\n' "---- libASPL (linked into the driver): $${f##*/} ----"; cat "$$f"; done; \
	} > "$(INSTALLER)/Contents/Resources/Licenses.txt"
	cp build/dsdac-installer "$(INSTALLER)/Contents/MacOS/"
	# Never with KORG's firmware inside.
	@if find "$(INSTALLER)" -name 'KORGUA*' | grep -q .; then echo "The installer app must not hold KORG's firmware" >&2; exit 1; fi
	xattr -cr "$(INSTALLER)"
	codesign --force --sign - "$(INSTALLER)"
	codesign --verify --strict --all-architectures "$(INSTALLER)"
	rm -f dist/DS-DAC-100-Installer.zip
	ditto -c -k --sequesterRsrc --keepParent "$(INSTALLER)" dist/DS-DAC-100-Installer.zip

build/dsdac-installer: src/installer.m
	@mkdir -p build
	$(OBJC) -framework Cocoa $< -o $@

build/dsdac-settings: src/driver-panel.m src/panel-apply.m src/panel-apply.h src/panel-theme.m src/panel-theme.h src/panel-controls.m src/panel-controls.h src/panel-equalizer.m src/panel-equalizer.h src/driver-client.m src/driver-client.h src/driver-settings.m src/driver-settings.h src/driver-dsp.c src/driver-dsp.h src/pcm24.h
	@mkdir -p build
	$(OBJC) -Wno-deprecated-declarations -framework AppKit -framework CoreAudio -framework CoreText $(filter %.m %.c,$^) -o $@

# The project web page (published by .github/workflows/pages.yml).
.PHONY: site
site:
	python3 site/build.py build/site
