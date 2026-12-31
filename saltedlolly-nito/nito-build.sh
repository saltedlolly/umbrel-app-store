#!/usr/bin/env bash
set -euo pipefail

# Two independently-tracked images, both built externally (this script
# only ever pins, never builds):
#
# - Nito-Tools/nito-docker (the node, from Nito Core's verified release
#   binaries): built and published by its own repo's CI. Resolved and pinned here the same "pin an
#   externally-built image" way changedetection-build.sh / kubo-build.sh
#   pin their own upstream images.
#
# - ghcr.io/saltedlolly/nito-dashboard (the dashboard): built and pushed by
#   this store's own nito-dashboard-build.yml workflow, triggered when
#   docker-containers/nito-dashboard changes. That workflow builds via a
#   GitHub Actions-issued token (no local GHCR login, no standing
#   credential on any machine, and every published image traces back to
#   an exact committed source revision) and then calls this script with
#   --dashboard-tag/--dashboard-digest already resolved, the same way
#   changedetection-auto-release.yml/kubo-auto-release.yml pass an
#   already-resolved version into their own build scripts rather than
#   having the script re-discover it.
#
# nito-docker publishes numbered builds: v4.0.0-1, v4.0.0-2, ... The number
# goes up when the image is rebuilt with the same Nito Core version (fixes,
# monthly Debian updates) and restarts at 1 for a new Nito Core version.
# Each build has a GitHub Release of the same name. This script pins the
# exact build (nito-docker:v4.1.0-1@sha256:...).
#
# The repo and image used to be called docker-nito. Its builds up to
# v4.0.0-3 stay at ghcr.io/nito-tools/docker-nito; new ones are only
# published as ghcr.io/nito-tools/nito-docker. An old docker-nito pin is
# read as usual and moves to the new name with the next new build.
#
# Manifest version (user decision 2026-11-15): the first three numbers
# always match the Nito Core version, with .x appended for every later
# release, whatever caused it:
#   new Nito Core version            -> v4.0.0 (bare)
#   new nito-docker build, same core -> v4.0.0.1, v4.0.0.2, ...
#   dashboard change or --patch      -> next .x as well
# Unlike the other apps, the version never tracks the upstream image's own
# tag (v4.0.0-2); the build number goes in the release notes instead.
#
# Requirements:
# - Docker (for `docker buildx imagetools inspect`, no login needed - both
#   images are public)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_ROOT="$SCRIPT_DIR"
STORE_ROOT="$(cd "$APP_ROOT/.." && pwd)"
APP_ID="saltedlolly-nito"
COMPOSE_FILE="$APP_ROOT/docker-compose.yml"
MANIFEST_FILE="$APP_ROOT/umbrel-app.yml"

NITO_CORE_RELEASES_API="https://api.github.com/repos/NitoNetwork/Nito-core/releases"
NITO_IMAGE="ghcr.io/nito-tools/nito-docker"
LEGACY_NITO_IMAGE="ghcr.io/nito-tools/docker-nito"   # builds up to v4.0.0-3
NITO_DOCKER_RELEASES_API="https://api.github.com/repos/Nito-Tools/nito-docker/releases"
NITO_DOCKER_RELEASE_URL="https://github.com/Nito-Tools/nito-docker/releases/tag"
DASHBOARD_IMAGE="ghcr.io/saltedlolly/nito-dashboard"

# Everything in umbrel-app.yml's releaseNotes field ABOVE this marker is
# preserved untouched (manually-written notes); everything from the
# marker down is fully regenerated from NitoNetwork/Nito-core's own last
# two releases on every run.
RELEASE_NOTES_MARKER="--- NitoNetwork/Nito-core upstream release notes (auto-updated) ---"

MODE="check"
REQUESTED_NITO_VERSION=""
REQUESTED_NITO_BUILD=""
DASHBOARD_TAG=""
DASHBOARD_DIGEST=""
FORCE_PATCH=false
RELEASE_NOTES=""
UMBREL_DEV_HOST="${UMBREL_DEV_HOST:-192.168.215.2}"
UMBREL_USER="${UMBREL_USER:-umbrel}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Modes (choose one; default is --check):
  --check                 Check for a newer nito-docker release without editing files
  --update                Pin as needed and update the local package
  --localtest              Update, validate, and copy the package to umbrel-dev
  --publish                Update, validate, commit only this app, and push

