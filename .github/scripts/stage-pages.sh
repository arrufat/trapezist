#!/usr/bin/env bash
# Assemble the GitHub Pages output directory from:
#   - SITE_DIR at /
#   - APP_DIR (or trapezist-web.tar.gz from the latest release) at /app/
#   - DEV_DIR (or the currently live /dev/ via manifest.txt) at /dev/
set -euo pipefail

SITE_DIR=${SITE_DIR:-site}
OUT_DIR=${OUT_DIR:-_site}
SITE_URL=${SITE_URL:-https://trapezist.arrufat.io}
REPO=${REPO:-${GITHUB_REPOSITORY:-arrufat/trapezist}}
APP_DIR=${APP_DIR:-}
DEV_DIR=${DEV_DIR:-}

SITE_URL=${SITE_URL%/}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
cp -a "$SITE_DIR/." "$OUT_DIR/"
touch "$OUT_DIR/.nojekyll"

if [[ -n "$APP_DIR" ]]; then
  mkdir -p "$OUT_DIR/app"
  cp -a "$APP_DIR/." "$OUT_DIR/app/"
else
  if assets=$(gh release view --repo "$REPO" --json assets --jq '.assets[].name' 2>"$tmp/gh.err"); then
    if printf '%s\n' "$assets" | grep -qx 'trapezist-web.tar.gz'; then
      gh release download --repo "$REPO" --pattern 'trapezist-web.tar.gz' --dir "$tmp"
      mkdir -p "$OUT_DIR/app"
      tar -xzf "$tmp/trapezist-web.tar.gz" -C "$OUT_DIR/app"
    else
      echo "No trapezist-web.tar.gz on latest release; skipping /app/."
    fi
  elif grep -qi 'release not found' "$tmp/gh.err"; then
    echo "No latest release yet; skipping /app/."
  else
    cat "$tmp/gh.err" >&2
    exit 1
  fi
fi

if [[ -n "$DEV_DIR" ]]; then
  mkdir -p "$OUT_DIR/dev"
  cp -a "$DEV_DIR/." "$OUT_DIR/dev/"
  (cd "$OUT_DIR/dev" && find . -type f ! -name manifest.txt | sed 's|^\./||' | sort) > "$OUT_DIR/dev/manifest.txt"
else
  code=$(curl -sS -L --retry 5 -w '%{http_code}' -o "$tmp/manifest.txt" "$SITE_URL/dev/manifest.txt")
  if [[ "$code" == "200" ]]; then
    mkdir -p "$OUT_DIR/dev"
    cfg="$tmp/curl.cfg"
    : > "$cfg"
    while IFS= read -r rel; do
      [[ -z "$rel" ]] && continue
      if [[ "$rel" == /* || "$rel" == *..* || ! "$rel" =~ ^[A-Za-z0-9._/@+-]+$ ]]; then
        echo "Refusing unsafe manifest entry: $rel" >&2
        exit 1
      fi
      printf 'url = "%s/dev/%s"\noutput = "%s/dev/%s"\n' "$SITE_URL" "$rel" "$OUT_DIR" "$rel" >> "$cfg"
    done < "$tmp/manifest.txt"
    if [[ -s "$cfg" ]]; then
      curl -fsSL --parallel --parallel-max 16 --retry 5 --create-dirs --config "$cfg"
    fi
    cp "$tmp/manifest.txt" "$OUT_DIR/dev/manifest.txt"
  elif [[ "$code" == "404" ]]; then
    echo "No live /dev/manifest.txt (404); skipping /dev/."
  else
    echo "Unexpected HTTP $code fetching $SITE_URL/dev/manifest.txt" >&2
    exit 1
  fi
fi
