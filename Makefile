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
UNIVERSAL_TESTS = test-playback test-reconnect test-driver-dsp test-pcm-dsp test-vu-meter test-monitor-meter test-driver-settings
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

.PHONY: package
package: all driver-panel
	scripts/package.sh
	install -m 755 build/dsdac-diag dist/dsdac-diag

.PHONY: check
check: package
	xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror tests/driver-clock.cpp -o build/test-driver-clock
	build/test-driver-clock
	xcrun clang++ -std=c++17 -O2 -Wall -Wextra -Werror tests/input-watch.cpp -o build/test-input-watch
	build/test-input-watch
	$(OBJC) $(USB) tests/playback.m -o build/test-playback
	xcrun clang++ -std=c++17 -fobjc-arc $(ARCHS) -Ibuild/libASPL/include tests/reconnect.mm $(DRIVER_OBJS) $(USB) -framework CoreAudio -framework Accelerate -o build/test-reconnect
	build/test-playback
	build/test-reconnect
	$(UNIT) tests/driver-dsp.c src/driver-dsp.c src/vu-meter.c -framework Accelerate -o build/test-driver-dsp
	build/test-driver-dsp
	$(UNIT) tests/pcm-dsp.c src/pcm-dsp.c -o build/test-pcm-dsp
	build/test-pcm-dsp
	$(UNIT) tests/vu-meter.c src/vu-meter.c -framework Accelerate -o build/test-vu-meter
	build/test-vu-meter
	$(UNIT) tests/monitor-meter.c src/monitor-meter.c src/vu-meter.c -framework Accelerate -o build/test-monitor-meter
	build/test-monitor-meter
	$(OBJC) -framework Foundation -framework CoreAudio tests/driver-settings.m src/driver-settings.m -o build/test-driver-settings
	build/test-driver-settings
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
	@rm -rf "$(PANEL)/Contents/Resources/ZenKakuGothicNew"
	ditto assets/NotoSansJP "$(PANEL)/Contents/Resources/NotoSansJP"
	ditto assets/Heroicons "$(PANEL)/Contents/Resources/Heroicons"
	cp build/dsdac-settings "$(PANEL)/Contents/MacOS/"
	xattr -cr "$(PANEL)"
	codesign --force --sign - "$(PANEL)"
	codesign --verify --strict --all-architectures "$(PANEL)"
	ditto -c -k --sequesterRsrc --keepParent "$(PANEL)" dist/DS-DAC-100-Settings.zip

build/dsdac-settings: src/driver-panel.m src/panel-theme.m src/panel-theme.h src/panel-controls.m src/panel-controls.h src/panel-equalizer.m src/panel-equalizer.h src/driver-client.m src/driver-client.h src/driver-settings.m src/driver-settings.h src/driver-dsp.c src/driver-dsp.h src/pcm24.h src/vu-meter.c src/vu-meter.h
	@mkdir -p build
	$(OBJC) -Wno-deprecated-declarations -framework AppKit -framework CoreAudio -framework CoreText -framework Accelerate $(filter %.m %.c,$^) -o $@

# The project web page (published by .github/workflows/pages.yml).
.PHONY: site
site:
	python3 site/build.py build/site
