#!/usr/bin/env bash
#
# Build script for Audiobookshelf with Network Shares Support
# Builds the network-shares-ui Docker image and updates docker-compose.yml with the new digest
#
# Requirements:
# - Docker Buildx with docker-container driver for multi-platform support
# - Logged in to GHCR (ghcr.io) for `saltedlolly/*`:
#     docker login ghcr.io -u saltedlolly
#   using a GitHub Personal Access Token (classic: write:packages +
#   read:packages scopes; or fine-grained: Packages read/write) as the
#   password. GHCR does not use Docker Hub credentials.
#
set -euo pipefail
echo "[DEBUG] Current working directory: $(pwd)"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_ROOT="$SCRIPT_DIR"

# Configuration
DOCKER_COMPOSE_FILE="$APP_ROOT/docker-compose.yml"
APP_YML_FILE="$APP_ROOT/umbrel-app.yml"

# Images used in docker-compose.yml
CONFIG_TOOL_UI_REPO="$APP_ROOT/docker-containers/abs-network-shares-config-tool"
CONFIG_TOOL_UI_IMAGE_NAME="ghcr.io/saltedlolly/abs-network-shares-config-tool"
ABS_MANAGER_REPO="$APP_ROOT/docker-containers/abs-manager"
ABS_MANAGER_IMAGE="ghcr.io/saltedlolly/abs-manager"
SHARE_WATCHER_REPO="$APP_ROOT/docker-containers/abs-share-watcher"
SHARE_WATCHER_IMAGE="ghcr.io/saltedlolly/abs-share-watcher"

# Images used in abs-manager to deploy other services
ABS_NETWORK_SHARES_CHECKER_REPO="$APP_ROOT/docker-containers/abs-network-shares-checker"
ABS_NETWORK_SHARES_CHECKER_IMAGE="ghcr.io/saltedlolly/abs-network-shares-checker"
ABS_NETWORK_SHARES_CHECKER_TXT_FILE="$APP_ROOT/docker-containers/abs-manager/abs-network-shares-checker-image.txt"
ABS_SERVER_IMAGE="ghcr.io/advplyr/audiobookshelf"
ABS_SERVER_LOCAL_TXT_FILE="$APP_ROOT/docker-containers/abs-manager/abs-server-image.txt"

# Everything in umbrel-app.yml's releaseNotes field ABOVE this marker is
# preserved untouched (manually-written NAS-Edition-specific notes, added
# locally by Olly); everything from the marker down is fully regenerated
# from Audiobookshelf's own upstream release notes on every run, so this
# stays current when run unattended in CI.
ABS_RELEASE_NOTES_MARKER="--- Audiobookshelf upstream release notes (auto-updated) ---"

# Development / publishing options
RELEASE_NOTES=""
LOCAL_TEST=false
PUBLISH_TO_GITHUB=false
FORCE_BUMP=false
UMBREL_DEV_HOST="192.168.215.2"
# Explicit ABS version override (for CI/automation): skips the GitHub
# releases lookup in update_abs_version() and uses this version directly.
ABS_VERSION_OVERRIDE=""

is_macos=false
if [[ "${OSTYPE:-}" == darwin* ]]; then is_macos=true; fi

usage() {
  cat >&2 <<EOF
Usage: $0 [OPTIONS]

Options:
  -h, --help             : Show this help message
  --notes <text>         : Custom release notes (for --publish mode)
  --bump                 : Force UI version increment (even without code changes)
  --abs-version <X.Y.Z>  : Skip the upstream GitHub release check and use this exact
                           audiobookshelf/audiobookshelf version (for CI/automation)
  --localtest            : Build multi-arch, push to GHCR, and deploy to umbrel-dev ($UMBREL_DEV_HOST)
  --publish              : Build multi-arch, push to GHCR (for production)

Default paths:
  CONFIG_TOOL_UI_REPO: $CONFIG_TOOL_UI_REPO
  DOCKER_COMPOSE_FILE: $DOCKER_COMPOSE_FILE
EOF
}

ensure_docker_runtime() {
  if ! command -v docker &> /dev/null; then
    echo "Error: Docker is not installed or not in PATH" >&2
    exit 1
  fi

  echo "Checking Docker/Orbstack availability..."
  if docker info >/dev/null 2>&1; then
    echo "✓ Docker daemon is available"
    return 0
  fi

  echo "Docker daemon is not available yet. Trying to start Orbstack..."

  if command -v orbctl &> /dev/null; then
    orbctl start >/dev/null 2>&1 || true
    sleep 2
  fi

  if command -v open &> /dev/null; then
    if [[ -d "/Applications/Orbstack.app" ]] || [[ -x "/Applications/Orbstack.app/Contents/MacOS/Orbstack" ]]; then
      open -a Orbstack >/dev/null 2>&1 || true
      sleep 3
    fi
  fi

  if docker info >/dev/null 2>&1; then
    echo "✓ Docker daemon is available"
    return 0
  fi

  cat >&2 <<'EOF'
Error: Docker/Orbstack is not running.
Please start Orbstack (or Docker Desktop) and then rerun this script.
If you have Orbstack installed, you can also launch it manually with:
  orbctl start
EOF
  exit 1
}

ensure_buildx() {
  # Pick a multi-arch (docker-container) builder without parsing
  # `docker buildx ls`: its column layout changes between Docker versions,
  # and it exits non-zero when any other builder (e.g. a stopped OrbStack
  # one) is unreachable. Order: the currently selected builder (what
  # docker/setup-buildx-action selects in CI), then multi-platform-builder,
  # else create multi-platform-builder.
  echo "Setting up Docker buildx for multi-platform builds..."
  if ! command -v docker &> /dev/null; then
    echo "Error: Docker is not installed or not in PATH" >&2
    exit 1
  fi

  # Capture first, then parse: piping into `awk '{...; exit}'` can SIGPIPE
  # docker, which under `set -o pipefail` + `set -e` silently kills the script
  local info current driver
  info=$(docker buildx inspect 2>/dev/null || true)
  current=$(awk '/^Name:/{print $2; exit}' <<< "$info")
  driver=$(awk '/^Driver:/{print $2; exit}' <<< "$info")

  if [[ "$driver" == "docker-container" ]] && docker buildx inspect --bootstrap >/dev/null 2>&1; then
    echo "Using current buildx builder: $current"
  elif docker buildx inspect --bootstrap multi-platform-builder >/dev/null 2>&1; then
    docker buildx use multi-platform-builder
    echo "Using buildx builder: multi-platform-builder"
  else
    echo "Creating buildx builder multi-platform-builder (linux/amd64, linux/arm64)..."
    docker buildx rm multi-platform-builder >/dev/null 2>&1 || true
    docker buildx create --driver docker-container \
      --platform linux/amd64,linux/arm64 \
      --name multi-platform-builder --use >/dev/null
    docker buildx inspect --bootstrap >/dev/null 2>&1 || {
      echo "Error: Could not bootstrap builder multi-platform-builder" >&2
      exit 1
    }
  fi
  echo "Builder is ready."
}

