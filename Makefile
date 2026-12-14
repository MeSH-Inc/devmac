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
	install -m 0755 .build/release/devmac "$(PREFIX)/bin/devmac"
	@echo "Installed devmac to $(PREFIX)/bin/devmac"

clean:
	rm -rf .build dist
