# hp-laserjet-macos-arm64
VERSION ?= 0.1.0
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

$(BUILD)/rastertohpjbig: src/rastertohpjbig.c $(JBIG) | $(BUILD)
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

pkg: all
	./packaging/build-pkg.sh $(VERSION)

clean:
	rm -rf $(BUILD) dist

.PHONY: all decoders test pkg clean