# Calculate SHA256 hash of all files in a directory (excluding .git, node_modules, etc.)
calculate_dir_hash() {
  local dir="$1"
  
  if [[ ! -d "$dir" ]]; then
    echo ""
    return
  fi
  
  # Find all files, exclude common ignore patterns, sort, and hash contents
  find "$dir" -type f \
    -not -path '*/\.git/*' \
    -not -path '*/\.gitignore' \
    -not -path '*/node_modules/*' \
    -not -path '*/.npm/*' \
    -not -path '*/\.DS_Store' \
    -print0 | sort -z | xargs -0 cat | shasum -a 256 | awk '{print $1}'
}

# Load stored hashes from .build-hashes file
load_build_hashes() {
  local hashes_file="$APP_ROOT/.build-hashes"
  
  if [[ -f "$hashes_file" ]]; then
    cat "$hashes_file"
  else
    echo "{}"
  fi
}

# Save hashes to .build-hashes file
save_build_hashes() {
  local hashes_json="$1"
  local hashes_file="$APP_ROOT/.build-hashes"
  
  echo "$hashes_json" > "$hashes_file"
}

# Check if a docker-containers folder has changes since last build
# Returns 0 (true) if changed, 1 (false) if unchanged
has_docker_container_changed() {
  local container_name="$1"
  local container_dir="$APP_ROOT/docker-containers/$container_name"
  
  if [[ ! -d "$container_dir" ]]; then
    echo "Error: Container directory not found: $container_dir" >&2
    return 1
  fi
  
  # Calculate current hash
  local current_hash=$(calculate_dir_hash "$container_dir")
  
  if [[ -z "$current_hash" ]]; then
    echo "Error: Could not calculate hash for $container_name" >&2
    return 1
  fi
  
  # Load stored hashes
  local stored_hashes=$(load_build_hashes)
  local stored_hash=$(echo "$stored_hashes" | grep -o "\"$container_name\":\"[^\"]*\"" | cut -d'"' -f4)
  
  # Compare hashes
  if [[ "$current_hash" == "$stored_hash" ]]; then
    return 1  # No changes
  else
    return 0  # Has changes
  fi
}

# Update a container's hash in the .build-hashes file
update_container_hash() {
  local container_name="$1"
  local container_dir="$APP_ROOT/docker-containers/$container_name"
  
  if [[ ! -d "$container_dir" ]]; then
    echo "Error: Container directory not found: $container_dir" >&2
    return 1
  fi
  
  # Calculate current hash
  local current_hash=$(calculate_dir_hash "$container_dir")
  
  if [[ -z "$current_hash" ]]; then
    echo "Error: Could not calculate hash for $container_name" >&2
    return 1
  fi
  
  # Load current hashes
  local stored_hashes=$(load_build_hashes)
  
  # Update or add the hash for this container
  if echo "$stored_hashes" | grep -q "\"$container_name\""; then
    # Update existing
    local updated_hashes=$(echo "$stored_hashes" | sed "s/\"$container_name\":\"[^\"]*\"/\"$container_name\":\"$current_hash\"/")
  else
    # Add new (handle empty object case)
    if [[ "$stored_hashes" == "{}" ]]; then
      local updated_hashes="{\"$container_name\":\"$current_hash\"}"
    else
      local updated_hashes=$(echo "$stored_hashes" | sed "s/}/,\"$container_name\":\"$current_hash\"}/")
    fi
  fi
  
  # Save updated hashes
  save_build_hashes "$updated_hashes"
}

update_compose_digest() {
  local image_prefix="$1" digest="$2"

  # Escape special characters in image_prefix for use in regex
  local escaped_prefix=$(echo "$image_prefix" | sed 's/[\/&]/\\&/g')

  # Pattern matches any image line for this image (with or without tag/digest)
  local pattern="^([[:space:]]*image:[[:space:]]*)${escaped_prefix}(:[a-zA-Z0-9._-]+)?(@sha256:[a-f0-9]+)?"
  local replacement="\\1${image_prefix}@${digest}"

  if $is_macos; then
    sed -E -i '' "s|$pattern|$replacement|" "$DOCKER_COMPOSE_FILE"
  else
    sed -E -i "s|$pattern|$replacement|" "$DOCKER_COMPOSE_FILE"
  fi
}

