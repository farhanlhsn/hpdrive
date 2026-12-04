PREFIX    ?= $(HOME)/.local/share/hpdrive
BINLINK   ?= $(HOME)/.local/bin/hpdrive
LABEL     := local.hpdrive
PLIST     := $(HOME)/Library/LaunchAgents/$(LABEL).plist
LOG       := $(HOME)/Library/Logs/hpdrive.log
UID       := $(shell id -u)

SOURCES   := $(wildcard Sources/*.swift)

.PHONY: all build install uninstall run clean dmg

all: build

build: .build/hpdrive

.build/hpdrive: $(SOURCES)
	@mkdir -p .build
	swiftc -O -swift-version 5 $(SOURCES) -o $@

## Install the binary and a LaunchAgent that starts it at login.
install: build
	@mkdir -p $(PREFIX) $(dir $(BINLINK)) $(HOME)/Library/LaunchAgents
	-@launchctl bootout gui/$(UID)/$(LABEL) 2>/dev/null; sleep 1
	cp .build/hpdrive $(PREFIX)/hpdrive
	ln -sf $(PREFIX)/hpdrive $(BINLINK)
	@printf '%s\n' \
	'<?xml version="1.0" encoding="UTF-8"?>' \
	'<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
	'<plist version="1.0"><dict>' \
	'  <key>Label</key><string>$(LABEL)</string>' \
	'  <key>ProgramArguments</key><array><string>$(PREFIX)/hpdrive</string><string>run</string></array>' \
	'  <key>RunAtLoad</key><true/>' \
	'  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>' \
	'  <key>LimitLoadToSessionType</key><string>Aqua</string>' \
	'  <key>StandardOutPath</key><string>$(LOG)</string>' \
	'  <key>StandardErrorPath</key><string>$(LOG)</string>' \
	'</dict></plist>' > $(PLIST)
	plutil -lint $(PLIST)
	launchctl bootstrap gui/$(UID) $(PLIST)
	@echo "Installed. Plug in an Android phone (File transfer mode) and it appears in Finder."

uninstall:
	-launchctl bootout gui/$(UID)/$(LABEL)
	rm -f $(PLIST) $(BINLINK) $(PREFIX)/hpdrive $(PREFIX)/current-url
	-rmdir $(PREFIX)/mnt $(PREFIX) 2>/dev/null
	@echo "Uninstalled."

## Run in the foreground with request logging (stop the LaunchAgent first).
run: build
	HPDRIVE_DEBUG=1 .build/hpdrive

## Build a universal hpdrive.app and .dmg into .build/release (VERSION=x.y.z).
dmg:
	scripts/build-dmg.sh $(VERSION)

clean:
	rm -rf .build
