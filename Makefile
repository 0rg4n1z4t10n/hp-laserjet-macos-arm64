# hp-laserjet-macos-arm64
# VERSION holds the release number; CI builds add -dev.N (BUILD_NUMBER=N).
VERSION ?= $(shell cat VERSION)$(if $(BUILD_NUMBER),-dev.$(BUILD_NUMBER),)
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-parameter
UNAME := $(shell uname -s)
ifeq ($(UNAME),Darwin)
ARCHFLAGS ?= -arch arm64 -arch x86_64
CFLAGS += -Wno-deprecated-declarations -mmacosx-version-min=11.0
LIBS = -lcups
else
ARCHFLAGS ?=
CFLAGS += -Wno-deprecated-declarations
LIBS = -lcups -lm
endif

JBIG = third_party/jbigkit/jbig.c third_party/jbigkit/jbig_ar.c
TOOLS = third_party/foo2zjs-tools
BUILD = build

all: $(BUILD)/rastertohpjbig $(BUILD)/arm2hpdl $(BUILD)/hpjbig-wifi

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/rastertohpjbig: src/rastertohpjbig.c src/hp-halftone.h $(JBIG) | $(BUILD)
	$(CC) $(ARCHFLAGS) $(CFLAGS) -DHPJBIG_VERSION='"$(VERSION)"' -Ithird_party/jbigkit -o $@ src/rastertohpjbig.c $(JBIG) $(LIBS)

$(BUILD)/arm2hpdl: $(TOOLS)/arm2hpdl.c | $(BUILD)
	$(CC) $(ARCHFLAGS) -O2 -w -o $@ $<

ifeq ($(UNAME),Darwin)
WIFILIBS = -framework IOKit -framework CoreFoundation
else
WIFILIBS =
endif
$(BUILD)/hpjbig-wifi: src/hpjbig-wifi.c | $(BUILD)
	$(CC) $(ARCHFLAGS) $(CFLAGS) -o $@ $< $(WIFILIBS)

ifeq ($(UNAME),Darwin)
$(BUILD)/hpjbig-firmwared: src/hpjbig-firmwared.c | $(BUILD)
	$(CC) $(ARCHFLAGS) $(CFLAGS) -o $@ $<
all: $(BUILD)/hpjbig-firmwared
endif

# Test-only decoders (native arch is enough)
$(BUILD)/zjsdecode: $(TOOLS)/zjsdecode.c $(JBIG) | $(BUILD)
	$(CC) -O2 -w -I$(TOOLS) -Ithird_party/jbigkit -o $@ $< $(JBIG)

$(BUILD)/xqxdecode: $(TOOLS)/xqxdecode.c $(JBIG) | $(BUILD)
	$(CC) -O2 -w -I$(TOOLS) -Ithird_party/jbigkit -o $@ $< $(JBIG)

decoders: $(BUILD)/zjsdecode $(BUILD)/xqxdecode

test: all decoders
	./tests/run-tests.sh
	./tests/wifi-test.sh

# The programs the installer ships are the Swift ones (memory-safe); the C
# build above stays as the reference the tests compare them with.
SWIFT_OUT = $(BUILD)/swift
SWIFT_ARCHS ?= --arch arm64 --arch x86_64
SWIFT_TOOLS = rastertohpjbig commandtohpjbig arm2hpdl hpjbig-wifi hpjbig-firmwared hpjbig-utility
swift: | $(BUILD)
	@grep -q '"$(VERSION)"' Sources/HPJBIGCore/Version.swift || \
	  printf '// Set by the Makefile from VERSION.\npublic let hpjbigVersion = "%s"\n' '$(VERSION)' > Sources/HPJBIGCore/Version.swift
	swift build -c release $(SWIFT_ARCHS)
	mkdir -p $(SWIFT_OUT)
	bin=$$(swift build -c release $(SWIFT_ARCHS) --show-bin-path); \
	for t in $(SWIFT_TOOLS); do cp "$$bin/$$t" $(SWIFT_OUT)/; done

pkg: swift
	./packaging/build-pkg.sh $(VERSION)

clean:
	rm -rf $(BUILD) dist

.PHONY: all decoders swift test pkg clean
