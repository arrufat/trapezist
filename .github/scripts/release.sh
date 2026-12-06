#!/usr/bin/env bash
# Attach files to the GitHub Release for $TAG, creating it if needed. Several workflows
# call this, in any order
set -euo pipefail
tag=${TAG:?}

if ! gh release view "$tag" > /dev/null 2>&1; then
  # Tags like 0.2.0-rc.1 make a pre-release
  prerelease=()
  [[ "$tag" == *-* ]] && prerelease=(--prerelease)
  # Fails if another workflow created it first
  gh release create "$tag" --verify-tag --generate-notes --title "Trapezist $tag" \
    "${prerelease[@]}" || gh release view "$tag" > /dev/null
fi
gh release upload "$tag" "$@" --clobber