Options:
  --nito-build <tag>         Pin this nito-docker build, for example v4.1.0-1 (used by CI)
  --nito-version <tag>       Pin the newest nito-docker build of this Nito Core version, e.g. v4.1.0
  --dashboard-tag <tag>      Pin nito-dashboard to this tag (used by CI - see nito-dashboard-build.yml)
  --dashboard-digest <sha>   The matching digest for --dashboard-tag (sha256:...)
  --patch                    Bump the trailing patch number for a local-only fix (neither
                             nito-docker nor the dashboard has changed)
  --notes <text>             Release notes used in umbrel-app.yml and the release commit
  --host <host-or-ip>        umbrel-dev host for --localtest (default: $UMBREL_DEV_HOST)
  -h, --help                 Show this help
EOF
}

fail() { echo "Error: $*" >&2; exit 1; }
require_command() { command -v "$1" >/dev/null 2>&1 || fail "Required command not found: $1"; }

current_manifest_version() {
  awk -F'"' '/^version:/ {print $2; exit}' "$MANIFEST_FILE"
}

current_pinned_tag() {
  local image="$1"
  grep -oE "${image}:[^@[:space:]]+" "$COMPOSE_FILE" | head -1 | cut -d: -f2
}

current_pinned_digest() {
  local image="$1"
  grep -oE "${image}:[^@[:space:]]+@sha256:[a-f0-9]{64}" "$COMPOSE_FILE" | head -1 | grep -oE 'sha256:[a-f0-9]{64}'
}

# "v4.0.0-2" -> "v4.0.0" (an old bare pin like "v3.0.1" stays as it is)
core_of() {
  printf '%s\n' "${1%-*}"
}

# The newest published nito-docker build, optionally for one Nito Core
# version only. Ordered by version number (Nito Core, then build), not date.
resolve_latest_nito_docker_build() {
  local core="${1:-}"
  curl -sfL "$NITO_DOCKER_RELEASES_API?per_page=50" | python3 -c "
import json, re, sys
core = sys.argv[1]
data = json.load(sys.stdin)
pattern = re.compile(r'^v([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9]+)\$')
builds = []
for r in data:
    m = pattern.match(r['tag_name'])
    if r['draft'] or r['prerelease'] or not m:
        continue
    if core and not r['tag_name'].startswith(core + '-'):
        continue
    builds.append((tuple(int(x) for x in m.groups()), r['tag_name']))
if not builds:
    sys.exit('No nito-docker build found' + (' for ' + core if core else ''))
print(max(builds)[1])
" "$core"
}

# The build a nito-docker image says it is (OCI label), to catch a tag that
# points somewhere unexpected
image_build_label() {
  local ref="$1"
  docker buildx imagetools inspect "$ref" --format '{{json .Image}}' 2>/dev/null | python3 -c "
import json, sys
data = json.load(sys.stdin)
images = data.values() if 'config' not in data else [data]
labels = {(i.get('config') or {}).get('Labels', {}).get('org.opencontainers.image.version') for i in images}
labels.discard(None)
print(labels.pop() if len(labels) == 1 else '')
"
}

