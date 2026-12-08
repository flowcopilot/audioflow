#!/usr/bin/env bash
# Run each optional profile by itself: scripts/docker-test.sh scripts/test-profiles.sh
set -euo pipefail

export MIX_ENV=test AUDIOFLOW_SFU=0 AUDIOFLOW_MOQ=0

run_profile() (
  local profile=$1
  export AUDIOFLOW_MEDIA=0 AUDIOFLOW_ML=0 AUDIOFLOW_WEBRTC=0

  case "$profile" in
    media) export AUDIOFLOW_MEDIA=1 ;;
    ml) export AUDIOFLOW_ML=1 ;;
    webrtc) export AUDIOFLOW_WEBRTC=1 ;;
  esac

  printf 'Testing the %s profile\n' "$profile"
  mix deps.get --check-locked >/dev/null
  mix test --warnings-as-errors
)

run_profile media
run_profile ml
run_profile webrtc
