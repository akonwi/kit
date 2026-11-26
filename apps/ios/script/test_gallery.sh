#!/bin/sh
# Sends four images in one session in the app on a simulator, against the
# server of an isolated Kit home that the app is already paired with (see
# test_pairing.sh), then swipes, zooms and pans through them in the viewer.
# Sending starts a turn, so the server plays the stand-in model in
# script/fixtures/long_reply_model.py instead of a real one:
#
#   python3 apps/ios/script/fixtures/long_reply_model.py 60932 &
#   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60932/v1/ kit server run ...
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_gallery.sh "Gallery demo" [simulator-udid]
#
# The images come from script/fixtures/make_gallery_images.py. Screenshots
# are kept in the result bundle.
set -eu

: "${KIT_HOME:?Set KIT_HOME to an isolated Kit home whose server is running}"
case "$KIT_HOME" in
  "$HOME/.kit" | "$HOME/.kit/") echo "Refusing the default Kit home; use an isolated one." >&2; exit 1 ;;
esac
title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
simulator=${2:-$(xcrun simctl list devices booted | sed -n 's/.*(\([0-9A-F-]\{36\}\)) (Booted).*/\1/p' | head -n 1)}
[ -n "$simulator" ] || { echo "Boot a simulator or pass its UDID." >&2; exit 1; }

images=$(mktemp -d)
trap 'rm -rf "$images"' EXIT
python3 "$script_dir/fixtures/make_gallery_images.py" "$images" > /dev/null

KIT_GALLERY_TITLE="$title" KIT_GALLERY_IMAGES="$images" python3 - <<'PY'
import json, os, sys, urllib.request, uuid

home = os.environ["KIT_HOME"]
server = json.load(open(os.path.join(home, "run", "server.json")))
token = open(os.path.join(home, "run", "server.token")).read().strip()
headers = {"Authorization": "Bearer " + token, "X-Kit-Instance-ID": server["instanceId"],
           "X-Kit-Protocol-Version": str(server["protocolVersion"])}

def call(path, body=None, data=None, content_type="application/json"):
    if body is not None:
        data = json.dumps(body).encode()
    request = urllib.request.Request(server["url"] + path, data=data, headers={**headers, "Content-Type": content_type})
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response) if response.length != 0 else None

title = os.environ["KIT_GALLERY_TITLE"]
session = next((s for s in call("/v1/sessions")["sessions"] if s.get("name") == title), None)
if session is None:
    sys.exit(f"No session named {title}")
folder = os.environ["KIT_GALLERY_IMAGES"]
ids = []
for name in ["photo-1.png", "photo-2.png", "screenshot.png", "photo-3.png"]:
    boundary = uuid.uuid4().hex
    content = open(os.path.join(folder, name), "rb").read()
    form = (f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"{name}\"\r\n"
            f"Content-Type: image/png\r\n\r\n").encode() + content + f"\r\n--{boundary}--\r\n".encode()
    ids.append(call(f"/v1/sessions/{session['id']}/attachments", data=form,
                    content_type="multipart/form-data; boundary=" + boundary)["id"])
call(f"/v1/sessions/{session['id']}/turns/prompts", {"text": "#gallery Here are the screens.", "attachmentIds": ids})
PY

cd "$app_dir"
TEST_RUNNER_KIT_GALLERY_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/gallery-$(date +%s).xcresult" \
  -only-testing:KitUITests/GalleryUITests test