update_abs_version() {
  echo ""
  echo "========================================="
  echo "Checking Audiobookshelf version"
  echo "========================================="
  
  local latest_version
  if [[ -n "$ABS_VERSION_OVERRIDE" ]]; then
    latest_version="$ABS_VERSION_OVERRIDE"
    echo "Using explicitly supplied ABS version: $latest_version (skipping GitHub release lookup)"
  else
    # Get latest stable release tag from GitHub (not edge/develop)
    echo "Fetching latest stable ABS version from GitHub..."
    latest_version=$(curl -sL https://api.github.com/repos/audiobookshelf/audiobookshelf/releases/latest | grep -o '"tag_name": "v[^"]*' | cut -d'v' -f2)

    if [[ -z "$latest_version" ]]; then
      echo "❌ Error: Could not fetch latest version from GitHub" >&2
      exit 1
    fi

    echo "Latest stable ABS version: $latest_version"
  fi
  
  # Get current version from abs-server-image.txt (source of truth)
  local current_version=""
  if [[ -f "$ABS_SERVER_LOCAL_TXT_FILE" ]]; then
    current_version=$(grep -o ':[0-9]\+\.[0-9]\+\.[0-9]\+' "$ABS_SERVER_LOCAL_TXT_FILE" | cut -d':' -f2)
    echo "Current ABS version in abs-server-image.txt: $current_version"
  else
    echo "abs-server-image.txt not found, treating as first run."
  fi

  if [[ "$current_version" == "$latest_version" ]]; then
    echo "✓ Already on latest stable version"
    echo ""
    return
  fi

  echo "Updating from $current_version to $latest_version..."

  # Fetch digest for latest version
  echo "Fetching digest for ABS $latest_version..."
  local abs_digest=$(docker buildx imagetools inspect "$ABS_SERVER_IMAGE:$latest_version" 2>/dev/null | grep "^Digest:" | awk '{print $2}')

  if [[ -z "$abs_digest" ]]; then
    echo "❌ Error: Could not fetch digest for $ABS_SERVER_IMAGE:$latest_version" >&2
    exit 1
  fi

  echo "ABS digest: $abs_digest"

  # Write image reference to abs-server-image.txt for abs-manager
  echo "# This file is auto-generated by build.sh and read by abs-manager to determine the Audiobookshelf image to use for abs-server." > "$ABS_SERVER_LOCAL_TXT_FILE"
  echo "# Do not edit manually." >> "$ABS_SERVER_LOCAL_TXT_FILE"
  echo "ghcr.io/advplyr/audiobookshelf:${latest_version}@${abs_digest}" >> "$ABS_SERVER_LOCAL_TXT_FILE"
  echo "✓ Wrote abs-server image reference to abs-manager/abs-server-image.txt"
  echo ""
}

# Update UI version in version.json
update_ui_version() {
  local VERSION_FILE="$CONFIG_TOOL_UI_REPO/public/version.json"

  # Get current ABS version from abs-server-image.txt (source of truth)
  local abs_version=""
  if [[ -f "$ABS_SERVER_LOCAL_TXT_FILE" ]]; then
    abs_version=$(grep -o ':[0-9]\+\.[0-9]\+\.[0-9]\+' "$ABS_SERVER_LOCAL_TXT_FILE" | cut -d':' -f2)
  fi

  # uiVersion 0 means "no NAS-Edition-only patch on top of this ABS
  # version" - the published version is then the bare 3-part ABS version,
  # matching upstream exactly (e.g. "2.36.2"), so users can tell at a
  # glance which stock Audiobookshelf release they're running. A 4th
  # number only appears (starting at .1) once a NAS-Edition-specific fix
  # is published for the *same* ABS version, from local machine.
  write_version_json() {
    local ui_version="$1"
    local full_version
    if [[ "$ui_version" -eq 0 ]]; then
      full_version="$abs_version"
    else
      full_version="${abs_version}.${ui_version}"
    fi
    echo "{" > "$VERSION_FILE"
    echo "  \"version\": \"${full_version}\"," >> "$VERSION_FILE"
    echo "  \"absVersion\": \"${abs_version}\"," >> "$VERSION_FILE"
    echo "  \"uiVersion\": ${ui_version}" >> "$VERSION_FILE"
    echo "}" >> "$VERSION_FILE"
    echo "✓ Updated version.json to v${full_version}"
  }

  # Check if version.json exists
  if [[ ! -f "$VERSION_FILE" ]]; then
    echo "Creating version.json..."
    write_version_json 0
    echo ""
    return
  fi

  # Read current ABS version from version.json
  local stored_abs_version=$(grep '"absVersion"' "$VERSION_FILE" | cut -d'"' -f4)
  local ui_version=$(grep '"uiVersion"' "$VERSION_FILE" | cut -d':' -f2 | tr -d ' ,')

  # Compare version.json's absVersion with docker-compose.yml's version.
  # If ABS version changed, this is a fresh upstream release with no
  # NAS-Edition-specific patch yet - publish the bare ABS version, not a
  # carried-over or reset-to-1 suffix. Never applies retroactively to a
  # version already published with a 4th number (e.g. the live 2.36.1.1) -
  # only from here forward, since a published version must never appear to
  # decrease.
  if [[ "$stored_abs_version" != "$abs_version" ]]; then
    echo "ABS version changed from $stored_abs_version to $abs_version - publishing bare v${abs_version} (no NAS-Edition patch yet)"
    write_version_json 0
  else
    # ABS version unchanged - this is a NAS-Edition-only fix, append/increment the 4th number.
    ui_version=$((ui_version + 1))
    echo "ABS version unchanged ($abs_version) - NAS-Edition-only fix, incrementing to .${ui_version}"
    write_version_json "$ui_version"
  fi
  echo ""
}

# Update umbrel-app.yml with full version from version.json
update_app_yml_version() {
  local VERSION_FILE="$CONFIG_TOOL_UI_REPO/public/version.json"
  local full_version=$(node -p "require('$VERSION_FILE').version")
  
  echo "Updating umbrel-app.yml to v$full_version..."
  if $is_macos; then
    sed -i '' "s/^version: .*/version: \"$full_version\"/" "$APP_YML_FILE"
  else
    sed -i "s/^version: .*/version: \"$full_version\"/" "$APP_YML_FILE"
  fi
  echo "✓ Updated umbrel-app.yml version to $full_version"
  echo ""
}

# Regenerates the auto-updated portion of umbrel-app.yml's releaseNotes
# field from Audiobookshelf's own last two stable releases, preserving any
# manually-written NAS-Edition-specific notes above ABS_RELEASE_NOTES_MARKER
# byte-for-byte. Safe to call on every run, whether or not the ABS version
# actually changed, since it always reflects "current + previous" upstream
# release regardless.
update_release_notes() {
  local abs_version=""
  if [[ -f "$ABS_SERVER_LOCAL_TXT_FILE" ]]; then
    abs_version=$(grep -o ':[0-9]\+\.[0-9]\+\.[0-9]\+' "$ABS_SERVER_LOCAL_TXT_FILE" | cut -d':' -f2)
  fi
  if [[ -z "$abs_version" ]]; then
    echo "⚠️  Could not determine current ABS version, skipping release notes update"
    return
  fi

  echo "Fetching Audiobookshelf's own release notes for v$abs_version..."
  local releases_file
  releases_file="$(mktemp)"
  if ! curl -sfL "https://api.github.com/repos/audiobookshelf/audiobookshelf/releases?per_page=10" -o "$releases_file"; then
    echo "⚠️  Could not fetch upstream release notes, leaving releaseNotes as-is" >&2
    rm -f "$releases_file"
    return
  fi

  python3 - "$APP_YML_FILE" "$abs_version" "$ABS_RELEASE_NOTES_MARKER" "$releases_file" <<'PY'
import json
import re
import sys
from pathlib import Path

app_yml_path = Path(sys.argv[1])
target_version = sys.argv[2]
marker = sys.argv[3]
releases = json.loads(Path(sys.argv[4]).read_text())

stable = [r for r in releases if not r["draft"] and not r["prerelease"]]
stable.sort(key=lambda r: r["published_at"], reverse=True)

target_tag = f"v{target_version}"
idx = next((i for i, r in enumerate(stable) if r["tag_name"] == target_tag), None)
# Only the upstream release this version ships (user decision 2026-09-28:
# keep release notes short)
selected = stable[idx : idx + 1] if idx is not None else stable[:1]
if not selected:
    sys.exit(f"Could not find release {target_tag} (or any stable release) to build notes from")


MAX_UPSTREAM_LINES = 40  # longer upstream notes are cut, with a link to the full text


def format_body(body: str, url: str = "") -> str:
    # Strip markdown heading markers ("### Fixed" -> "Fixed") - matches the
    # plain-text style already used for hand-curated notes in this file.
    # Every line goes at 4-space indent (2 more than the block's own 2-space
    # base) so YAML's folded-scalar "more-indented lines are literal" rule
    # keeps each line separate instead of folding them into one paragraph.
    lines = body.replace("\r\n", "\n").strip("\n").split("\n")
    out = []
    for line in lines:
        line = re.sub(r"^#{2,4}\s*", "", line).rstrip()
        out.append(("    " + line) if line else "")
    if len(out) > MAX_UPSTREAM_LINES:
        out = out[:MAX_UPSTREAM_LINES]
        while out and not out[-1]:
            out.pop()
        out += ["", f"    … (truncated) Full release notes: {url}"]
    return "\n".join(out)


sections = []
for r in selected:
    sections.append(f"  Audiobookshelf {r['tag_name']}\n\n{format_body(r.get('body') or '(no notes provided)', r.get('html_url', ''))}")

upstream_block = "\n\n\n".join(sections)
upstream_block += "\n\n\n  See the full release history: https://github.com/audiobookshelf/audiobookshelf/releases"

text = app_yml_path.read_text()
m = re.search(r"^releaseNotes:\s*>-\n((?:.*\n)*?)(?=^\S)", text, re.MULTILINE)
if not m:
    sys.exit("Could not find releaseNotes block in umbrel-app.yml")

existing_block = m.group(1)
if marker in existing_block:
    manual_part = existing_block.split(marker, 1)[0].rstrip("\n")
else:
    # First run with this marker - preserve whatever was already there
    # (e.g. hand-written NAS notes plus stale upstream notes from before
    # this automation existed) as the one-time "manual" baseline.
    manual_part = existing_block.rstrip("\n")

new_block = manual_part.rstrip() + f"\n\n\n  {marker}\n\n\n" + upstream_block + "\n\n"
new_text = text[: m.start(1)] + new_block + text[m.end(1) :]
app_yml_path.write_text(new_text)
print(f"✓ Updated releaseNotes with {[r['tag_name'] for r in selected]}")
PY
  rm -f "$releases_file"
  echo ""
}

# Update app store README.md with the app version
update_readme_version() {
  local new_version="$1"
  local README_FILE="$SCRIPT_DIR/../README.md"
  local today
  today=$(date +%F)
  
  if [[ ! -f "$README_FILE" ]]; then
    echo "⚠️  README.md not found at $README_FILE, skipping README update"
    return
  fi
  
  echo "Updating app store README.md version and release date..."
  python3 - "$README_FILE" "$new_version" "$today" <<'PY'
from pathlib import Path
import re
import sys

readme_path = Path(sys.argv[1])
new_version = sys.argv[2]
today = sys.argv[3]

text = readme_path.read_text()

text = re.sub(
    r'(<td nowrap id="saltedlolly-audiobookshelf-version"><code>)v[^<]*(</code></td>)',
    rf"\1v{new_version}\2",
    text,
    count=1,
)

text = re.sub(
    r'id="saltedlolly-audiobookshelf-date">(\d{4}-\d{2}-\d{2})',
    f'id="saltedlolly-audiobookshelf-date">{today}',
    text,
    count=1,
)

readme_path.write_text(text)
PY
  echo "✓ Updated README.md version to v$new_version"
  echo "✓ Updated README.md release date to $today"
  echo ""
}

# Update migrate-library.sh SCRIPT_VERSION to match app version
update_migration_script_version() {
  local new_version="$1"
  local SCRIPT_FILE="$SCRIPT_DIR/tools/migrate-library.sh"

  if [[ ! -f "$SCRIPT_FILE" ]]; then
    echo "⚠️  migrate-library.sh not found at $SCRIPT_FILE, skipping version update"
    return
  fi

  echo "Updating migrate-library.sh SCRIPT_VERSION to v$new_version..."
  if $is_macos; then
    sed -i '' -E "s/^(readonly SCRIPT_VERSION=\")([^\"]+)(\")/\\1$new_version\\3/" "$SCRIPT_FILE"
  else
    sed -i -E "s/^(readonly SCRIPT_VERSION=\")([^\"]+)(\")/\\1$new_version\\3/" "$SCRIPT_FILE"
  fi
  echo "✓ Updated SCRIPT_VERSION to v$new_version"
  echo ""
}


# Git sync pre-flight check - prevents pushing to stale branch
# Prepend this release's --notes as a new "## <version>" section at the top
# of releaseNotes (same format as cf-build.sh / npmplus-build.sh)
# New upstream release: release notes start afresh. Replace everything
# above the upstream-notes marker (or the whole block if there's no marker)
# with this release's single entry. Patch releases use prepend_release_notes
# instead, so notes cover the current upstream release plus later patches.
reset_release_notes() {
  local file="$1" newv="$2" notes="$3"
  python3 - "$file" "$newv" "$notes" <<'PY'
import re, sys
path, ver, msg = sys.argv[1:4]
s = open(path).read()
m = re.search(r'^releaseNotes:[ \t]*>-\n', s, re.M)
if not m:
    sys.exit("releaseNotes block not found")
start, rest = m.end(), s[m.end():]
marker = re.search(r'^  --- .*upstream release notes \(auto-updated\) ---$', rest, re.M)
nextkey = re.search(r'^\S', rest, re.M)
if marker and (not nextkey or marker.start() < nextkey.start()):
    end, tail = marker.start(), "\n"
else:
    end, tail = (nextkey.start() if nextkey else len(rest)), ""
open(path, 'w').write(s[:start] + f"  ## {ver}\n\n  - {msg}\n\n" + tail + rest[end:])
PY
}

prepend_release_notes() {
  local newv="$1" notes="$2"
  awk -v ver="$newv" -v msg="$notes" '
    BEGIN{inserted=0}
    /^releaseNotes:[[:space:]]*>-/ {
      if (!inserted) {
        print; print "  ## " ver "\n\n  - " msg "\n"; inserted=1; next
      }
    }
    {print}
  ' "$APP_YML_FILE" > "$APP_YML_FILE.tmp"
  mv "$APP_YML_FILE.tmp" "$APP_YML_FILE"
}

# Commit/push failure handling. By the time we commit, images are pushed and
# the release files are updated and staged, so a failed commit (often commit
# signing, e.g. 1Password locked or timed out) must not leave a mystery.
# Re-running the script would bump the version again, so explain how to finish.
explain_failed_commit() {
  local msg="$1" root
  root="$(git rev-parse --show-toplevel)"
  {
    echo ""
    echo "❌ git commit failed (often commit signing: e.g. 1Password locked or timed out)."
    echo "Everything else is done: images are pushed and the release files are updated and staged."
    echo "Do NOT re-run this script - it would bump the version again."
    echo "Once the cause is fixed, finish the release with:"
    echo ""
    echo "  git -C $(printf '%q' "$root") commit -m $(printf '%q' "$msg")"
    echo "  git -C $(printf '%q' "$root") push"
    echo ""
  } >&2
  exit 1
}

explain_failed_push() {
  local root
  root="$(git rev-parse --show-toplevel)"
  {
    echo ""
    echo "❌ git push failed. The release commit was made locally."
    echo "Once the cause is fixed (network, or pull if GitHub moved on), run:"
    echo ""
    echo "  git -C $(printf '%q' "$root") push"
    echo ""
  } >&2
  exit 1
}

check_git_sync() {
  echo "Checking repository sync status..."
  
  # Determine STORE_ROOT if not set
  local store_root="${STORE_ROOT:-$(cd "$APP_ROOT/.." && pwd)}"
  
  # 1. Check for uncommitted changes
  if ! git -C "$store_root" diff-index --quiet HEAD --; then
    echo "❌ Error: You have uncommitted changes"
    echo "Commit or stash them first, then try again"
    exit 1
  fi
  
  # 2. Fetch remote state (quietly)
  git -C "$store_root" fetch origin >/dev/null 2>&1
  
  # 3. Get current branch
  local current_branch=$(git -C "$store_root" rev-parse --abbrev-ref HEAD)
  
  # 4. Check if behind remote
  local behind=$(git -C "$store_root" rev-list HEAD..origin/$current_branch --count 2>/dev/null || echo "0")
  if [[ "$behind" -gt 0 ]]; then
    echo "❌ Error: Local branch is $behind commit(s) behind origin/$current_branch"
    echo ""
    echo "Your local repository is outdated. This can happen when:"
    echo "  • GitHub Actions auto-release ran overnight"
    echo "  • Changes were made on another machine"
    echo "  • A collaborator pushed changes"
    echo ""
    echo "To fix:"
    echo "  git pull"
    echo ""
    echo "Then run this build script again."
    exit 1
  fi
  
  # 5. Check if ahead (informational only)
  local ahead=$(git -C "$store_root" rev-list origin/$current_branch..HEAD --count 2>/dev/null || echo "0")
  if [[ "$ahead" -gt 0 ]]; then
    echo "ℹ️  Note: You have $ahead unpushed commit(s)"
  fi
  
  echo "✓ Repository is in sync with origin/$current_branch"
}

# Parse arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --notes)
      RELEASE_NOTES="$2"
      shift 2
      ;;
    --bump)
      FORCE_BUMP=true
      shift
      ;;
    --localtest)
      LOCAL_TEST=true
      shift
      ;;
    --publish)
      PUBLISH_TO_GITHUB=true
      shift
      ;;
    --abs-version)
      ABS_VERSION_OVERRIDE="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

