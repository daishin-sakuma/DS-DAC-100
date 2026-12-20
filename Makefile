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
# headers it includes, for the tools and Studio.
TRANSPORT = $(patsubst %,src/%.m,$(DRIVER_TRANSPORT)) src/playback.h src/transfer-settings.h src/pcm24.h src/denormals.h src/diagnostic-events.h
# Unit tests of the C sources, built for both architectures.
UNIT = xcrun clang $(ARCHS) -O3 -Wall -Wextra -Werror
define studio-tests
	$(UNIT) tests/pcm-dsp.c src/pcm-dsp.c -o build/test-pcm-dsp
	build/test-pcm-dsp
	$(UNIT) tests/vu-meter.c src/vu-meter.c -framework Accelerate -o build/test-vu-meter
	build/test-vu-meter
endef
all: build/probe build/bootstrap build/test-stream build/play-file build/dsdac-diag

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

build/play-file: src/play-file.m src/dsf.m src/dsf.h $(TRANSPORT)
	@mkdir -p build
	$(OBJC) $(USB) -framework AudioToolbox $(filter %.m,$^) -o $@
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
package: all studio driver-panel
	scripts/package.sh
	install -m 755 build/play-file dist/DSF/play-file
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
	# The Intel slices too, under Rosetta on Apple silicon when it is installed:
	# subnormals are flushed on Intel only (src/denormals.h).
	@if [ "$$(uname -m)" = arm64 ] && arch -x86_64 /usr/bin/true 2>/dev/null; then \
		echo "arch -x86_64 build/test-playback && arch -x86_64 build/test-reconnect"; \
		arch -x86_64 build/test-playback && arch -x86_64 build/test-reconnect; \
	elif [ "$$(uname -m)" = arm64 ]; then echo "Intel slices skipped: Rosetta is not installed"; fi
	$(UNIT) tests/driver-dsp.c src/driver-dsp.c src/vu-meter.c -framework Accelerate -o build/test-driver-dsp
	build/test-driver-dsp
	# Every unit test runs here, not only those of the driver.
	$(studio-tests)
	$(UNIT) tests/monitor-meter.c src/monitor-meter.c src/vu-meter.c -framework Accelerate -o build/test-monitor-meter
	build/test-monitor-meter
	$(OBJC) $(USB) tests/dsf.m src/dsf.m src/playback.m src/usb.m -o build/test-dsf
	build/test-dsf

STUDIO = dist/DSDAC Studio.app
.PHONY: studio
studio: build/dsdac-studio
	mkdir -p "$(STUDIO)/Contents/MacOS" "$(STUDIO)/Contents/Resources"
	cp src/Studio.plist "$(STUDIO)/Contents/Info.plist"
	cp assets/FrontFace.png assets/StudioIcon.icns "$(STUDIO)/Contents/Resources/"
	cp build/dsdac-studio "$(STUDIO)/Contents/MacOS/"
	xattr -cr "$(STUDIO)"
	codesign --force --sign - "$(STUDIO)"
	codesign --verify --strict --all-architectures "$(STUDIO)"

build/dsdac-studio: src/studio.m src/studio-session.m src/studio-session.h src/studio-views.m src/studio-views.h src/vu-meter.c src/vu-meter.h src/front-panel.m src/front-panel.h src/panel-materials.m src/panel-materials.h src/app-language.h src/dsf.m src/dsf.h src/pcm-dsp.c src/pcm-dsp.h $(TRANSPORT)
	@mkdir -p build
	$(OBJC) -O3 $(USB) -framework AppKit -framework CoreText -framework AudioToolbox -framework Accelerate $(filter %.m %.c,$^) -o $@

.PHONY: check-studio
check-studio: studio
	$(studio-tests)

MONITOR = dist/Audio Meter.app
MONITOR_ARCHS = -arch arm64 -arch x86_64 -mmacosx-version-min=11.0
.PHONY: monitor
monitor: build/vu-monitor
	mkdir -p "$(MONITOR)/Contents/MacOS" "$(MONITOR)/Contents/Resources"
	cp src/Monitor.plist "$(MONITOR)/Contents/Info.plist"
	cp assets/MonitorIcon.icns "$(MONITOR)/Contents/Resources/"
	cp -R config/monitor/en.lproj config/monitor/ja.lproj "$(MONITOR)/Contents/Resources/"
	cp src/settings.html "$(MONITOR)/Contents/Resources/"
	cp build/vu-monitor "$(MONITOR)/Contents/MacOS/"
	xattr -cr "$(MONITOR)"
	codesign --force --sign - "$(MONITOR)"
	codesign --verify --strict --all-architectures "$(MONITOR)"

build/vu-monitor: src/system-monitor.m src/monitor-meter.c src/monitor-meter.h src/vu-meter.c src/vu-meter.h src/front-panel.m src/front-panel.h src/panel-materials.m src/panel-materials.h src/driver-settings.h src/app-language.h src/settings.html
	@mkdir -p build
	xcrun clang $(MONITOR_ARCHS) -fobjc-arc -O3 -Wall -Wextra -Werror -Werror=unguarded-availability -framework AppKit -framework CoreAudio -framework CoreText -framework AudioToolbox -framework AVFoundation -framework WebKit -framework Accelerate $(filter %.m %.c,$^) -o $@

.PHONY: monitor-icon
# Regenerates assets/MonitorIcon.icns from tools/monitor-icon.m.
monitor-icon: src/front-panel.m src/front-panel.h src/panel-materials.m src/panel-materials.h src/vu-meter.c src/vu-meter.h src/app-language.h tools/monitor-icon.m
	@mkdir -p build/MonitorIcon.iconset
	xcrun clang -fobjc-arc -O2 -Wall -Wextra -Werror -Isrc -framework AppKit -framework CoreText -framework CoreImage -framework Accelerate tools/monitor-icon.m src/front-panel.m src/panel-materials.m src/vu-meter.c -o build/monitor-icon
	build/monitor-icon build/MonitorIcon-1024.png
	for size in 16 32 128 256 512; do \
		sips -z $$size $$size build/MonitorIcon-1024.png --out build/MonitorIcon.iconset/icon_$${size}x$${size}.png >/dev/null; \
		sips -z $$((size*2)) $$((size*2)) build/MonitorIcon-1024.png --out build/MonitorIcon.iconset/icon_$${size}x$${size}@2x.png >/dev/null; \
	done
	iconutil -c icns build/MonitorIcon.iconset -o assets/MonitorIcon.icns

.PHONY: check-monitor
check-monitor: monitor
	xcrun clang $(MONITOR_ARCHS) -O3 -Wall -Wextra -Werror tests/monitor-meter.c src/monitor-meter.c src/vu-meter.c -framework Accelerate -o build/test-monitor-meter
	build/test-monitor-meter


.PHONY: app-zips
app-zips: studio monitor driver-panel
	ditto -c -k --sequesterRsrc --keepParent "$(STUDIO)" dist/DSDAC-Studio.zip
	ditto -c -k --sequesterRsrc --keepParent "$(MONITOR)" dist/Audio-Meter.zip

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
