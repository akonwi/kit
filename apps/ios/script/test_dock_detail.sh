#!/bin/sh
# Reads the detail of each kind of model question in the dock, in one session
# in the app on a simulator, against the server of an isolated Kit home that
# the app is already paired with (see test_pairing.sh). The server plays the
# stand-in model in script/fixtures/questions_model.py instead of a real one,
# and the session must use an OpenAI model:
#
#   python3 apps/ios/script/fixtures/questions_model.py 60951 &
#   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60951/v1/ kit server run ...
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_dock_detail.sh "Questions demo" [simulator-udid]
#
# It starts the turn that asks the questions. Screenshots are kept in the
# result bundle.
set -eu

title=${1:?Pass the title of a session on that server}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS dock detail flow"
simulator=$(flow_simulator "${2:-}")

KIT_DOCK_TITLE="$title" python3 - <<'PY'
import json, os, sys, urllib.request

home = os.environ["KIT_HOME"]
server = json.load(open(os.path.join(home, "run", "server.json")))
token = open(os.path.join(home, "run", "server.token")).read().strip()
headers = {"Authorization": "Bearer " + token, "X-Kit-Instance-ID": server["instanceId"],
           "X-Kit-Protocol-Version": str(server["protocolVersion"]), "Content-Type": "application/json"}

def call(path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(server["url"] + path, data=data, headers=headers)
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response) if response.length != 0 else None

title = os.environ["KIT_DOCK_TITLE"]
session = next((s for s in call("/v1/sessions")["sessions"] if s.get("name") == title), None)
if session is None:
    sys.exit(f"No session named {title}")
call("/v1/sessions/" + session["id"] + "/turns/prompts", {"text": "Ask me the release questions."})
PY

cd "$app_dir"
flow_run dock_detail env TEST_RUNNER_KIT_DOCK_DETAIL_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -resultBundlePath ".build/dock-detail-$(date +%s).xcresult" \
  -only-testing:KitUITests/DockDetailUITests test
flow_finish
