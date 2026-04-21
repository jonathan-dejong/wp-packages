#!/usr/bin/env bash
set -euo pipefail

# Migrate composer.json (and composer.lock) from WPackagist to WP Packages
# https://wp-packages.org/wp-packages-vs-wpackagist

# --dry-run / -n: show a summary of what would change without modifying files.
DRY_RUN=false
COMPOSER_FILE=""

for arg in "$@"; do
  case "$arg" in
    --dry-run|-n) DRY_RUN=true ;;
    *) COMPOSER_FILE="$arg" ;;
  esac
done

COMPOSER_FILE="${COMPOSER_FILE:-composer.json}"
LOCK_FILE="${COMPOSER_FILE%.json}.lock"

if ! command -v jq &>/dev/null; then
  echo "Error: jq is required. Install it with:"
  echo "  brew install jq    # macOS"
  echo "  apt install jq     # Debian/Ubuntu"
  exit 1
fi

if [[ ! -f "$COMPOSER_FILE" ]]; then
  echo "Error: $COMPOSER_FILE not found"
  exit 1
fi

HAS_LOCK=false
[[ -f "$LOCK_FILE" ]] && HAS_LOCK=true

if $DRY_RUN; then
  echo "Dry run — no files will be modified."
fi

# Detect indent from composer.json: find first indented line and count leading spaces
INDENT=$(awk '/^[ \t]+[^ \t]/ { match($0, /^[ \t]+/); print RLENGTH; exit }' "$COMPOSER_FILE")
if [[ -z "$INDENT" || "$INDENT" -lt 1 ]]; then
  INDENT=4
fi