# --publish writes the notes into umbrel-app.yml, so they're required
if [[ "$PUBLISH_TO_GITHUB" == "true" && -z "$RELEASE_NOTES" ]]; then
  echo "Error: --publish requires --notes" >&2
  exit 1
fi

# Git sync check (if publishing)
if [[ "${PUBLISH_TO_GITHUB:-false}" == "true" ]] || [[ "${MODE:-}" == "publish" ]]; then
  check_git_sync
  echo ""
fi

ensure_docker_runtime

# Always check and update ABS version to latest stable release
update_abs_version

# Check if network-shares-ui has changes OR if ABS version changed
echo ""
echo "Checking for abs-network-shares-config-tool changes..."
echo "[DEBUG] CONFIG_TOOL_UI_REPO: $CONFIG_TOOL_UI_REPO"
echo "[DEBUG] DOCKER_COMPOSE_FILE: $DOCKER_COMPOSE_FILE"
echo "[DEBUG] CONFIG_TOOL_UI_IMAGE_NAME: $CONFIG_TOOL_UI_IMAGE_NAME"
echo "[DEBUG] ABS_NETWORK_SHARES_CHECKER_IMAGE: $ABS_NETWORK_SHARES_CHECKER_IMAGE"
echo "[DEBUG] ABS_SERVER_IMAGE: $ABS_SERVER_IMAGE"
echo "[DEBUG] FORCE_BUMP: $FORCE_BUMP"
echo "[DEBUG] LOCAL_TEST: $LOCAL_TEST"
UI_HAS_CHANGES=false
ABS_VERSION_CHANGED=false
ABS_MANAGER_HAS_CHANGES=false

