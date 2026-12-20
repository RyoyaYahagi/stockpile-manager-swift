#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
"${SWIFTC:-swiftc}" -swift-version 6 \
  Stockpile/Models/AppDesignPreference.swift \
  Stockpile/Models/ReadinessFoundation.swift \
  scripts/ReadinessDomainChecks.swift \
  -o "$tmp/readiness-check"
"$tmp/readiness-check"
