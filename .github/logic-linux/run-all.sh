#!/usr/bin/env bash
# Runs every Scripts/*-tests/run.sh and lists what failed.
set -uo pipefail
# Need a Mac: cast-hls-proxy-tests convert real audio and video with AudioToolbox and VideoToolbox.
mac_only=" cast-hls-proxy-tests "
failed=()
for t in Scripts/*-tests/run.sh; do
  name=$(basename "$(dirname "$t")")
  if [[ "$mac_only" == *" $name "* ]]; then echo "mac   $name (skipped here)"; continue; fi
  log="$RUNNER_TEMP/$name.log"; start=$SECONDS
  if zsh "$t" > "$log" 2>&1; then
    echo "ok    $name ($((SECONDS - start)) s)"
  else
    failed+=("$name"); echo "FAIL  $name ($((SECONDS - start)) s)"
    echo "::group::$name"; grep -v 'warning:' "$log" | tail -n 60 | cut -c1-300; echo "::endgroup::"
    grep -E 'error:' "$log" | sort -u | head -12 | cut -c1-240
  fi
done
[ ${#failed[@]} -eq 0 ] || { echo "::error::Failed: ${failed[*]}"; exit 1; }
