#!/usr/bin/env bash
set -euo pipefail

repo=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
root="${XDG_DATA_HOME:-$HOME/.local/share}/openwhispr-local"
state="${XDG_STATE_HOME:-$HOME/.local/state}/openwhispr-local"
branch=local/enhanced-dictation
worktree="$root/build"
mkdir -p "$root/releases" "$state"
exec 9>"$state/update.lock"
flock -n 9 || { echo "An OpenWhispr update is already running."; exit 1; }

git -C "$repo" fetch origin main
base=$(git -C "$repo" rev-parse "$branch")
upstream=$(git -C "$repo" rev-parse origin/main)
if git -C "$repo" merge-base --is-ancestor "$upstream" "$base" &&
  [[ -x "$root/current/open-whispr" && "$(cat "$root/current/.source-commit" 2>/dev/null || true)" == "$base" ]]; then
  echo "OpenWhispr is up to date."
  exit 0
fi

if [[ $(git -C "$repo" branch --show-current) != "$branch" || -n $(git -C "$repo" status --porcelain) ]]; then
  echo "The feature branch must be checked out with a clean working tree."
  exit 1
fi

if [[ ! -e "$worktree/.git" ]]; then
  git -C "$repo" worktree add --detach "$worktree" "$base"
fi
git -C "$worktree" switch --detach "$base"
if ! git -C "$worktree" merge --no-edit "$upstream"; then
  conflicts=$(git -C "$worktree" diff --name-only --diff-filter=U)
  if git -C "$worktree" rev-parse -q --verify MERGE_HEAD >/dev/null; then
    git -C "$worktree" merge --abort
  fi
  if [[ -n "$conflicts" ]]; then
    printf 'OpenWhispr merge conflicts:\n%s\n' "$conflicts"
    if [[ $(cat "$state/conflict" 2>/dev/null || true) != "$base $upstream" ]]; then
      notify-send "OpenWhispr update needs a merge" "$conflicts" || true
      printf '%s %s\n' "$base" "$upstream" > "$state/conflict"
    fi
  fi
  exit 1
fi
candidate=$(git -C "$worktree" rev-parse HEAD)
cd "$worktree"
if ! command -v bun >/dev/null; then
  export PATH="$HOME/.bun/bin:$PATH"
fi
if [[ $(node -p 'Number(process.versions.node.split(".")[0])' 2>/dev/null || echo 0) -lt 24 ]]; then
  # Use a cached Node 24 binary when the system Node is older.
  node24=$(find "$HOME/.npm/_npx" -path '*/node/bin/node' -type f -print 2>/dev/null |
    while IFS= read -r executable; do
      if [[ $("$executable" -p 'process.versions.node.split(".")[0]') == 24 ]]; then
        printf '%s\n' "$executable"
      fi
    done | sed -n '1p')
  if [[ -z "$node24" ]]; then
    echo "Install Node.js 24 or put it on PATH for native Electron builds."
    exit 1
  fi
  export PATH="${node24%/*}:$PATH"
fi
command -v bun >/dev/null

ONNXRUNTIME_NODE_INSTALL=skip SKIP_INSTALL_APP_DEPS=1 npm ci --no-audit --no-fund
onnx=node_modules/onnxruntime-node/bin/napi-v6/linux/x64
previous="$root/current/resources/app.asar.unpacked/node_modules/onnxruntime-node/bin/napi-v6/linux/x64"
if cmp -s "$onnx/libonnxruntime.so.1" "$previous/libonnxruntime.so.1"; then
  for provider in "$previous"/libonnxruntime_providers_*.so; do
    [[ ! -f "$provider" ]] || cp "$provider" "$onnx/"
  done
fi
ffmpeg=node_modules/ffmpeg-static
if [[ ! -x "$ffmpeg/ffmpeg" ]]; then
  previous_bundle="$root/current/resources"
  node - "$ffmpeg" "$previous_bundle" <<'JS'
