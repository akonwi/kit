#!/bin/sh
# Signs in to an MCP server from a request in the app on a simulator, through
# the system's sign-in sheet: closes the page, is refused, then approves, and
# the waiting call finishes. Runs against the server of an isolated Kit home
# that the app is already paired with (see test_pairing.sh), which plays the
# stand-in model and MCP server of script/fixtures/sign_in_server.py:
#
#   openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost \
#     -addext subjectAltName=DNS:localhost -addext extendedKeyUsage=serverAuth \
#     -keyout /tmp/sign-in-key.pem -out /tmp/sign-in-cert.pem
#   python3 apps/ios/script/fixtures/sign_in_server.py 60971 /tmp/sign-in-cert.pem /tmp/sign-in-key.pem &
#   OPENAI_API_KEY=stand-in OPENAI_BASE_URL=http://127.0.0.1:60971/v1/ kit server run ...
#   KIT_HOME=/tmp/kit-ios-dev apps/ios/script/test_sign_in.sh /tmp/sign-in-cert.pem 60971 <simulator-udid>
#
# The simulator trusts that certificate from then on, so use one to delete
# afterwards. Each run makes its own session and signs in afresh.
set -eu

certificate=${1:?Pass the certificate sign_in_server.py uses}
port=${2:?Pass the port sign_in_server.py uses}
requested=${3:?Pass the UDID of a simulator to trust the certificate}

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
app_dir=$(CDPATH= cd -- "$script_dir/.." && pwd)
. "$script_dir/lib/flow.sh"
flow_init
flow_require_home
flow_header "iOS MCP sign-in flow"
simulator=$(flow_simulator "$requested")
xcrun simctl keychain "$simulator" add-root-cert "$certificate"

title="Sign in $(date +%s)"
KIT_SIGN_IN_TITLE="$title" KIT_SIGN_IN_PORT="$port" python3 - <<'PY'
import json, os, urllib.request

home, title = os.environ["KIT_HOME"], os.environ["KIT_SIGN_IN_TITLE"]
server = json.load(open(os.path.join(home, "run", "server.json")))
token = open(os.path.join(home, "run", "server.token")).read().strip()
folder = os.path.join(home, "sign-in", title)
os.makedirs(folder)
with open(os.path.join(folder, ".mcp.json"), "w") as config:
    json.dump({"mcpServers": {"docs": {"url": f"http://127.0.0.1:{os.environ['KIT_SIGN_IN_PORT']}/mcp/{title.split()[-1]}", "auth": "oauth"}}}, config)
request = urllib.request.Request(
    server["url"] + "/v1/sessions", json.dumps({"cwd": folder, "name": title, "model": "openai/gpt-5.5"}).encode(),
    {"Authorization": "Bearer " + token, "X-Kit-Instance-ID": server["instanceId"],
     "X-Kit-Protocol-Version": str(server["protocolVersion"]), "Content-Type": "application/json"})
urllib.request.urlopen(request, timeout=60).read()
PY

cd "$app_dir"
flow_run sign_in env TEST_RUNNER_KIT_SIGN_IN_SESSION="$title" xcodebuild -project Kit.xcodeproj -scheme Kit \
  -destination "platform=iOS Simulator,id=$simulator" -derivedDataPath .build/xcode \
  -skipPackagePluginValidation -parallel-testing-enabled NO -resultBundlePath ".build/sign-in-$(date +%s).xcresult" \
  -only-testing:KitUITests/SignInUITests test
flow_finish