inspect_image_digest() {
  local image="$1" tag="$2"
  local inspection
  echo "Inspecting $image:$tag..." >&2
  inspection="$(docker buildx imagetools inspect "$image:$tag")"
  grep -q 'Platform:[[:space:]]*linux/amd64' <<<"$inspection" || fail "$image:$tag does not publish linux/amd64"
  grep -q 'Platform:[[:space:]]*linux/arm64' <<<"$inspection" || fail "$image:$tag does not publish linux/arm64"
  local digest
  digest="$(awk '/^Digest:/ {print $2; exit}' <<<"$inspection")"
  [[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || fail "Could not resolve the multi-architecture digest for $image:$tag"
  printf '%s\n' "$digest"
}

# Optional 4th argument: the image name the pin has now, when it differs
# (the move from docker-nito to nito-docker)
update_compose_image() {
  local image="$1" tag="$2" digest="$3" from_image="${4:-$1}"
  python3 - "$COMPOSE_FILE" "$image" "$tag" "$digest" "$from_image" <<'PY'
from pathlib import Path
import re
import sys

compose_path = Path(sys.argv[1])
image, tag, digest, from_image = sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]

compose = compose_path.read_text()
# Matches either a real pin (tag@sha256:...) or the initial PENDING placeholder.
regex = re.compile(re.escape(f"image: {from_image}:") + r"(?:[^@\s]+@sha256:[a-f0-9]{64}|PENDING@sha256:PENDING)")
compose, count = regex.subn(f"image: {image}:{tag}@{digest}", compose, count=1)
if count != 1:
    raise SystemExit(f"Could not update the {from_image} image reference in docker-compose.yml")
compose_path.write_text(compose)
PY
}

# The dashboard shows the app's version from APP_VERSION (never hardcoded in
# the image, which is built before the version is known)
update_compose_app_version() {
  local new_version="$1"
  python3 - "$COMPOSE_FILE" "$new_version" <<'PY'
from pathlib import Path
import re
import sys

compose_path = Path(sys.argv[1])
compose, count = re.subn(r'(- APP_VERSION=)\S+', lambda m: m.group(1) + sys.argv[2], compose_path.read_text(), count=1)
if count != 1:
    raise SystemExit("Could not update APP_VERSION in docker-compose.yml")
compose_path.write_text(compose)
PY
}

update_manifest_version_and_notes() {
  local new_version="$1" notes="$2"
  python3 - "$MANIFEST_FILE" "$new_version" "$notes" <<'PY'
from pathlib import Path
import re
import sys

manifest_path = Path(sys.argv[1])
new_version, notes = sys.argv[2], sys.argv[3]

manifest = manifest_path.read_text()
manifest, count = re.subn(r'^version:\s*"[^"]+"$', f'version: "{new_version}"', manifest, count=1, flags=re.MULTILINE)
if count != 1:
    raise SystemExit("Could not update version in umbrel-app.yml")

# NOTES_MODE=reset (new upstream release): notes start afresh.
# NOTES_MODE=prepend (patch): add this release on top, keep the rest.
import os
entry = f"  ## {new_version}\n\n  - {notes}\n\n"
if os.environ.get("NOTES_MODE", "reset") == "prepend":
    manifest, count = re.subn(r"releaseNotes:[ \t]*>-\n", lambda m: m.group(0) + entry, manifest, count=1)
else:
    manifest, count = re.subn(
        r"releaseNotes:\s*>-\n.*?\ndeveloper:",
        "releaseNotes: >-\n" + entry + "developer:",
        manifest,
        count=1,
        flags=re.DOTALL,
    )
if count != 1:
    raise SystemExit("Could not update releaseNotes in umbrel-app.yml")
manifest_path.write_text(manifest)
PY
}

# Fetches NitoNetwork/Nito-core's own release notes for the two most
# recent stable releases and regenerates the auto-updated portion of
# umbrel-app.yml's releaseNotes field, preserving any manually-written
# notes above RELEASE_NOTES_MARKER byte-for-byte. Matches the pattern
# established in saltedlolly-audiobookshelf/abs-build.sh and
# saltedlolly-kubo/kubo-build.sh.
update_release_notes() {
  local target_tag="$1"
  echo "Fetching Nito-core's own release notes for $target_tag..."
  local releases_file
  releases_file="$(mktemp)"
  if ! curl -sfL "${NITO_CORE_RELEASES_API}?per_page=10" -o "$releases_file"; then
    echo "⚠️  Could not fetch upstream release notes, leaving releaseNotes as-is" >&2
    rm -f "$releases_file"
    return
  fi

  python3 - "$MANIFEST_FILE" "$target_tag" "$RELEASE_NOTES_MARKER" "$releases_file" "NitoNetwork/Nito-core" <<'PY'
import json
import re
import sys
from pathlib import Path

manifest_path = Path(sys.argv[1])
target_tag = sys.argv[2]
marker = sys.argv[3]
releases = json.loads(Path(sys.argv[4]).read_text())
repo_label = sys.argv[5]

stable = [r for r in releases if not r["draft"] and not r["prerelease"]]
stable.sort(key=lambda r: r["published_at"], reverse=True)

idx = next((i for i, r in enumerate(stable) if r["tag_name"] == target_tag), None)
# Only the upstream release this version ships (user decision 2026-09-28:
# keep release notes short)
selected = stable[idx : idx + 1] if idx is not None else stable[:1]
if not selected:
    sys.exit(f"Could not find release {target_tag} (or any stable release) to build notes from")


MAX_UPSTREAM_LINES = 40  # longer upstream notes are cut, with a link to the full text


def format_body(body: str, url: str = "") -> str:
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
    sections.append(f"  {repo_label} {r['tag_name']}\n\n{format_body(r.get('body') or '(no notes provided)', r.get('html_url', ''))}")

upstream_block = "\n\n\n".join(sections)
upstream_block += f"\n\n\n  See the full release history: https://github.com/{repo_label}/releases"

text = manifest_path.read_text()
m = re.search(r"^releaseNotes:\s*>-\n((?:.*\n)*?)(?=^\S)", text, re.MULTILINE)
if not m:
    sys.exit("Could not find releaseNotes block in umbrel-app.yml")

existing_block = m.group(1)
if marker in existing_block:
    manual_part = existing_block.split(marker, 1)[0].rstrip("\n")
else:
    manual_part = existing_block.rstrip("\n")

new_block = (manual_part.rstrip() + "\n\n\n" if manual_part.strip() else "") + f"  {marker}\n\n\n" + upstream_block + "\n\n"
new_text = text[: m.start(1)] + new_block + text[m.end(1) :]
manifest_path.write_text(new_text)
print(f"✓ Updated releaseNotes with {[r['tag_name'] for r in selected]}")
PY
  rm -f "$releases_file"
}

update_readme_version() {
  local new_version="$1"
  local readme_file="$STORE_ROOT/README.md"
  local today
  today=$(date +%F)
  [[ -f "$readme_file" ]] || { echo "⚠️  README.md not found, skipping"; return; }
  python3 - "$readme_file" "$new_version" "$today" <<'PY'
from pathlib import Path
import re
import sys

readme_path = Path(sys.argv[1])
new_version, today = sys.argv[2], sys.argv[3]
text = readme_path.read_text()
text = re.sub(r'(<td nowrap id="saltedlolly-nito-version"><code>)[^<]*(</code></td>)', rf"\g<1>{new_version}\g<2>", text, count=1)
text = re.sub(r'id="saltedlolly-nito-date">(\d{4}-\d{2}-\d{2})', f'id="saltedlolly-nito-date">{today}', text, count=1)
readme_path.write_text(text)
PY
}

validate_package() {
  echo "Validating package..."
  bash -n "$0"
  python3 - "$COMPOSE_FILE" "$MANIFEST_FILE" "$APP_ID" <<'PY'
from pathlib import Path
import re
import sys

compose = Path(sys.argv[1]).read_text()
manifest = Path(sys.argv[2]).read_text()
app_id = sys.argv[3]

if not re.search(rf"^id:\s*{re.escape(app_id)}$", manifest, re.MULTILINE):
    raise SystemExit("Manifest ID does not match the app directory")
if re.search(r"^\s*image:.*:latest(?:@|\s|$)", compose, re.MULTILINE):
    raise SystemExit("Compose contains a latest image tag")
images = re.findall(r"^\s*image:\s*(\S+)", compose, re.MULTILINE)
if not images:
    raise SystemExit("Compose contains no runtime images")
for image in images:
    if "PENDING" in image:
        raise SystemExit(f"Image still has a PENDING placeholder: {image}")
    if not re.search(r":[^@\s]+@sha256:[a-f0-9]{64}$", image):
        raise SystemExit(f"Image is not pinned by tag and digest: {image}")
if not re.search(r'^\s*-\s*"8820:8820/tcp"', compose, re.MULTILINE):
    raise SystemExit("Expected the swarm P2P port (8820 tcp) to be published")
if re.search(r"^\s*-\s*[\"']?8825:", compose, re.MULTILINE):
    raise SystemExit("The RPC port (8825) must not be published directly")
PY

  local validation_override
  validation_override="$(mktemp)"
  printf '%s\n' 'services:' '  app_proxy:' '    image: docker.io/library/busybox:1.37.0' >"$validation_override"
  APP_DATA_DIR="$APP_ROOT" UMBREL_ROOT="$APP_ROOT" NETWORK_IP="10.21.0.0" \
    docker compose -f "$COMPOSE_FILE" -f "$validation_override" config --quiet
  rm -f "$validation_override"

  git -C "$STORE_ROOT" diff --check -- "$APP_ID"
  echo "Package validation passed."
}

deploy_localtest() {
  require_command ssh; require_command rsync
  ssh -o ConnectTimeout=5 "$UMBREL_USER@$UMBREL_DEV_HOST" "true" || fail "Could not connect to umbrel-dev at $UMBREL_DEV_HOST"
  local store_dir
  store_dir="$(ssh "$UMBREL_USER@$UMBREL_DEV_HOST" "find /home/umbrel/umbrel/app-stores -maxdepth 1 -type d -name 'getumbrel-umbrel-apps-github-*' -print | head -1")"
  [[ -n "$store_dir" ]] || fail "Could not find the official app-store directory on umbrel-dev"
  rsync -av --exclude='.DS_Store' --exclude='README.md' --exclude='nito-build.sh' \
    "$APP_ROOT/" "$UMBREL_USER@$UMBREL_DEV_HOST:$store_dir/$APP_ID/"
  echo "Copied $APP_ID to $UMBREL_DEV_HOST. Dashboard: http://$UMBREL_DEV_HOST:3000  Swarm: $UMBREL_DEV_HOST:8820"
}

publish_package() {
  require_command git
  [[ -n "$RELEASE_NOTES" ]] || fail "--publish requires --notes"
  local staged_outside
  staged_outside="$(git -C "$STORE_ROOT" diff --cached --name-only | \
    awk -v prefix="$APP_ID/" 'index($0, prefix) != 1 && $0 != "README.md" {print}')"
  [[ -z "$staged_outside" ]] || fail "Unstage unrelated files before publishing: $staged_outside"
  git -C "$STORE_ROOT" add -- "$APP_ROOT" "$STORE_ROOT/README.md"
  git -C "$STORE_ROOT" diff --cached --quiet && fail "There are no Nito changes to publish"
  release_msg="release: Nito $TARGET_MANIFEST_VERSION - $RELEASE_NOTES"
  git -C "$STORE_ROOT" commit -m "$release_msg" || explain_failed_commit "$release_msg"
  git -C "$STORE_ROOT" push || explain_failed_push
  echo "Published Nito $TARGET_MANIFEST_VERSION."
}

########################################

# Git sync pre-flight check - prevents pushing to stale branch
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

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --update) MODE="update"; shift ;;
    --localtest) MODE="localtest"; shift ;;
    --publish) MODE="publish"; shift ;;
    --nito-version) REQUESTED_NITO_VERSION="$2"; shift 2 ;;
    --nito-build) REQUESTED_NITO_BUILD="$2"; shift 2 ;;
    --dashboard-tag) DASHBOARD_TAG="$2"; shift 2 ;;
    --dashboard-digest) DASHBOARD_DIGEST="$2"; shift 2 ;;
    --patch) FORCE_PATCH=true; shift ;;
    --notes) RELEASE_NOTES="$2"; shift 2 ;;
    --host) UMBREL_DEV_HOST="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) fail "Unknown option: $1" ;;
  esac
