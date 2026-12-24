#!/usr/bin/env bash
# Build the FooFlo APK on the build machine and publish it for in-app update.
# Usage: PUBLISH_HOST=<ssh alias> mobile/tools/publish_apk.sh
# Env (all optional except PUBLISH_HOST): JAVA_HOME ANDROID_HOME FLUTTER
#   GRADLE_OPTS PUBLISH_DIR PUBLIC_BASE NOTES ALLOW_DIRTY=1 KEEP
set -euo pipefail

export JAVA_HOME="${JAVA_HOME:-$HOME/dev/android-tools/jdk17}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/dev/android-tools/android-sdk}"
export GRADLE_OPTS="${GRADLE_OPTS:--Xmx2g}"
FLUTTER="${FLUTTER:-$HOME/dev/flutter/bin/flutter}"
PUBLISH_DIR="${PUBLISH_DIR:-/var/www/foofloo-dl}"
PUBLIC_BASE="${PUBLIC_BASE:-https://lastfm.iskcon.lutsk.ua/dl/foofloo}"
KEEP=3

: "${PUBLISH_HOST:?set PUBLISH_HOST to the ssh alias of the web server}"

mobile_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_dir="$(git -C "$mobile_dir" rev-parse --show-toplevel)"

if [[ -n "$(git -C "$repo_dir" status --porcelain)" && "${ALLOW_DIRTY:-0}" != 1 ]]; then
  echo "working tree is dirty; commit or set ALLOW_DIRTY=1" >&2
  exit 1
fi

code="$(git -C "$repo_dir" rev-list --count HEAD)"
name="$(sed -n 's/^version:[[:space:]]*\([^+[:space:]]*\).*/\1/p' "$mobile_dir/pubspec.yaml" | head -n1)"
[[ -n "$name" ]] || { echo "cannot read version from pubspec.yaml" >&2; exit 1; }
notes="${NOTES:-$(git -C "$repo_dir" log -1 --format=%s -- mobile)}"

# Release build signed with this build machine's debug key (see build.gradle.kts):
# the same key as the app already on the phone, so the update installs over it.
# Release matters: SSH runs in Dart and is several times slower in a debug build.
cd "$mobile_dir"
"$FLUTTER" build apk --release --target-platform android-arm64 \
  --build-number "$code" --build-name "$name"

src="$mobile_dir/build/app/outputs/flutter-apk/app-release.apk"
[[ -f "$src" ]] || { echo "APK not found: $src" >&2; exit 1; }

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
apk="foofloo-$code.apk"
cp "$src" "$out/$apk"
size="$(wc -c < "$out/$apk" | tr -d ' ')"
sha="$(sha256sum "$out/$apk" | cut -d' ' -f1)"
built_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Pass values via env so quotes/newlines in the notes are escaped properly.
VC="$code" VN="$name" URL="$PUBLIC_BASE/$apk" SZ="$size" SHA="$sha" \
  NT="$notes" BA="$built_at" python3 - > "$out/latest.json" <<'PY'
import json, os
e = os.environ
print(json.dumps({
    "version_code": int(e["VC"]), "version_name": e["VN"], "url": e["URL"],
    "size": int(e["SZ"]), "sha256": e["SHA"], "notes": e["NT"],
    "built_at": e["BA"],
}, ensure_ascii=False, indent=2))
PY

# APK first, manifest last, each via a temp name + mv (atomic on the server).
scp -q "$out/$apk" "$PUBLISH_HOST:$PUBLISH_DIR/.$apk.tmp"
ssh "$PUBLISH_HOST" mv "'$PUBLISH_DIR/.$apk.tmp'" "'$PUBLISH_DIR/$apk'"
scp -q "$out/latest.json" "$PUBLISH_HOST:$PUBLISH_DIR/.latest.json.tmp"
ssh "$PUBLISH_HOST" mv "'$PUBLISH_DIR/.latest.json.tmp'" "'$PUBLISH_DIR/latest.json'"

# Keep the newest $KEEP APKs (by version code), delete the rest.
ssh "$PUBLISH_HOST" "cd '$PUBLISH_DIR' && ls -1 foofloo-*.apk | sort -t- -k2 -n -r | tail -n +$((KEEP + 1)) | xargs -r rm -f --"

echo "published $PUBLIC_BASE/latest.json (version $name, code $code, $size bytes)"
