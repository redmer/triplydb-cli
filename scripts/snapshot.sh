#!/usr/bin/env bash
# snapshot.sh — check the upstream triplydb binary, build the Docker image,
# extract all verb/subcommand help texts and verb options, diff them against
# committed snapshots in snapshots/, and report any changes.
#
# Usage:
#   scripts/snapshot.sh [--update]
#
#   --update   Overwrite the committed snapshots with the current output.
#              Use this to record a new baseline after a deliberate CLI update.
#
# Exit codes:
#   0  No changes detected
#   1  One or more snapshots differ from the committed baseline

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SNAPSHOT_DIR="$REPO_ROOT/snapshots"
BINARY_URL="https://static.triply.cc/cli/triplydb-linux"
IMAGE="triplydb-cli-snapshot-test"
PLATFORM="linux/amd64"
UPDATE=false

for arg in "$@"; do
  case "$arg" in
    --update) UPDATE=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

# Helper: extract normalized sorted options (one per line) from a verb's --help output
extract_options() {
  awk '/^[[:space:]]+-/ {
    sub(/^[[:space:]]+/, "");
    sub(/[[:space:]]{2,}.*$/, "");
    print
  }' | sort
}

# ---------------------------------------------------------------------------
# 0. Check upstream binary HTTP metadata (ETag / Last-Modified / Content-Length)
# ---------------------------------------------------------------------------
echo "==> Checking upstream binary metadata..."
BINARY_META=$(curl -fsIL "$BINARY_URL" | tr -d '\r' | awk -F': *' '
  BEGIN { IGNORECASE = 1 }
  /^(etag|last-modified|content-length):/ {
    key = tolower($1)
    val = substr($0, length($1) + 3)
    vals[key] = val
  }
  END {
    if ("etag" in vals)           print "etag: " vals["etag"]
    if ("last-modified" in vals)  print "last-modified: " vals["last-modified"]
    if ("content-length" in vals) print "content-length: " vals["content-length"]
  }
')

# ---------------------------------------------------------------------------
# 1. Build the image so we always test the latest downloaded binary
# ---------------------------------------------------------------------------
echo "==> Building Docker image ($PLATFORM)..."
docker build --platform "$PLATFORM" -q -t "$IMAGE" "$REPO_ROOT"

# ---------------------------------------------------------------------------
# 2. Run --help and extract the list of subcommand verbs
# ---------------------------------------------------------------------------
# The Triply CLI lists subcommands as lines indented with spaces followed by
# the command name and a description, e.g.:
#   Commands:
#     import-from-file  Import RDF files …
#     upload-asset      Upload binary assets …
# We extract the first word on each such line.
echo "==> Extracting verb list..."
RAW_HELP=$(docker run --rm --platform "$PLATFORM" "$IMAGE" --help 2>&1 | tr -d '\r' || true)
VERBS=$(echo "$RAW_HELP" \
  | awk '/^[[:space:]]+[a-z]/ && !/^[[:space:]]+-/ { print $1 }' \
  | grep -v '^help$' \
  | sort)

if [ -z "$VERBS" ]; then
  echo "ERROR: No subcommands found in --help output. Raw output:" >&2
  echo "$RAW_HELP" >&2
  exit 1
fi

mkdir -p "$SNAPSHOT_DIR"

# ---------------------------------------------------------------------------
# 3. If --update: write fresh snapshots and exit
# ---------------------------------------------------------------------------
if [ "$UPDATE" = true ]; then
  echo "==> Writing updated snapshots..."
  printf '%s\n' "$BINARY_META" > "$SNAPSHOT_DIR/binary-meta.txt"
  echo "  wrote snapshots/binary-meta.txt"
  printf '%s\n' "$VERBS" > "$SNAPSHOT_DIR/verbs.txt"
  echo "  wrote snapshots/verbs.txt"
  while IFS= read -r verb; do
    VERB_HELP=$(docker run --rm --platform "$PLATFORM" "$IMAGE" "$verb" --help 2>&1 | tr -d '\r' || true)
    printf '%s\n' "$VERB_HELP" > "$SNAPSHOT_DIR/${verb}.txt"
    echo "  wrote snapshots/${verb}.txt"
    printf '%s\n' "$VERB_HELP" | extract_options > "$SNAPSHOT_DIR/${verb}.options.txt"
    echo "  wrote snapshots/${verb}.options.txt"
  done <<< "$VERBS"
  echo "==> Done. Commit the updated files in snapshots/ to record the new baseline."
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. Diff mode: compare against committed snapshots
# ---------------------------------------------------------------------------
CHANGED=false
DIFF_OUTPUT=""

# 4a. Upstream binary metadata
META_SNAPSHOT="$SNAPSHOT_DIR/binary-meta.txt"
if [ ! -f "$META_SNAPSHOT" ]; then
  echo "WARNING: $META_SNAPSHOT does not exist. Run with --update to create an initial baseline."
  CHANGED=true
  DIFF_OUTPUT+=$'\n'"### snapshots/binary-meta.txt (new — no baseline)"$'\n''```'$'\n'"$BINARY_META"$'\n''```'$'\n'
else
  META_DIFF=$(diff --label "snapshots/binary-meta.txt (baseline)" \
                   --label "snapshots/binary-meta.txt (current)" \
                   -u "$META_SNAPSHOT" <(echo "$BINARY_META") || true)
  if [ -n "$META_DIFF" ]; then
    CHANGED=true
    DIFF_OUTPUT+=$'\n'"### snapshots/binary-meta.txt"$'\n''```diff'$'\n'"$META_DIFF"$'\n''```'$'\n'
  fi
fi

# 4b. Verb list
VERBS_SNAPSHOT="$SNAPSHOT_DIR/verbs.txt"
if [ ! -f "$VERBS_SNAPSHOT" ]; then
  echo "WARNING: $VERBS_SNAPSHOT does not exist. Run with --update to create an initial baseline."
  CHANGED=true
  DIFF_OUTPUT+=$'\n'"### snapshots/verbs.txt (new — no baseline)"$'\n'
  DIFF_OUTPUT+="$VERBS"$'\n'
else
  VERBS_DIFF=$(diff --label "snapshots/verbs.txt (baseline)" \
                    --label "snapshots/verbs.txt (current)" \
                    -u "$VERBS_SNAPSHOT" <(echo "$VERBS") || true)
  if [ -n "$VERBS_DIFF" ]; then
    CHANGED=true
    DIFF_OUTPUT+=$'\n'"### snapshots/verbs.txt"$'\n''```diff'$'\n'"$VERBS_DIFF"$'\n''```'$'\n'
  fi
fi

# 4c. Per-verb help and options
# Use the union of committed verbs and currently found verbs
KNOWN_VERBS=()
if [ -f "$VERBS_SNAPSHOT" ]; then
  while IFS= read -r v; do KNOWN_VERBS+=("${v%$'\r'}"); done < "$VERBS_SNAPSHOT"
fi
while IFS= read -r v; do
  if [[ ! " ${KNOWN_VERBS[*]} " =~ " ${v} " ]]; then
    KNOWN_VERBS+=("$v")
  fi
done <<< "$VERBS"

for verb in "${KNOWN_VERBS[@]}"; do
  VERB_SNAPSHOT="$SNAPSHOT_DIR/${verb}.txt"
  OPTIONS_SNAPSHOT="$SNAPSHOT_DIR/${verb}.options.txt"
  CURRENT_HELP=$(docker run --rm --platform "$PLATFORM" "$IMAGE" "$verb" --help 2>&1 | tr -d '\r' || true)
  CURRENT_OPTIONS=$(printf '%s\n' "$CURRENT_HELP" | extract_options)

  if [ ! -f "$OPTIONS_SNAPSHOT" ]; then
    CHANGED=true
    DIFF_OUTPUT+=$'\n'"### snapshots/${verb}.options.txt (new — no baseline)"$'\n''```'$'\n'"$CURRENT_OPTIONS"$'\n''```'$'\n'
  else
    OPTIONS_DIFF=$(diff --label "snapshots/${verb}.options.txt (baseline)" \
                        --label "snapshots/${verb}.options.txt (current)" \
                        -u "$OPTIONS_SNAPSHOT" <(echo "$CURRENT_OPTIONS") || true)
    if [ -n "$OPTIONS_DIFF" ]; then
      CHANGED=true
      DIFF_OUTPUT+=$'\n'"### snapshots/${verb}.options.txt"$'\n''```diff'$'\n'"$OPTIONS_DIFF"$'\n''```'$'\n'
    fi
  fi

  if [ ! -f "$VERB_SNAPSHOT" ]; then
    CHANGED=true
    DIFF_OUTPUT+=$'\n'"### snapshots/${verb}.txt (new verb — no baseline)"$'\n''```'$'\n'"$CURRENT_HELP"$'\n''```'$'\n'
  else
    VERB_DIFF=$(diff --label "snapshots/${verb}.txt (baseline)" \
                     --label "snapshots/${verb}.txt (current)" \
                     -u "$VERB_SNAPSHOT" <(echo "$CURRENT_HELP") || true)
    if [ -n "$VERB_DIFF" ]; then
      CHANGED=true
      DIFF_OUTPUT+=$'\n'"### snapshots/${verb}.txt"$'\n''```diff'$'\n'"$VERB_DIFF"$'\n''```'$'\n'
    fi
  fi
done

# ---------------------------------------------------------------------------
# 5. Report
# ---------------------------------------------------------------------------
if [ "$CHANGED" = true ]; then
  echo "==> CHANGES DETECTED in triplydb CLI help output:"
  echo "$DIFF_OUTPUT"
  # Write diff to a temp file so the CI workflow can read it
  DIFF_FILE="$REPO_ROOT/snapshot-diff.md"
  {
    echo "## triplydb CLI help output changed"
    echo ""
    echo "The weekly snapshot check detected changes in the \`triplydb\` CLI help output."
    echo "Review the diff below and update the committed snapshots if the change is intentional:"
    echo ""
    echo "\`\`\`"
    echo "scripts/snapshot.sh --update"
    echo "git add snapshots/"
    echo "git commit -m 'chore: update triplydb CLI snapshots'"
    echo "\`\`\`"
    echo ""
    echo "$DIFF_OUTPUT"
  } > "$DIFF_FILE"
  echo "(Full diff written to snapshot-diff.md)"
  exit 1
else
  echo "==> No changes detected. Snapshots are up to date."
  exit 0
fi
