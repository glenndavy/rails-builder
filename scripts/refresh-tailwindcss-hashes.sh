#!/usr/bin/env bash
# Refresh tailwindcss-hashes.nix for the current platform.
#
# Iterates every version in tailwindcss-hashes.nix and builds the real
# fixed-output derivation from imports/make-tailwindcss.nix (same recipe,
# same committed bun.lock, same pinned nixpkgs and therefore same bun) with
# a placeholder hash, so Nix reports the hash that derivation actually
# produces. Updates the file in place when that differs from the committed
# hash, and adds entries for the current platform if missing.
#
# Do not reimplement the recipe here: a hand-rolled `bun install` hashes a
# different tree (and uses a different bun), so every hash looks drifted.
#
# Run locally on each platform you want hashes for, OR via the
# refresh-tailwindcss-hashes GH workflow which runs on x86_64-linux +
# aarch64-linux runners and PRs the result.
#
# Usage: scripts/refresh-tailwindcss-hashes.sh [--check] [VERSION...]
#   --check   exit 1 if any hash would change (CI assertion mode);
#             default behavior updates the file.
#   VERSION   only these versions (default: all)
#
# Requires: nix.

set -euo pipefail

CHECK_ONLY=0
only=()
for arg in "$@"; do
  if [[ "$arg" == "--check" ]]; then CHECK_ONLY=1; else only+=("$arg"); fi
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HASHES="$ROOT/tailwindcss-hashes.nix"

system=$(nix eval --impure --raw --expr 'builtins.currentSystem')
echo "Refreshing tailwindcss hashes for system: $system"

if [[ ${#only[@]} -gt 0 ]]; then
  versions=$(printf '%s\n' "${only[@]}")
else
  versions=$(nix eval --raw --file "$HASHES" \
    --apply 'h: builtins.concatStringsSep "\n" (builtins.attrNames h)' | sort -V)
fi
echo "Checking $(echo "$versions" | wc -l) versions in $HASHES"

drift=0
errors=0
declare -A new_hashes

for v in $versions; do
  # Current hash for this platform (or empty if missing)
  current=$(nix eval --raw --file "$HASHES" \
    --apply "h: h.\"$v\".npmDeps.\"$system\" or \"\"" 2>/dev/null || echo "")

  # The real derivation with a placeholder hash: it always builds, fails
  # with a hash mismatch, and the "got:" line is the true hash.
  log=$(nix build --no-link --impure --expr "
    let
      nixpkgs = builtins.fetchTree (builtins.fromJSON (builtins.readFile $ROOT/flake.lock)).nodes.nixpkgs.locked;
      pkgs = import nixpkgs { system = \"$system\"; };
      tailwindcss = import $ROOT/imports/make-tailwindcss.nix {
        inherit pkgs;
        version = \"$v\";
        tailwindcssHashes = import $HASHES;
      };
    in tailwindcss.src.overrideAttrs (_: { outputHash = pkgs.lib.fakeHash; })
  " 2>&1) || true
  computed=$(echo "$log" | sed -n 's/^ *got: *\(sha256-[A-Za-z0-9+/=]*\).*/\1/p' | tail -1)

  if [[ -z "$computed" ]]; then
    echo "  ⚠ $v: build failed without reporting a hash:"
    echo "$log" | tail -5 | sed 's/^/      /'
    errors=1
  elif [[ "$current" == "$computed" ]]; then
    echo "  ✓ $v: $computed (unchanged)"
  elif [[ -z "$current" ]]; then
    echo "  + $v: $computed (new for $system)"
    new_hashes[$v]="$computed"
    drift=1
  else
    echo "  Δ $v: $current → $computed"
    new_hashes[$v]="$computed"
    drift=1
  fi
done

if [[ $errors -ne 0 ]]; then
  echo "Some versions could not be built; not treating that as drift."
  [[ $drift -eq 0 ]] && exit 2
fi

if [[ $drift -eq 0 ]]; then
  echo "All hashes up-to-date for $system."
  exit 0
fi

if [[ $CHECK_ONLY -eq 1 ]]; then
  echo "Drift detected. Run without --check to update $HASHES."
  exit 1
fi

# Patch tailwindcss-hashes.nix in place. For each version with drift:
# - If the system entry exists, replace its value
# - If the system entry doesn't exist, insert a new line before the
#   closing `};` of the npmDeps block
for v in "${!new_hashes[@]}"; do
  h="${new_hashes[$v]}"
  has_entry=$(nix eval --json --file "$HASHES" \
    --apply "f: (f.\"$v\".npmDeps ? \"$system\")" 2>/dev/null || echo "false")

  if [[ "$has_entry" == "true" ]]; then
    # Replace existing system value within this version block.
    # Match the version's npmDeps subblock and substitute just the
    # one system line. Using awk for clarity over multi-line sed.
    awk -v ver="$v" -v sys="$system" -v hash="$h" '
      $0 ~ "^  \"" ver "\" = \\{" { in_v=1 }
      in_v && /npmDeps = \{/ { in_d=1 }
      in_d && $0 ~ "\"" sys "\" = " {
        sub(/"sha256-[^"]*"/, "\"" hash "\"")
      }
      in_d && /^    \};$/ { in_d=0 }
      in_v && /^  \};$/ { in_v=0 }
      { print }
    ' "$HASHES" > "$HASHES.tmp" && mv "$HASHES.tmp" "$HASHES"
  else
    # Insert a new system line inside the npmDeps block of this version.
    awk -v ver="$v" -v sys="$system" -v hash="$h" '
      $0 ~ "^  \"" ver "\" = \\{" { in_v=1 }
      in_v && /npmDeps = \{/ { in_d=1; print; next }
      in_d && /^    \};$/ {
        print "      \"" sys "\" = \"" hash "\";"
        in_d=0
      }
      in_v && /^  \};$/ { in_v=0 }
      { print }
    ' "$HASHES" > "$HASHES.tmp" && mv "$HASHES.tmp" "$HASHES"
  fi
  echo "  → updated $HASHES: $v.$system = $h"
done

echo "Done. Inspect $HASHES, commit, push."

if [[ $errors -ne 0 ]]; then exit 2; fi