# Check current ABS version from abs-server-image.txt
current_abs_version=$(grep "$ABS_SERVER_IMAGE" "$ABS_SERVER_LOCAL_TXT_FILE" | grep -o ':[0-9]\+\.[0-9]\+\.[0-9]\+' | cut -d':' -f2)
echo "[DEBUG] current_abs_version from abs-server-image.txt: $current_abs_version"

# Check stored ABS version from version.json (if it exists)
if [[ -f "$CONFIG_TOOL_UI_REPO/public/version.json" ]]; then
  stored_abs_version=$(grep '"absVersion"' "$CONFIG_TOOL_UI_REPO/public/version.json" | cut -d'"' -f4)
  echo "[DEBUG] stored_abs_version from version.json: $stored_abs_version"
  
  if [[ "$stored_abs_version" != "$current_abs_version" ]]; then
    echo "✓ ABS version changed from $stored_abs_version to $current_abs_version"
    echo "  Will rebuild UI with updated ABS version"
    ABS_VERSION_CHANGED=true
    echo "[DEBUG] ABS_VERSION_CHANGED set to true"
  fi
fi

# Check for changes in abs-network-shares-config-tool directory
echo "[DEBUG] Reached change detection, FORCE_BUMP: '$FORCE_BUMP'"
if has_docker_container_changed "abs-network-shares-config-tool"; then
  echo "✓ Changes detected in abs-network-shares-config-tool"
  echo "  Will build and push new Docker image"
  UI_HAS_CHANGES=true
  echo "[DEBUG] UI_HAS_CHANGES set to true due to code changes"
else
  if [[ "$ABS_VERSION_CHANGED" == false ]]; then
    echo "✓ No changes detected in abs-network-shares-config-tool"
    echo "  Will use existing Docker image"
    echo "[DEBUG] No changes detected, UI_HAS_CHANGES: $UI_HAS_CHANGES, ABS_VERSION_CHANGED: $ABS_VERSION_CHANGED"
  fi
