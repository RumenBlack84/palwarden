#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Brian Grant
set -u
DIR="$(cd "$(dirname "$0")" && pwd)"
source "$DIR/../lib/assert.sh"
WORK=$(mktemp -d) || exit 1
api_pid=""
trap 'if [[ -n "$api_pid" ]]; then kill "$api_pid" 2>/dev/null; wait "$api_pid" 2>/dev/null; fi; rm -rf "$WORK"' EXIT
export FIXTURE="$WORK" PALWARDEN_S6_SVC_DIR="$WORK/svc"
export PALWARDEN_LIFECYCLE_LOCK="$WORK/lock" PALWARDEN_LIFECYCLE_STATE_DIR="$WORK/lifecycle"
export PALWORLD_SETTINGS_ENV="$WORK/settings.env" PALWARDEN_MODE=embedded
export PATH="$WORK/bin:$PATH"
service="$WORK/svc/palworld-server"
mkdir -p "$WORK/bin" "$service"
cat > "$WORK/bin/s6-svstat" <<'EOF'
#!/usr/bin/env bash
cat "$FIXTURE/state"
EOF
cat > "$WORK/bin/s6-svc" <<'EOF'
#!/usr/bin/env bash
printf 'svc %s\n' "$1" >> "$FIXTURE/events"
case "$1" in
  -Q) touch "$2/down"; echo 'true false false 123' > "$FIXTURE/state" ;;
  -wu) rm -f "${!#}/down"; echo 'true true true 124' > "$FIXTURE/state" ;;
esac
EOF
cat > "$WORK/bin/s6-svwait" <<'EOF'
#!/usr/bin/env bash
printf 'wait %s\n' "$1" >> "$FIXTURE/events"
printf '%s\n' "$*" > "$FIXTURE/wait-args"
if grep -q '^false false false ' "$FIXTURE/state"; then exit 0; fi
exit 99
EOF
cat > "$WORK/bin/apply" <<'EOF'
#!/usr/bin/env bash
touch "$FIXTURE/applied"
EOF
chmod +x "$WORK/bin/"*
STOP="$DIR/../../sbin/palworld-graceful-stop"
RESTART="$DIR/../../sbin/palworld-graceful-restart"

# An unreadable/invalid REST config is deliberately irrelevant while asleep.
printf 'exit 42\n' > "$PALWORLD_SETTINGS_ENV"
printf 'false false false -1\n' > "$WORK/state"
touch "$service/down"
: > "$WORK/events"
out=$(timeout 8 bash "$STOP" --wait 300 2>&1); rc=$?
assert_eq "$rc" 0 "confirmed sleeping game needs no API or countdown ($out)"
assert_eq "$(<"$WORK/events")" 'wait -D' 'sleep only checks finish; no signal or control request'

# A live wanted-down instance could have an outstanding shutdown countdown.
# The waiter times out; no config write, new signal, or start may follow.
printf 'true false false 123\n' > "$WORK/state"
: > "$WORK/events"
out=$(PALWORLD_APPLY_BIN="$WORK/bin/apply" timeout 8 bash "$RESTART" --apply-config 2>&1); rc=$?
assert_eq "$rc" 1 "pending stop timeout is a restart failure ($out)"
assert_eq "$(<"$WORK/events")" 'wait -D' 'pending shutdown is observation-only'
assert_path_absent "$WORK/applied" 'timed-out stop never applies config'
assert_file_exists "$service/down" 'failed stop leaves wanted-down intact'
state=$(PYTHONPATH="$DIR/../../lib" python3 -m palwarden_lifecycle state --json)
assert_contains "$state" '"status": "unsafe"' 'failed stop preserves the wake fence after releasing the lock'
mkdir -p "$WORK/game/steamapps"
manifest="$WORK/game/steamapps/appmanifest_2394010.acf"
printf '"buildid" "100"\n' > "$manifest"
export PALWORLD_INSTALL_DIR="$WORK/game" PALWORLD_STEAMCMD="$DIR/../fixtures/fake-steamcmd"
export PALWORLD_DROP_PRIV='' PALWARDEN_GRACEFUL_STOP_BIN="$STOP"
out=$(timeout 8 bash "$DIR/../../sbin/palworld-update" 2>&1); rc=$?
assert_eq "$rc" 1 "update aborts when shutdown cannot be confirmed ($out)"
assert_file_contains "$manifest" '"100"' 'unconfirmed shutdown never updates the installed Steam build'

