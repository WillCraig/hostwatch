.PHONY: all build test lint format coverage sanitize app ci clean

all: build

build:
	./script/ci.sh build

test:
	./script/ci.sh test

lint:
	./script/ci.sh lint

format:
	swift format -i -r Sources Tests Package.swift

coverage:
	./script/ci.sh coverage

sanitize:
	./script/ci.sh sanitize

app:
	./script/bundle-app.sh
	./script/verify-app.sh

# The same checks CI runs.
ci:
	./script/ci.sh all

clean:
	swift package clean
	rm -rf .build build-app bin coverage
