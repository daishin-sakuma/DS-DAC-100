# The driver's sources besides src/driver.mm, which builds as one translation
# unit with its src/driver-*.h parts. Read by the Makefile (its tests link the
# same objects; the tools link the transport), by projects that build on the
# transport and by scripts/build-driver.sh, which parses this file itself:
# keep each list on one line, `NAME = name name ...`, names without src/ and
# the extension, no continuation lines and no other make syntax.

# The USB transport (Objective-C). tests/reconnect.mm stands in for it.
DRIVER_TRANSPORT = usb playback
# Objective-C
DRIVER_OBJC = driver-settings
# C
DRIVER_C = driver-dsp pcm-dsp vu-meter monitor-meter
