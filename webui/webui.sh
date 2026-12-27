#!/bin/sh
# zek WebUI v3 launcher (Flask).  ./webui.sh  →  http://127.0.0.1:8765
set -eu
cd "$(dirname "$0")"
[ -n "${PORT:-}" ] && export ZEKWEB_PORT="$PORT"
exec python3 app.py