const fs = require("node:fs");
const path = require("node:path");
const asar = require("@electron/asar");
const [target, resources] = process.argv.slice(2);
const bundled = JSON.parse(
  asar.extractFile(path.join(resources, "app.asar"), "node_modules/ffmpeg-static/package.json")
);
const installed = JSON.parse(fs.readFileSync(path.join(target, "package.json")));
if (bundled.version !== installed.version) {
  throw new Error("The packaged FFmpeg fallback has a different npm package version.");
}
const previous = path.join(resources, "app.asar.unpacked/node_modules/ffmpeg-static");
for (const file of ["ffmpeg", "ffmpeg.LICENSE", "ffmpeg.README"]) {
  const source = path.join(previous, file);
  if (fs.existsSync(source)) fs.copyFileSync(source, path.join(target, file));
}
JS
  test -x "$ffmpeg/ffmpeg"
fi
bun run prebuild:linux
if [[ ! -x resources/bin/meeting-aec-helper-linux-x64 &&
  -x "$root/current/resources/bin/meeting-aec-helper-linux-x64" ]]; then
  cp "$root/current/resources/bin/meeting-aec-helper-linux-x64" resources/bin/
fi
bun run build:renderer
bun run electron-builder --linux --dir --publish never

bundle="$worktree/dist/linux-unpacked"
ELECTRON_RUN_AS_NODE=1 "$bundle/open-whispr-app" -e '
  const db = new (require(process.argv[1]))(":memory:");
  db.exec("CREATE VIRTUAL TABLE probe USING fts5(value)");
' "$bundle/resources/app.asar/node_modules/better-sqlite3"
ELECTRON_OVERRIDE_DIST_PATH="$bundle" \
  bun run node --import tsx --test --test-force-exit \
  test/helpers/linuxHotkeyMatrix.test.js test/helpers/linuxDbusService.test.js \
  test/helpers/audioManagerCleanupFallback.test.js test/helpers/assemblyAiDictation.test.js

release="$root/releases/$candidate"
stage=$(mktemp -d "$root/releases/.stage.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir "$stage/bundle"
cp -a "$bundle/." "$stage/bundle/"
printf '%s\n' "$candidate" > "$stage/bundle/.source-commit"

if [[ $(git -C "$repo" branch --show-current) != "$branch" ||
  $(git -C "$repo" rev-parse HEAD) != "$base" ||
  -n $(git -C "$repo" status --porcelain) ]]; then
  echo "The main checkout changed during the build. Retry from a clean feature branch."
  exit 1
fi
if [[ ! -d "$release" ]]; then
  mv -T "$stage/bundle" "$release"
fi
git -C "$repo" merge --ff-only "$candidate"
ln -s "releases/$candidate" "$stage/current"
mv -Tf "$stage/current" "$root/current"

# The app can rewrite its autostart Exec to the resolved release on launch.
# Keep a custom autostart pointing at the stable launcher after each upgrade.
autostart="${XDG_CONFIG_HOME:-$HOME/.config}/autostart/open-whispr.desktop"
if [[ -f "$autostart" ]]; then
  python3 - "$autostart" "$root" "$root/current/open-whispr" <<'PY'
import os
import sys
import tempfile
from pathlib import Path

entry, root, launcher = sys.argv[1:]
path = Path(entry)
lines = path.read_text().splitlines(keepends=True)
prefix = f'Exec="{root}/releases/'
updated = [
    f'Exec="{launcher}" --hidden\n'
    if line.startswith(prefix) and line.endswith('/open-whispr" --hidden\n')
    else line
    for line in lines
]
if updated != lines:
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as output:
        output.writelines(updated)
    os.chmod(output.name, path.stat().st_mode & 0o777)
    os.replace(output.name, path)
PY
fi
rm -f "$state/conflict"
echo "OpenWhispr $candidate is ready for the next launch."
