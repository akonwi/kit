# Kit for Mac's update feed and the public half of the key that signs it
# (ADR 0078), sourced by build_and_run.sh, check_update_keys.sh and
# make_appcast.sh. The private key never enters the repository: it is
# ~/.apple-developer/keys/kit_sparkle_ed25519.key, made by make_update_key.sh.
# shellcheck shell=bash
KIT_UPDATE_FEED='https://akonwi.io/kit/appcast.xml'
KIT_UPDATE_PUBLIC_KEY='h/SfC5aFHV8/lXAlI/nPI75pHeewUrT3SWVQmeoKJAE='
KIT_UPDATE_KEY_FILE="${KIT_SPARKLE_KEY:-$HOME/.apple-developer/keys/kit_sparkle_ed25519.key}"