fi

# Check for changes in abs-network-shares-checker
echo ""
echo "Checking for abs-network-shares-checker changes..."
CHECKER_HAS_CHANGES=false
if has_docker_container_changed "abs-network-shares-checker"; then
  echo "✓ Changes detected in abs-network-shares-checker"
  echo "  Will build and push new Docker image"
  CHECKER_HAS_CHANGES=true
  echo "[DEBUG] CHECKER_HAS_CHANGES set to true due to code changes"
elif [[ "$ABS_VERSION_CHANGED" == true ]]; then
  echo "✓ ABS version changed, rebuilding checker for compatibility"
  CHECKER_HAS_CHANGES=true
  echo "[DEBUG] CHECKER_HAS_CHANGES set to true due to ABS version change"
else
  echo "✓ No changes detected in abs-network-shares-checker"
  echo "  Will use existing Docker image"
  echo "[DEBUG] No changes detected, CHECKER_HAS_CHANGES: $CHECKER_HAS_CHANGES"
fi

# abs-share-watcher: rebuild when its code changed, or when docker-compose.yml
# doesn't pin it by digest yet (first release, or a missing .build-hashes)
echo ""
echo "Checking for abs-share-watcher changes..."
SHARE_WATCHER_HAS_CHANGES=false
if has_docker_container_changed "abs-share-watcher" || ! grep -q "image: ${SHARE_WATCHER_IMAGE}@sha256:" "$DOCKER_COMPOSE_FILE"; then
  echo "✓ abs-share-watcher needs building"
  SHARE_WATCHER_HAS_CHANGES=true
else
  echo "✓ No changes detected in abs-share-watcher"
fi

# Check for changes in abs-manager (rebuild if checker changed, server changed, or abs-manager code changed)
echo ""
echo "Checking for abs-manager changes..."
if [[ "$ABS_VERSION_CHANGED" == true ]] || [[ "$CHECKER_HAS_CHANGES" == true ]]; then
  echo "✓ Dependencies changed (checker or ABS version)"
  echo "  Will rebuild abs-manager with updated references"
  ABS_MANAGER_HAS_CHANGES=true
  echo "[DEBUG] ABS_MANAGER_HAS_CHANGES set to true due to dependency changes"
elif has_docker_container_changed "abs-manager"; then
  echo "✓ Changes detected in abs-manager code"
  echo "  Will build and push new abs-manager image"
  ABS_MANAGER_HAS_CHANGES=true
  echo "[DEBUG] ABS_MANAGER_HAS_CHANGES set to true due to code changes"
else
  echo "✓ No changes detected in abs-manager"
  echo "  Will use existing abs-manager image"
  echo "[DEBUG] No abs-manager changes detected"
fi

# Always update UI version when --bump is used OR when there are actual changes
if [[ "$FORCE_BUMP" == true ]] || [[ "$UI_HAS_CHANGES" == true ]] || [[ "$ABS_VERSION_CHANGED" == true ]]; then
  echo "[DEBUG] Calling update_ui_version (FORCE_BUMP: $FORCE_BUMP, UI_HAS_CHANGES: $UI_HAS_CHANGES, ABS_VERSION_CHANGED: $ABS_VERSION_CHANGED)"
  update_ui_version
else
  echo ""
  echo "Skipping UI version increment (no code changes)"
  # Ensure version.json exists with current version
  if [[ ! -f "$CONFIG_TOOL_UI_REPO/public/version.json" ]]; then
    echo "Error: version.json not found, but UI has no changes" >&2
    echo "Run with UI changes to initialize version.json" >&2
    exit 1
  fi
fi

# Update umbrel-app.yml with the full 4-part version
echo "[DEBUG] Calling update_app_yml_version"
update_app_yml_version

echo "[DEBUG] Calling update_release_notes"
update_release_notes

# Get the full version from version.json for everything (e.g., "2.31.0.13")
echo "[DEBUG] Reading FULL_VERSION from version.json"
FULL_VERSION=$(node -p "require('$CONFIG_TOOL_UI_REPO/public/version.json').version")

if [[ "$PUBLISH_TO_GITHUB" == "true" ]]; then
  echo "Prepending release notes for ${FULL_VERSION}..."
  if [[ "$ABS_VERSION_CHANGED" == "true" ]]; then
    reset_release_notes "$APP_YML_FILE" "$FULL_VERSION" "$RELEASE_NOTES"
  else
    prepend_release_notes "$FULL_VERSION" "$RELEASE_NOTES"
  fi
fi
echo "[DEBUG] FULL_VERSION: $FULL_VERSION"

# Update migrate-library.sh script version to match app version
echo "[DEBUG] Calling update_migration_script_version with $FULL_VERSION"
update_migration_script_version "$FULL_VERSION"

# Update app store README.md with the new version and release date
echo "[DEBUG] Calling update_readme_version with $FULL_VERSION"
update_readme_version "$FULL_VERSION"

# The config tool's image carries version.json (shown in the page footer and
# used for the update notice), so any version change must rebuild it,
# including a --bump release with no config-tool code changes. Skipping it
# left 2.37.1.2 reporting itself as 2.37.1.1 with a false update notice.
if [[ "$UI_HAS_CHANGES" == true ]] || [[ "$ABS_VERSION_CHANGED" == true ]] || [[ "$FORCE_BUMP" == true ]]; then
  echo "======================================================"
  echo "Building 'ABS Network Shares Config Tool' Docker image"
  echo "======================================================"
  echo "Image: $CONFIG_TOOL_UI_IMAGE_NAME:$FULL_VERSION"
  # Ensure buildx is set up
  ensure_buildx

  # Build and push multi-arch image for abs-network-shares-config-tool
  echo "Building multi-arch image (linux/amd64, linux/arm64) for abs-network-shares-config-tool..."
  docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t "$CONFIG_TOOL_UI_IMAGE_NAME:$FULL_VERSION" \
    -t "$CONFIG_TOOL_UI_IMAGE_NAME:latest" \
    -f "$CONFIG_TOOL_UI_REPO/Dockerfile" \
    --push \
    "$CONFIG_TOOL_UI_REPO"

  echo ""
  echo "Fetching manifest digest for abs-network-shares-config-tool..."
  UI_DIGEST=$(docker buildx imagetools inspect "$CONFIG_TOOL_UI_IMAGE_NAME:$FULL_VERSION" 2>/dev/null | grep "^Digest:" | awk '{print $2}')
  if [[ -z "$UI_DIGEST" ]]; then
    echo "Error: Failed to obtain image digest for abs-network-shares-config-tool" >&2
    exit 1
  fi
  echo "Image digest: $UI_DIGEST"

  # Update docker-compose.yml with new digest for abs-network-shares-config-tool
  echo ""
  echo "Updating docker-compose.yml with new digest for abs-network-shares-config-tool..."
  update_compose_digest "$CONFIG_TOOL_UI_IMAGE_NAME" "$UI_DIGEST"

  echo ""
  echo "Updating .build-hashes for successful builds..."
  update_container_hash "abs-network-shares-config-tool"
  echo "✓ Build hash updated for config-tool"
  
  echo ""
  echo "✓ Config-tool build complete"
