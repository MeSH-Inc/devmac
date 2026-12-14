.PHONY: test build release universal install-local clean

PREFIX ?= $(HOME)/.local

test:
	swift test

build:
	swift build -c release

universal:
	swift build -c release --arch arm64 --arch x86_64

release:
	./scripts/release.sh

release-unsigned:
	./scripts/release.sh --unsigned-local

install-local: build
	install -d "$(PREFIX)/bin"
	install -m 0755 .build/release/yolomac "$(PREFIX)/bin/yolomac"
	@echo "Installed yolomac to $(PREFIX)/bin/yolomac"

clean:
	rm -rf .build dist