python3 - "$WORK" <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
from pathlib import Path
import sys

work = Path(sys.argv[1])

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(503 if (work / 'not-ready').exists() else 200)
        self.end_headers()

    def do_POST(self):
        data = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        with (work / 'events').open('a') as log:
            print(self.path, data.get('waittime', ''), file=log)
        if self.path.endswith('/shutdown'):
            (work / 'message').write_text(data['message'])
            if data['waittime'] <= 0:
                self.send_response(400)
                self.end_headers()
                return
            if (work / 'lose-reply').exists():
                return
            (work / 'state').write_text('false false false -1\n')
        self.send_response(200)
        self.end_headers()

    def log_message(self, *_args):
        pass

with HTTPServer(('127.0.0.1', 0), Handler) as server:
    (work / 'port').write_text(str(server.server_port))
    server.serve_forever()
PY
api_pid=$!
for ((i=0;i<100;i++)); do [[ ! -s "$WORK/port" ]] || break; sleep .02; done
[[ -s "$WORK/port" ]] || { fail 'HTTP fixture did not bind'; assert_report; exit 1; }
printf 'REST_API_ENABLED=True\nREST_API_PORT=%s\nADMIN_PASSWORD=fixture-only\n' \
  "$(<"$WORK/port")" > "$PALWORLD_SETTINGS_ENV"
for notice in 0 30 300; do
    effective=$notice
    if [[ "$notice" == 0 ]]; then effective=1; fi
    rm -f "$service/down"
    printf 'true true true 123\n' > "$WORK/state"
    : > "$WORK/events"
    out=$(timeout 8 bash "$STOP" --wait "$notice" 2>&1); rc=$?
    assert_eq "$rc" 0 "confirmed REST shutdown with wait $notice ($out)"
    assert_eq "$(<"$WORK/events")" \
      $'svc -Q\n/v1/api/save \n/v1/api/shutdown '"$effective"$'\nwait -D' \
      'fence, REST save, timed shutdown, and passive wait occur in order'
    assert_contains "$(<"$WORK/wait-args")" "-t $(((120 + effective) * 1000)) " 'deadline includes effective player notice'
    assert_contains "$(<"$WORK/message")" "in $effective second" 'generated player notice matches shutdown payload'
done
rm -f "$service/down"
touch "$WORK/lose-reply"
printf 'true true true 123\n' > "$WORK/state"
: > "$WORK/events"
out=$(timeout 8 bash "$STOP" --wait 0 2>&1); rc=$?
assert_eq "$rc" 1 "lost shutdown reply is not reported as success ($out)"
assert_contains "$out" 'without retry' 'uncertain admission is named'
out=$(timeout 8 bash "$STOP" --wait 0 2>&1); rc=$?
assert_eq "$rc" 1 "new controller does not reissue a potentially pending request ($out)"
assert_eq "$(grep -c '^/v1/api/shutdown ' "$WORK/events")" 1 'only one shutdown request reached the server'
assert_eq "$(grep -c '^svc ' "$WORK/events")" 1 'neither controller forced an immediate stop or restart'

printf 'false false false -1\n' > "$WORK/state"
: > "$WORK/events"
out=$(timeout 8 bash "$RESTART" --wait 300 --startup-timeout 2 2>&1); rc=$?
assert_eq "$rc" 0 "sleeping restart skips the countdown and confirms readiness ($out)"
assert_contains "$out" 'REST API healthy' 'the configured API answered after process start'
assert_eq "$(<"$WORK/events")" $'wait -D\nwait -D\nsvc -wu' 'sleeping restart never posts a save or shutdown'

printf 'false false false -1\n' > "$WORK/state"
touch "$service/down" "$WORK/not-ready"
: > "$WORK/events"
out=$(timeout 8 bash "$RESTART" --startup-timeout 1 2>&1); rc=$?
assert_eq "$rc" 1 "REST readiness timeout is a failure ($out)"
assert_contains "$out" 'readiness was not confirmed' 'readiness failure is explicit'
assert_eq "$(grep -c '^svc ' "$WORK/events")" 1 'readiness timeout does not issue another start or stop'
assert_eq "$(<"$WORK/state")" 'true true true 124' 'the started game is left running'
assert_report