else
  echo ""
  echo "========================================="
  echo "Config-tool unchanged, skipping rebuild"
  echo "========================================="
  # No source changes for this component, so its existing docker-compose.yml
  # digest is still correct regardless of the app-level version number.
  # Deliberately not re-querying GHCR here: the app version can advance
  # (e.g. via --bump, or another component's change) without this component
  # ever having been built under that tag, which would make a lookup for
  # "$CONFIG_TOOL_UI_IMAGE_NAME:$FULL_VERSION" fail even though nothing is
  # actually wrong.
fi

# Build abs-network-shares-checker if it has changes
if [[ "$CHECKER_HAS_CHANGES" == true ]]; then
  echo ""
  echo "================================================="
  echo "Building 'ABS Network Shares Checker' Docker image"
  echo "=================================================="
  echo "Image: $ABS_NETWORK_SHARES_CHECKER_IMAGE:$FULL_VERSION"

  # Ensure buildx is set up
  ensure_buildx


  # Build and push multi-arch image for abs-network-shares-checker
  docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t "$ABS_NETWORK_SHARES_CHECKER_IMAGE:$FULL_VERSION" \
    -t "$ABS_NETWORK_SHARES_CHECKER_IMAGE:latest" \
    -f "$ABS_NETWORK_SHARES_CHECKER_REPO/Dockerfile" \
    --push \
    "$ABS_NETWORK_SHARES_CHECKER_REPO"

  echo ""
  echo "Fetching manifest digest for abs-network-shares-checker..."
  ABS_NETWORK_SHARES_CHECKER_DIGEST=$(docker buildx imagetools inspect "$ABS_NETWORK_SHARES_CHECKER_IMAGE:$FULL_VERSION" 2>/dev/null | grep "^Digest:" | awk '{print $2}')
  if [[ -z "$ABS_NETWORK_SHARES_CHECKER_DIGEST" ]]; then
    echo "Error: Failed to obtain image digest for abs-network-shares-checker" >&2
    exit 1
  fi
  echo "abs-network-shares-checker image digest: $ABS_NETWORK_SHARES_CHECKER_DIGEST"

  # Write image reference to abs-network-shares-checker-image.txt for abs-manager
  # (docker-compose.yml is not updated with this digest as it's only used by abs-manager)
  echo "# This file is auto-generated by build.sh and read by abs-manager to determine the abs-network-shares-checker image to use." > "$ABS_NETWORK_SHARES_CHECKER_TXT_FILE"
  echo "# Do not edit manually." >> "$ABS_NETWORK_SHARES_CHECKER_TXT_FILE"
  echo "${ABS_NETWORK_SHARES_CHECKER_IMAGE}@${ABS_NETWORK_SHARES_CHECKER_DIGEST}" >> "$ABS_NETWORK_SHARES_CHECKER_TXT_FILE"
  echo "✓ Wrote abs-network-shares-checker image reference to abs-manager/abs-network-shares-checker-image.txt"

  echo ""
  echo "Updating .build-hashes for successful build..."
  update_container_hash "abs-network-shares-checker"
  echo "✓ Build hash updated for checker"
  
  echo ""
  echo "✓ Checker build complete"
else
  echo ""
  echo "========================================="
  echo "Checker unchanged, skipping rebuild"
  echo "========================================="
  # No source changes for this component, so abs-network-shares-checker-image.txt
  # already has the correct reference. Deliberately not re-querying GHCR here:
  # see the matching comment in the config-tool branch above for why.
fi

# Build abs-share-watcher if it has changes
if [[ "$SHARE_WATCHER_HAS_CHANGES" == true ]]; then
  echo ""
  echo "================================================="
  echo "Building 'ABS Share Watcher' Docker image"
  echo "================================================="
  echo "Image: $SHARE_WATCHER_IMAGE:$FULL_VERSION"

  ensure_buildx

  docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t "$SHARE_WATCHER_IMAGE:$FULL_VERSION" \
    -t "$SHARE_WATCHER_IMAGE:latest" \
    -f "$SHARE_WATCHER_REPO/Dockerfile" \
    --push \
    "$SHARE_WATCHER_REPO"

  echo ""
  echo "Fetching manifest digest for abs-share-watcher..."
  SHARE_WATCHER_DIGEST=$(docker buildx imagetools inspect "$SHARE_WATCHER_IMAGE:$FULL_VERSION" 2>/dev/null | grep "^Digest:" | awk '{print $2}')
  if [[ -z "$SHARE_WATCHER_DIGEST" ]]; then
    echo "Error: Failed to obtain image digest for abs-share-watcher" >&2
    exit 1
  fi
  echo "abs-share-watcher image digest: $SHARE_WATCHER_DIGEST"

  update_compose_digest "$SHARE_WATCHER_IMAGE" "$SHARE_WATCHER_DIGEST"
  update_container_hash "abs-share-watcher"
  echo "✓ abs-share-watcher build complete"
else
  echo ""
  echo "✓ No abs-share-watcher changes, using existing image"
fi

# Build abs-manager if it has changes (or config-tool/checker were built)
if [[ "$ABS_MANAGER_HAS_CHANGES" == true ]]; then
  echo ""
  echo "================================================="
  echo "Building 'ABS Manager' Docker image"
  echo "=================================================="
  echo "Image: $ABS_MANAGER_IMAGE:$FULL_VERSION"
  echo ""
  echo "Note: abs-manager includes references to abs-server and abs-network-shares-checker"
  echo ""

  # Ensure buildx is set up
  ensure_buildx

  # Build and push multi-arch image for abs-manager
  docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t "$ABS_MANAGER_IMAGE:$FULL_VERSION" \
    -t "$ABS_MANAGER_IMAGE:latest" \
    -f "$ABS_MANAGER_REPO/Dockerfile" \
    --push \
    "$ABS_MANAGER_REPO"

  echo ""
  echo "Fetching manifest digest for abs-manager..."
  ABS_MANAGER_DIGEST=$(docker buildx imagetools inspect "$ABS_MANAGER_IMAGE:$FULL_VERSION" 2>/dev/null | grep "^Digest:" | awk '{print $2}')
  if [[ -z "$ABS_MANAGER_DIGEST" ]]; then
    echo "Error: Failed to obtain image digest for abs-manager" >&2
    exit 1
  fi
  echo "abs-manager image digest: $ABS_MANAGER_DIGEST"

  # Update docker-compose.yml with new digest for abs-manager
  echo ""
  echo "Updating docker-compose.yml with new digest for abs-manager..."
  update_compose_digest "$ABS_MANAGER_IMAGE" "$ABS_MANAGER_DIGEST"

  # Update hash for abs-manager after successful build
  echo ""
  echo "Updating .build-hashes for abs-manager..."
  update_container_hash "abs-manager"
  echo "✓ abs-manager hash updated"

  echo ""
  echo "✓ abs-manager build complete"