done

# Git sync check (if publishing)
if [[ "${PUBLISH_TO_GITHUB:-false}" == "true" ]] || [[ "${MODE:-}" == "publish" ]]; then
  check_git_sync
  echo ""
fi
[[ -z "$DASHBOARD_TAG" && -n "$DASHBOARD_DIGEST" ]] && fail "--dashboard-digest requires --dashboard-tag"
[[ -n "$DASHBOARD_TAG" && -z "$DASHBOARD_DIGEST" ]] && fail "--dashboard-tag requires --dashboard-digest"

require_command curl; require_command python3; require_command docker

CURRENT_MANIFEST_VERSION="$(current_manifest_version)"
# The pin may still use the old image name (docker-nito)
CURRENT_NITO_IMAGE="$NITO_IMAGE"
grep -qF "image: $NITO_IMAGE:" "$COMPOSE_FILE" || CURRENT_NITO_IMAGE="$LEGACY_NITO_IMAGE"
CURRENT_NITO_TAG="$(current_pinned_tag "$CURRENT_NITO_IMAGE")"
[[ -n "$CURRENT_NITO_TAG" ]] || fail "Could not find the $NITO_IMAGE pin in docker-compose.yml"
CURRENT_NITO_CORE="$(core_of "$CURRENT_NITO_TAG")"

