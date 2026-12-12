#!/usr/bin/env bash
set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if [[ "${1:-}" == "--test" ]]; then
    exec python3 "$SCRIPT_DIR/gui_app.py" --test
fi

PORT="${BASHQL_PORT:-8765}"
while python3 -c "import socket,sys; s=socket.socket(); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)" 2>/dev/null; do
    PORT=$((PORT + 1))
done
export BASHQL_PORT="$PORT"
URL="http://127.0.0.1:$PORT"

python3 "$SCRIPT_DIR/gui_app.py" &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT INT TERM

for _ in $(seq 1 30); do
    if python3 -c "import urllib.request; urllib.request.urlopen('$URL/api/health', timeout=1)" >/dev/null 2>&1; then
        break
    fi
    sleep 0.15
done

echo "============================================================"
echo "  BashQL Studio v3.0 Desktop App is running at: $URL"
echo "  Press Ctrl+C here or click 'Exit' inside the app to close."
echo "============================================================"

if command -v msedge.exe >/dev/null 2>&1; then
    msedge.exe --app="$URL" >/dev/null 2>&1 &
elif [ -x "/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" ]; then
    "/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe" --app="$URL" >/dev/null 2>&1 &
elif [ -x "/mnt/c/Program Files/Microsoft/Edge/Application/msedge.exe" ]; then
    "/mnt/c/Program Files/Microsoft/Edge/Application/msedge.exe" --app="$URL" >/dev/null 2>&1 &
elif [ -x "/mnt/c/Program Files/Google/Chrome/Application/chrome.exe" ]; then
    "/mnt/c/Program Files/Google/Chrome/Application/chrome.exe" --app="$URL" >/dev/null 2>&1 &
elif command -v cmd.exe >/dev/null 2>&1; then
    cmd.exe /c start "" "$URL" >/dev/null 2>&1 &
elif command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$URL" >/dev/null 2>&1 &
fi

wait $SERVER_PID
