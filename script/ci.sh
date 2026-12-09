#!/usr/bin/env bash
# The checks CI runs, runnable locally: script/ci.sh [lint|build|test|coverage|sanitize|app|all]
# Only one heavy job runs at a time. Nothing here touches the real network, Wi-Fi or pmset:
# tests use protocol-based fakes and loopback sockets.
set -euo pipefail
cd "$(dirname "$0")/.."

STRICT=(-Xswiftc -warnings-as-errors)

step() { printf '\n==> %s\n' "$*"; }

lint() {
  step "swift-format lint (strict)"
  swift format lint --strict --recursive Sources Tests Package.swift
  step "shell scripts parse"
  for f in script/*.sh; do bash -n "$f"; done
}

build() {
  step "debug build, strict concurrency, warnings as errors"
  swift build "${STRICT[@]}"
  step "release build"
  swift build -c release "${STRICT[@]}"
}

test_all() {
  step "tests (Swift Testing + XCTest), warnings as errors"
  swift test "${STRICT[@]}"
}

coverage() {
  step "tests with coverage and gate"
  ./script/coverage.sh
}

sanitize() {
  for s in thread address; do
    step "tests under $s sanitizer"
    swift test --sanitize="$s" --scratch-path ".build-$s"
    rm -rf ".build-$s"
  done
}

app() {
  step "bundle HostwatchBar menu bar app and verify"
  ./script/bundle-app.sh
  ./script/verify-app.sh
}

case "${1:-all}" in
  lint) lint ;;
  build) build ;;
  test) test_all ;;
  coverage) coverage ;;
  sanitize) sanitize ;;
  app) app ;;
  all) lint; build; coverage; sanitize; app ;;
  *) echo "usage: $0 [lint|build|test|coverage|sanitize|app|all]" >&2; exit 64 ;;
esac
