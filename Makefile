# SPDX-License-Identifier: Apache-2.0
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

BUILD = build
# foo2zjs (with JBIG-KIT) at a pinned commit, downloaded by the build.
TOOLS = $(BUILD)/foo2zjs-src
JBIG = $(TOOLS)/jbig.c $(TOOLS)/jbig_ar.c

# The installer ships foo2zjs, foo2xqx and arm2hpdl as they come, built from
# that download, and the margins foo2zjs's wrappers use (see the script).
all: $(BUILD)/foo2zjs $(BUILD)/foo2xqx $(BUILD)/arm2hpdl $(BUILD)/foo2zjs-margins.txt $(BUILD)/hpjbig-wifi

$(BUILD):
	mkdir -p $(BUILD)

$(TOOLS)/.fetched: third_party/fetch-foo2zjs.sh third_party/foo2zjs.patch | $(BUILD)
	./third_party/fetch-foo2zjs.sh $(TOOLS)
	touch $@

$(JBIG) $(TOOLS)/foo2zjs.c $(TOOLS)/foo2xqx.c $(TOOLS)/arm2hpdl.c $(TOOLS)/zjsdecode.c $(TOOLS)/xqxdecode.c: $(TOOLS)/.fetched

$(BUILD)/foo2zjs: $(TOOLS)/foo2zjs.c $(JBIG) | $(BUILD)
	$(CC) $(ARCHFLAGS) -O2 -w -I$(TOOLS) -o $@ $< $(JBIG)

$(BUILD)/foo2xqx: $(TOOLS)/foo2xqx.c $(JBIG) | $(BUILD)
	$(CC) $(ARCHFLAGS) -O2 -w -I$(TOOLS) -o $@ $< $(JBIG)

$(BUILD)/foo2zjs-margins.txt: $(TOOLS)/.fetched third_party/foo2zjs-margins.sh
	./third_party/foo2zjs-margins.sh $(TOOLS) > $@.tmp
	mv $@.tmp $@

$(BUILD)/arm2hpdl: $(TOOLS)/arm2hpdl.c | $(BUILD)
	$(CC) $(ARCHFLAGS) -O2 -w -o $@ $<

ifeq ($(UNAME),Darwin)
WIFILIBS = -framework IOKit -framework CoreFoundation
else
WIFILIBS =
endif
$(BUILD)/hpjbig-wifi: src/hpjbig-wifi.c src/ledm.c src/wifi.h | $(BUILD)
	$(CC) $(ARCHFLAGS) $(CFLAGS) -o $@ src/hpjbig-wifi.c src/ledm.c $(WIFILIBS)

ifeq ($(UNAME),Darwin)
$(BUILD)/hpjbig-firmwared: src/hpjbig-firmwared.c | $(BUILD)
	$(CC) $(ARCHFLAGS) $(CFLAGS) -o $@ $<
all: $(BUILD)/hpjbig-firmwared
endif

# Test-only decoders (native arch is enough)
$(BUILD)/zjsdecode: $(TOOLS)/zjsdecode.c $(JBIG) | $(BUILD)
	$(CC) -O2 -w -I$(TOOLS) -o $@ $< $(JBIG)

$(BUILD)/xqxdecode: $(TOOLS)/xqxdecode.c $(JBIG) | $(BUILD)
	$(CC) -O2 -w -I$(TOOLS) -o $@ $< $(JBIG)

decoders: $(BUILD)/zjsdecode $(BUILD)/xqxdecode

test: all decoders
	./tests/run-tests.sh
	./tests/wifi-test.sh

# Our own programs in the installer are the Swift ones.
SWIFT_OUT = $(BUILD)/swift
SWIFT_ARCHS ?= --arch arm64 --arch x86_64
SWIFT_TOOLS = rastertohpjbig commandtohpjbig hpjbig-wifi hpjbig-firmwared hpjbig-utility
swift: | $(BUILD)
	@grep -q '"$(VERSION)"' Sources/HPJBIGCore/Version.swift || \
	  printf '// SPDX-License-Identifier: Apache-2.0\n// Set by the Makefile from VERSION.\npublic let hpjbigVersion = "%s"\n' '$(VERSION)' > Sources/HPJBIGCore/Version.swift
	swift build -c release $(SWIFT_ARCHS)
	mkdir -p $(SWIFT_OUT)
	bin=$$(swift build -c release $(SWIFT_ARCHS) --show-bin-path); \
	for t in $(SWIFT_TOOLS); do cp "$$bin/$$t" $(SWIFT_OUT)/; done

pkg: swift all
	./packaging/build-pkg.sh $(VERSION)

clean:
	rm -rf $(BUILD) dist

.PHONY: all decoders swift test pkg clean
