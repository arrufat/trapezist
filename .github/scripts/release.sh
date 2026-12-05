#!/usr/bin/env bash
# Attach the files given to the GitHub Release for $TAG, creating the release if there is
# none yet. The Windows and Flatpak workflows both call it, in whichever order they finish.
set -euo pipefail
tag=${TAG:?}

if ! gh release view "$tag" > /dev/null 2>&1; then
  # A version with a pre-release part, such as 0.2.0-rc.1, makes a pre-release
  prerelease=()
  [[ "$tag" == *-* ]] && prerelease=(--prerelease)
  # When the other workflow creates it first, this fails: upload to that one
  gh release create "$tag" --verify-tag --generate-notes --title "Trapezist $tag" \
    "${prerelease[@]}" || gh release view "$tag" > /dev/null
fi
gh release upload "$tag" "$@" --clobber