# ---- Shared jq helpers, injected into each filter below ----
read -r -d '' JQ_HELPERS <<'JQ' || true
  # Rename a single "wpackagist-plugin/foo" or "wpackagist-theme/foo" string.
  def rename_pkg_str:
    if type != "string" then .
    elif startswith("wpackagist-plugin/") then "wp-plugin/" + ltrimstr("wpackagist-plugin/")
    elif startswith("wpackagist-theme/")  then "wp-theme/"  + ltrimstr("wpackagist-theme/")
    else . end;

  # Rename package keys in an object keyed by package name.
  def rename_pkg_keys:
    to_entries | map(.key |= rename_pkg_str) | from_entries;

  def is_wpackagist_repo:
    ((.url // "") | test("wpackagist\\.org"))
    or ((.name // "") == "wpackagist");

  def wp_packages_repo:
    { "name": "wp-packages", "type": "composer", "url": "https://repo.wp-packages.org" };

  # Swap wpackagist repository for wp-packages (handles both array and object formats).
  def migrate_repositories:
    if .repositories then
      if (.repositories | type) == "array" then
        .repositories = [ (.repositories[] | select(is_wpackagist_repo | not)), wp_packages_repo ]
      else
        .repositories |= (
          to_entries | map(select(.value | is_wpackagist_repo | not)) | from_entries
        )
        | .repositories["wp-packages"] = (wp_packages_repo | del(.name))
      end
    else . end;
JQ

# ---- Filter for composer.json ----
JSON_FILTER="$JQ_HELPERS"'
  (if .require            then .require            |= rename_pkg_keys else . end) |
  (if .["require-dev"]    then .["require-dev"]    |= rename_pkg_keys else . end) |
  (if .extra.patches      then .extra.patches      |= rename_pkg_keys else . end) |
  (if .extra["installer-paths"] then
    .extra["installer-paths"] |= (
      to_entries | map(.value |= map(rename_pkg_str)) | from_entries
    )
  else . end) |
  migrate_repositories
'

# ---- Filter for composer.lock ----
# Renames locked package names and sets notification-url on renamed packages.
# Dist/source URLs point at wordpress.org (the real CDN), not wpackagist.org,
# so they remain valid as-is.
# content-hash is left alone — composer will flag it stale on next run.
LOCK_FILTER="$JQ_HELPERS"'
  def migrate_package_entry:
    if (.name // "") | test("^wpackagist-(plugin|theme)/") then
      .name |= rename_pkg_str
      | ."notification-url" = "https://wp-packages.org/downloads"
    else . end;

  (if .packages       then .packages       |= map(migrate_package_entry) else . end) |
  (if .["packages-dev"] then .["packages-dev"] |= map(migrate_package_entry) else . end) |
  migrate_repositories
'

# Run a filter over a file, writing to "$file.tmp"
run_filter() {
  local file="$1" filter="$2"
  jq --indent "$INDENT" "$filter" "$file" > "${file}.tmp"
}

echo "Migrating $COMPOSER_FILE from WPackagist to WP Packages..."
run_filter "$COMPOSER_FILE" "$JSON_FILTER"

if $HAS_LOCK; then
  echo "Migrating $LOCK_FILE..."
  run_filter "$LOCK_FILE" "$LOCK_FILTER"
fi

if $DRY_RUN; then
  # --- composer.json summary ---
  RENAMED=$(jq -r '
    [
      (.require // {} | to_entries[]),
      (.["require-dev"] // {} | to_entries[]),
      (.extra.patches // {} | to_entries[])
    ][]
    | select(.key | test("^wpackagist-(plugin|theme)/"))
    | [
        .key,
        (if (.key | startswith("wpackagist-plugin/")) then
          "wp-plugin/" + (.key | ltrimstr("wpackagist-plugin/"))
        else
          "wp-theme/" + (.key | ltrimstr("wpackagist-theme/"))
        end)
      ]
    | @tsv
  ' "$COMPOSER_FILE")

  RENAMED_PATHS=$(jq -r '
    (.extra["installer-paths"] // {} | to_entries[].value[])
    | select(test("^wpackagist-(plugin|theme)/"))
    | [
        .,
        (if startswith("wpackagist-plugin/") then
          "wp-plugin/" + ltrimstr("wpackagist-plugin/")
        else
          "wp-theme/" + ltrimstr("wpackagist-theme/")
        end)
      ]
    | @tsv
  ' "$COMPOSER_FILE")

  REMOVED_REPOS=$(jq -r '
    (.repositories // {}) |
    if type == "array" then
      .[] | select((.url // "") | test("wpackagist\\.org")) | .url
    else
      to_entries[] | select(.value.url // "" | test("wpackagist\\.org")) | .value.url
    end
  ' "$COMPOSER_FILE")

  echo ""
  echo "=== $COMPOSER_FILE ==="

  if [[ -n "$RENAMED" ]]; then
    echo "Packages to be renamed:"
    while IFS=$'\t' read -r from to; do
      printf "  %s  →  %s\n" "$from" "$to"
    done <<< "$RENAMED"
  fi

  if [[ -n "$RENAMED_PATHS" ]]; then
    echo ""
    echo "References in extra.installer-paths to be renamed:"
    while IFS=$'\t' read -r from to; do
      printf "  %s  →  %s\n" "$from" "$to"
    done <<< "$RENAMED_PATHS"
  fi

  echo ""
  echo "Repository changes:"
  if [[ -n "$REMOVED_REPOS" ]]; then
    while IFS= read -r url; do
      echo "  - $url  (removed)"
    done <<< "$REMOVED_REPOS"
  fi
  echo "  + https://repo.wp-packages.org  (wp-packages added)"

  rm "${COMPOSER_FILE}.tmp"

  # --- composer.lock summary ---
  if $HAS_LOCK; then
    LOCK_PKGS=$(jq -r '
      [ (.packages // [])[], (.["packages-dev"] // [])[] ]
      | map(select(.name | test("^wpackagist-(plugin|theme)/")))
      | .[]
      | [
          .name,
          (if (.name | startswith("wpackagist-plugin/")) then
            "wp-plugin/" + (.name | ltrimstr("wpackagist-plugin/"))
          else
            "wp-theme/" + (.name | ltrimstr("wpackagist-theme/"))
          end)
        ]
      | @tsv
    ' "$LOCK_FILE")

    echo ""
    echo "=== $LOCK_FILE ==="
    if [[ -n "$LOCK_PKGS" ]]; then
      echo "Locked packages to be renamed (+ notification-url set):"
      while IFS=$'\t' read -r from to; do
        printf "  %s  →  %s\n" "$from" "$to"
      done <<< "$LOCK_PKGS"
    fi
    echo ""
    echo "Note: content-hash will become stale. Run 'composer update --lock' after migration."

    rm "${LOCK_FILE}.tmp"
  fi

  echo ""
  echo "Dry run complete. Run without --dry-run to apply these changes."
else
  mv "${COMPOSER_FILE}.tmp" "$COMPOSER_FILE"
  echo "Done! Changes made to $COMPOSER_FILE:"
  echo "  - Renamed wpackagist-plugin/* → wp-plugin/*"
  echo "  - Renamed wpackagist-theme/* → wp-theme/*"
  echo "  - Renamed references in extra.patches and extra.installer-paths"
  echo "  - Replaced WPackagist repository with WP Packages"

  if $HAS_LOCK; then
    mv "${LOCK_FILE}.tmp" "$LOCK_FILE"
    echo ""
    echo "Done! Changes made to $LOCK_FILE:"
    echo "  - Renamed locked wpackagist-* packages to wp-plugin/* and wp-theme/*"
    echo "  - Set notification-url to https://wp-packages.org/downloads on renamed packages"
    echo ""
    echo "Run 'composer update --lock' to refresh content-hash,"
    echo "then 'composer install' to pull packages from WP Packages."
  else
    echo ""
    echo "Run 'composer update' to install packages from WP Packages."
  fi

  script_name="$(basename -- "${BASH_SOURCE[0]}")"
  read -r -p "Delete the downloaded migration script ($script_name)? [y/N] " reply
  [[ "$reply" =~ ^[Yy]$ ]] && rm -- "${BASH_SOURCE[0]}"
fi