else
  echo ""
  echo "✓ No abs-manager changes, using existing image"
  # No source changes for this component, so its existing docker-compose.yml
  # digest is still correct. Deliberately not re-querying GHCR here: see the
  # matching comment in the config-tool branch above for why.
fi

echo ""

if $LOCAL_TEST; then
  echo "========================================" 
  echo "LOCAL TEST DEPLOYMENT"
  echo "========================================"
  echo ""
  
  APP_ID="saltedlolly-audiobookshelf"
  UMBREL_USER="umbrel"
  
  echo "Deploying to umbrel-dev at $UMBREL_DEV_HOST..."
  echo ""
  
  # Check if we can reach umbrel-dev
  if ! ssh -o ConnectTimeout=5 "$UMBREL_USER@$UMBREL_DEV_HOST" "echo 'Connection successful'" > /dev/null 2>&1; then
    echo "❌ Error: Cannot connect to umbrel-dev at $UMBREL_DEV_HOST"
    echo "   Please check:"
    echo "   - umbrel-dev is running"
    echo "   - IP address is correct (currently: $UMBREL_DEV_HOST)"
    echo "   - SSH is accessible"
    exit 1
  fi
  
  echo "✓ Connected to umbrel-dev"
  echo ""
  
  # Check if app is currently installed
  echo "Checking if app is currently installed..."
  if ssh "$UMBREL_USER@$UMBREL_DEV_HOST" "test -d ~/umbrel/app-data/$APP_ID"; then
    echo "⚠️  App is currently installed on umbrel-dev"
    echo ""
    echo "The app must be uninstalled first. You can:"
    echo "  1. Uninstall via Web UI (right-click app icon → Uninstall)"
    echo ""
    read -p "Has the app been uninstalled? (y/N): " -n 1 -r
    echo ""
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
      echo "Please uninstall the app and run this script again with --localtest"
      exit 1
    fi
  fi
  
  # Copy app files to umbrel-dev  
  echo "Copying app files to umbrel-dev..."
  
  # Find the existing app store directory
  EXISTING_STORE=$(ssh "$UMBREL_USER@$UMBREL_DEV_HOST" "ls -1 /home/umbrel/umbrel/app-stores/ | grep 'getumbrel-umbrel-apps-github' | head -1")
  
  if [[ -z "$EXISTING_STORE" ]]; then
    echo "❌ Error: Could not find existing app store directory"
    exit 1
  fi
  
  echo "Using app store: $EXISTING_STORE"
  
  # Copy to umbrel-dev using the correct path structure
  rsync -av --exclude=".git" \
            --exclude=".gitignore" \
            --exclude=".gitkeep" \
            --exclude=".DS_Store" \
            --exclude="data" \
            --exclude="build.sh" \
            --exclude="network-shares-ui/node_modules" \
            --exclude="network-shares-ui/.npm" \
            "$APP_ROOT/" \
            "$UMBREL_USER@$UMBREL_DEV_HOST:/home/umbrel/umbrel/app-stores/$EXISTING_STORE/$APP_ID/"
  
  echo "✓ App files copied"
  echo ""
  echo "========================================" 
  echo "NEXT STEPS"
  echo "========================================" 
  echo ""
  echo "The NEW version (v$FULL_VERSION) is now on umbrel-dev with updated Docker image."
  echo ""
  echo "⚠️  CRITICAL: Umbrel only reads app files during installation!"
  echo "   You MUST reinstall for changes to take effect."
  echo ""
  echo "Steps to test:"
  echo ""
  echo "  1. REINSTALL from App Store:"
  echo "     • Go to App Store → Find 'Audiobookshelf'"
  echo "     • Click Install"
  echo "     • This will pull the NEW image from GHCR"
  echo ""
  echo "  2. TEST the app:"
  echo "     • Access at: http://$UMBREL_DEV_HOST/"
  echo "     • Configure network shares via Network Shares UI"
  echo ""
  echo "Built image on GHCR:"
  # Read from docker-compose.yml rather than $UI_DIGEST, which is only set
  # when config-tool was actually rebuilt this run - the compose file is
  # always accurate whether this run rebuilt it or left it unchanged.
  echo "  • $(grep -m1 "image: ${CONFIG_TOOL_UI_IMAGE_NAME}@" "$DOCKER_COMPOSE_FILE" | sed 's/^ *image: *//')"
  echo ""
elif $PUBLISH_TO_GITHUB; then
  echo "========================================" 
  echo "PUBLISHING TO GITHUB"
  echo "========================================" 
  echo ""
  
  # Commit and push to GitHub
  echo "Committing changes..."
  # Scoped staging only - never `git add -A`, which would sweep unrelated
  # changes elsewhere in the store into this app's release commit
  git add -- "$APP_ROOT" "$SCRIPT_DIR/../README.md"
  release_msg="release: v${FULL_VERSION} - ${RELEASE_NOTES}"
  git commit -m "$release_msg" || explain_failed_commit "$release_msg"
  echo "Pushing to GitHub..."
  git push || explain_failed_push
  echo ""
  echo "✓ Successfully published v${FULL_VERSION} to GitHub"
  echo ""
  echo "Built image on GHCR:"
  # Read from docker-compose.yml rather than $UI_DIGEST, which is only set
  # when config-tool was actually rebuilt this run - the compose file is
  # always accurate whether this run rebuilt it or left it unchanged.
  echo "  • $(grep -m1 "image: ${CONFIG_TOOL_UI_IMAGE_NAME}@" "$DOCKER_COMPOSE_FILE" | sed 's/^ *image: *//')"
  echo ""
else
  echo "Next steps:"
  echo "  1. Review changes: git diff"
  echo "  2. Test locally: ./build.sh --localtest"
  echo "  3. Publish: ./build.sh --publish"
fi