if [[ -n "$REQUESTED_NITO_BUILD" ]]; then
  TARGET_NITO_TAG="$REQUESTED_NITO_BUILD"
elif [[ -n "$REQUESTED_NITO_VERSION" ]]; then
  TARGET_NITO_TAG="$(resolve_latest_nito_docker_build "$REQUESTED_NITO_VERSION")"
elif [[ -n "$DASHBOARD_TAG" ]]; then
  # A dashboard-only CI call (nito-dashboard-build.yml) never moves the
  # nito-docker pin: new builds go through nito-auto-release.yml and its
  # 2-day buffer.
  TARGET_NITO_TAG="$CURRENT_NITO_TAG"
else
  TARGET_NITO_TAG="$(resolve_latest_nito_docker_build)"
fi
if [[ "$TARGET_NITO_TAG" != "$CURRENT_NITO_TAG" || -n "$REQUESTED_NITO_BUILD$REQUESTED_NITO_VERSION" ]]; then
  [[ "$TARGET_NITO_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+$ ]] || fail "Unsupported nito-docker build tag: $TARGET_NITO_TAG (expected vX.Y.Z-N)"
fi
TARGET_NITO_CORE="$(core_of "$TARGET_NITO_TAG")"
NITO_CHANGED="false"; [[ "$TARGET_NITO_CORE" != "$CURRENT_NITO_CORE" ]] && NITO_CHANGED="true"

# Always resolve the digest, even for the same tag: a build tag never moves,
# but an old bare pin (v3.0.1) could. Only a different image counts as an
# update; the same image under its build tag just renames the pin.
# The current build stays where it is; any other build comes from the new
# image name, where all new builds are published.
TARGET_NITO_IMAGE="$NITO_IMAGE"
[[ "$TARGET_NITO_TAG" == "$CURRENT_NITO_TAG" ]] && TARGET_NITO_IMAGE="$CURRENT_NITO_IMAGE"
NITO_DIGEST="$(inspect_image_digest "$TARGET_NITO_IMAGE" "$TARGET_NITO_TAG")"
CURRENT_NITO_DIGEST="$(current_pinned_digest "$CURRENT_NITO_IMAGE")"
NITO_PIN_CHANGED="false"; [[ "$NITO_DIGEST" != "$CURRENT_NITO_DIGEST" ]] && NITO_PIN_CHANGED="true"
NITO_TAG_RENAMED="false"; [[ "$NITO_PIN_CHANGED" == "false" && "$TARGET_NITO_TAG" != "$CURRENT_NITO_TAG" ]] && NITO_TAG_RENAMED="true"
if [[ "$NITO_PIN_CHANGED" == "true" && "$TARGET_NITO_TAG" == *-* ]]; then
  label="$(image_build_label "$TARGET_NITO_IMAGE@$NITO_DIGEST")"
  [[ -z "$label" || "$label" == "$TARGET_NITO_TAG" ]] || fail "$TARGET_NITO_IMAGE:$TARGET_NITO_TAG says it is build $label"
fi

# Dashboard changes are only ever known because nito-dashboard-build.yml
# just built one and told us via --dashboard-tag/--dashboard-digest - this
# script has no way to detect a dashboard source change on its own, since
# building it is deliberately not this script's job any more.
CURRENT_DASHBOARD_TAG="$(current_pinned_tag "$DASHBOARD_IMAGE")"
DASHBOARD_CHANGED="false"; [[ -n "$DASHBOARD_TAG" && "$DASHBOARD_TAG" != "$CURRENT_DASHBOARD_TAG" ]] && DASHBOARD_CHANGED="true"

if [[ "$NITO_CHANGED" == "true" ]]; then
  # New Nito Core version: the bare version, matching Nito Core exactly
  TARGET_MANIFEST_VERSION="$TARGET_NITO_CORE"
elif [[ "$NITO_PIN_CHANGED" == "true" || "$DASHBOARD_CHANGED" == "true" || "$FORCE_PATCH" == "true" ]]; then
  if [[ "$CURRENT_MANIFEST_VERSION" =~ ^(v[0-9]+\.[0-9]+\.[0-9]+)\.([0-9]+)$ ]]; then
    TARGET_MANIFEST_VERSION="${BASH_REMATCH[1]}.$((BASH_REMATCH[2] + 1))"
  else
    TARGET_MANIFEST_VERSION="${CURRENT_MANIFEST_VERSION}.1"
  fi
else
  TARGET_MANIFEST_VERSION="$CURRENT_MANIFEST_VERSION"
fi

echo
echo "Current manifest version:   $CURRENT_MANIFEST_VERSION"
echo "Current nito-docker build:  $CURRENT_NITO_TAG (Nito Core $CURRENT_NITO_CORE, $CURRENT_NITO_IMAGE)"
echo "Target nito-docker build:   $TARGET_NITO_TAG (new Nito Core: $NITO_CHANGED, new image: $NITO_PIN_CHANGED, tag renamed: $NITO_TAG_RENAMED)"
echo "Dashboard pin requested:    ${DASHBOARD_TAG:-none} (changed: $DASHBOARD_CHANGED)"
echo "Resulting manifest version: $TARGET_MANIFEST_VERSION"
echo

if [[ "$MODE" == "check" ]]; then
  if [[ "$NITO_CHANGED" == "false" && "$NITO_PIN_CHANGED" == "false" && "$NITO_TAG_RENAMED" == "false" && "$DASHBOARD_CHANGED" == "false" && "$FORCE_PATCH" != "true" ]]; then
    echo "Nothing to update."
  else
    echo "An update is available. Run with --update to prepare it."
  fi
  exit 0
fi

if [[ "$NITO_TAG_RENAMED" == "true" ]]; then
  update_compose_image "$TARGET_NITO_IMAGE" "$TARGET_NITO_TAG" "$NITO_DIGEST" "$CURRENT_NITO_IMAGE"
  echo "Renamed the nito-docker pin to $TARGET_NITO_TAG (same image)."
fi

if [[ "$NITO_CHANGED" == "false" && "$NITO_PIN_CHANGED" == "false" && "$DASHBOARD_CHANGED" == "false" && "$FORCE_PATCH" != "true" ]]; then
  echo "Nothing to release (pass --patch to publish a local-only packaging fix)."
  exit 0
fi

if [[ "$NITO_CHANGED" == "true" || "$NITO_PIN_CHANGED" == "true" ]]; then
  update_compose_image "$TARGET_NITO_IMAGE" "$TARGET_NITO_TAG" "$NITO_DIGEST" "$CURRENT_NITO_IMAGE"
fi

if [[ "$DASHBOARD_CHANGED" == "true" ]]; then
  update_compose_image "$DASHBOARD_IMAGE" "$DASHBOARD_TAG" "$DASHBOARD_DIGEST"
fi

if [[ -z "$RELEASE_NOTES" ]]; then
  if [[ "$NITO_CHANGED" == "true" ]]; then
    RELEASE_NOTES="Update to Nito Core $TARGET_NITO_CORE."
  elif [[ "$NITO_PIN_CHANGED" == "true" ]]; then
    RELEASE_NOTES="Rebuilt node image, Nito Core $TARGET_NITO_CORE unchanged."
  elif [[ "$DASHBOARD_CHANGED" == "true" ]]; then
    RELEASE_NOTES="Update the dashboard."
  else
    RELEASE_NOTES="Local-only packaging fix."
  fi
fi

# Name the nito-docker build and link its release (which lists what changed)
# whenever the node image changes, unless the notes already do
if [[ "$NITO_PIN_CHANGED" == "true" && "$TARGET_NITO_TAG" == *-* && "$RELEASE_NOTES" != *"$TARGET_NITO_TAG"* ]]; then
  RELEASE_NOTES="$RELEASE_NOTES Node image: nito-docker $TARGET_NITO_TAG ($NITO_DOCKER_RELEASE_URL/$TARGET_NITO_TAG)."
fi

if [[ "$NITO_CHANGED" == "true" ]]; then export NOTES_MODE=reset; else export NOTES_MODE=prepend; fi
update_manifest_version_and_notes "$TARGET_MANIFEST_VERSION" "$RELEASE_NOTES"
update_compose_app_version "$TARGET_MANIFEST_VERSION"
update_release_notes "$TARGET_NITO_CORE"
update_readme_version "$TARGET_MANIFEST_VERSION"

validate_package

case "$MODE" in
  update) echo "Updated the local Nito package. Review with: git diff -- $APP_ID" ;;
  localtest) deploy_localtest ;;
  publish) publish_package ;;
esac
