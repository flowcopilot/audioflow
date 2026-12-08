#!/usr/bin/env bash
# Scan the committed source tree without including installed dependencies or local files.
set -euo pipefail

snapshot=$(mktemp -d)
trap 'rm -rf "$snapshot"' EXIT
git archive HEAD | tar -xf - -C "$snapshot"
gitleaks dir --redact --no-banner "$snapshot"
