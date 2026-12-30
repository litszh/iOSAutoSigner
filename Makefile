# iOSAutoSigner — build a signed app bundle so macOS can grant Automation.
SWIFTC ?= swiftc
SRC = Sources/iOSAutoSigner/main.swift
APP = bin/iOSAutoSigner.app
CONTENTS = $(APP)/Contents
EXEC = $(CONTENTS)/MacOS/ios-autosigner
INFO_PLIST = Packaging/Info.plist
CODESIGN_ID ?= Apple Development: you@example.com (YOURCERTID)
BUNDLE_ID ?= org.iosautosigner.helper

all: $(EXEC)

$(EXEC): $(SRC) $(INFO_PLIST) Makefile
	@mkdir -p $(CONTENTS)/MacOS
	$(SWIFTC) -O -o $(EXEC).tmp $(SRC) -framework ApplicationServices -framework CoreGraphics
	@mv -f $(EXEC).tmp $(EXEC)
	@cp $(INFO_PLIST) $(CONTENTS)/Info.plist
	codesign --force --sign "$(CODESIGN_ID)" --identifier "$(BUNDLE_ID)" $(APP)
	codesign --verify --deep --strict $(APP)
	@rm -f bin/ios-autosigner bin/ios-autosigner.tmp

install: all
	./scripts/install.sh

clean:
	rm -rf $(APP) bin/ios-autosigner bin/ios-autosigner.tmp

.PHONY: all install clean
