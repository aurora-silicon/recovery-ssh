#!/bin/sh
# Controller-side checks that run on macOS or Linux without a macOS build:
# the Recovery shell relay is private to the controller user, and Recovery
# runs only the installer whose digest the printed command carries.
#
# Needs ssh-keygen, uuidgen, curl, python3, a libarchive tar (macOS tar, or
# bsdtar on Linux) and an nc that supports -U (set RECOVERY_SSH_NC otherwise).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/rs-trust.XXXXXX")
RELAY_RUN_PID=
CONNECT_PID=
HTTP_PID=
LEGACY_PID=
DEFAULT_LEGACY_PID=

cleanup()
{
    for pid in $CONNECT_PID $RELAY_RUN_PID $HTTP_PID $LEGACY_PID $DEFAULT_LEGACY_PID; do
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    rm -f /tmp/recovery-ssh-install
    rm -rf "$TEMP_ROOT"
}
trap cleanup EXIT HUP INT TERM

fail()
{
    echo "FAIL: $*" >&2
    exit 1
}

NC=${RECOVERY_SSH_NC:-$(command -v nc || true)}
[ -x "$NC" ] || fail "an nc that supports -U is required (set RECOVERY_SSH_NC)"

# A copy of the project with a stand-in PTY helper: it is only bundled here.
PROJECT="$TEMP_ROOT/project"
mkdir -p "$PROJECT/dist"
cp -R "$ROOT/recovery-ssh" "$ROOT/templates" "$ROOT/src" "$PROJECT/"
printf '#!/bin/sh\nexec /bin/sh -i\n' > "$PROJECT/dist/ptywrap"
chmod 755 "$PROJECT/dist/ptywrap"

STATE_BASE="$TEMP_ROOT/s"
printf '127.0.0.1 ssh-ed25519 TEST_HOST_KEY\n' > "$TEMP_ROOT/known_hosts"
touch "$TEMP_ROOT/authorized_keys"

rs()
{
    RECOVERY_SSH_HOME="$STATE_BASE" \
    RECOVERY_SSH_AUTHORIZED_KEYS="$TEMP_ROOT/authorized_keys" \
    RECOVERY_SSH_NC="$NC" \
    RECOVERY_SSH_HTTPD="$PROJECT/src/httpd.py" \
        "$PROJECT/recovery-ssh" "$@"
}

echo "Checking the relay is a private socket, not a TCP port..."
rs setup --name trust --host 127.0.0.1 --user "$(id -un)" \
    --http-port 24601 --host-key-file "$TEMP_ROOT/known_hosts" \
    > "$TEMP_ROOT/setup.out"
STATE="$STATE_BASE/computers/trust"
grep -q "command=\"'$STATE/relay'\"" "$TEMP_ROOT/authorized_keys" ||
    fail "forced command is not the profile's relay script"
grep -q '127.0.0.1' "$STATE/relay" && fail "relay script still uses a TCP port"
grep -q -- "-lU '$STATE/relay.sock'" "$STATE/relay" ||
    fail "relay script does not listen on the profile socket"
mode=$(ls -ld "$STATE" | cut -c1-10)
[ "$mode" = drwx------ ] || fail "profile directory is $mode, not drwx------"

echo "Checking the controller user attaches through the socket..."
mkfifo "$TEMP_ROOT/channel"
# The Recovery side of the forced command: what Recovery's shell sends.
{ printf 'RELAY_SHELL_OK\n'; sleep 5; } > "$TEMP_ROOT/channel" &
RELAY_RUN_PID=$!
sh "$STATE/relay" < "$TEMP_ROOT/channel" > "$TEMP_ROOT/relay.out" &
RELAY_SH_PID=$!
for _ in 1 2 3 4 5; do
    [ -S "$STATE/relay.sock" ] && break
    sleep 1
done
rs status --name trust > "$TEMP_ROOT/status.out"
grep -q 'Recovery shell:    waiting' "$TEMP_ROOT/status.out" ||
    fail "status does not see the waiting relay"
rs list > "$TEMP_ROOT/list.out"
grep -q '^trust .*waiting$' "$TEMP_ROOT/list.out" ||
    fail "list does not see the waiting relay"
rs connect --name trust > "$TEMP_ROOT/connect.out" 2>&1 &
CONNECT_PID=$!
for _ in 1 2 3 4 5 6; do
    grep -q RELAY_SHELL_OK "$TEMP_ROOT/connect.out" && break
    sleep 1
done
grep -q RELAY_SHELL_OK "$TEMP_ROOT/connect.out" ||
    fail "controller did not attach to the relay"
kill "$CONNECT_PID" 2>/dev/null || true
wait "$CONNECT_PID" 2>/dev/null || true
CONNECT_PID=
kill "$RELAY_SH_PID" "$RELAY_RUN_PID" 2>/dev/null || true
wait "$RELAY_SH_PID" 2>/dev/null || true
wait "$RELAY_RUN_PID" 2>/dev/null || true
RELAY_RUN_PID=

if [ "$(id -u)" -eq 0 ] && command -v setpriv >/dev/null 2>&1; then
    echo "Checking another user cannot reach the relay..."
    sh "$STATE/relay" < /dev/null > /dev/null 2>&1 &
    RELAY_RUN_PID=$!
    sleep 1
    if setpriv --reuid=65534 --regid=65534 --clear-groups \
        "$NC" -U "$STATE/relay.sock" < /dev/null > /dev/null 2>&1; then
        fail "another user connected to the relay"
    fi
    kill "$RELAY_RUN_PID" 2>/dev/null || true
    wait "$RELAY_RUN_PID" 2>/dev/null || true
    RELAY_RUN_PID=
else
    echo "Skipping the cross-user check (needs root and setpriv)."
fi

echo "Checking Recovery runs only the installer the command names..."
command_line=$(sed -n "s/^  curl /curl /p" "$TEMP_ROOT/setup.out")
[ -n "$command_line" ] || fail "setup printed no Recovery command"
case "$command_line" in
    *"sha256digest="*) ;;
    *) fail "the Recovery command carries no digest" ;;
esac
TOKEN=$(sed -n "s/^TOKEN='\([^']*\)'$/\1/p" "$STATE/config")

# Recovery's tar is libarchive; on Linux use bsdtar under that name.
SHIM="$TEMP_ROOT/shim"
mkdir -p "$SHIM"
if tar --version 2>/dev/null | grep -q libarchive; then
    :
elif command -v bsdtar >/dev/null 2>&1; then
    ln -s "$(command -v bsdtar)" "$SHIM/tar"
else
    fail "a libarchive tar is required"
fi

serve()
{
    python3 "$PROJECT/src/httpd.py" 127.0.0.1 24601 "/$TOKEN" "$1" \
        > "$TEMP_ROOT/http.log" 2>&1 &
    HTTP_PID=$!
    for _ in 1 2 3 4 5; do
        curl -fsS -o /dev/null "http://127.0.0.1:24601/$TOKEN" 2>/dev/null && return
        sleep 1
    done
    fail "test installer server did not start"
}

stop_serving()
{
    kill "$HTTP_PID" 2>/dev/null || true
    wait "$HTTP_PID" 2>/dev/null || true
    HTTP_PID=
}

recovery_run()
{
    rm -f /tmp/recovery-ssh-install
    PATH="$SHIM:$PATH" RECOVERY_SSH_VOLUME="$1" RECOVERY_SSH_INSTALL_ONLY=1 \
        sh -c "$command_line" > "$TEMP_ROOT/recovery.out" 2>&1
}

# The installer the controller made: verified and run.
mkdir "$TEMP_ROOT/data"
serve "$STATE/install.sh"
recovery_run "$TEMP_ROOT/data" || fail "the genuine installer was not run"
stop_serving
[ -x "$TEMP_ROOT/data/recovery-ssh" ] || fail "the genuine installer did not install"

# A substitute with a consistent embedded size and checksum: not run.
marker="$TEMP_ROOT/substitute-ran"
{
    head -n 1 "$STATE/install.sh"
    printf 'touch "%s"\n' "$marker"
    tail -n +2 "$STATE/install.sh"
} > "$TEMP_ROOT/substitute.sh"
mkdir "$TEMP_ROOT/data2"
RECOVERY_SSH_VOLUME="$TEMP_ROOT/data2" RECOVERY_SSH_INSTALL_ONLY=1 \
    sh "$TEMP_ROOT/substitute.sh" > /dev/null 2>&1 ||
    fail "the substitute is not internally consistent"
rm -f "$marker"
rm -rf "$TEMP_ROOT/data2"
mkdir "$TEMP_ROOT/data2"
serve "$TEMP_ROOT/substitute.sh"
if recovery_run "$TEMP_ROOT/data2"; then
    fail "the Recovery command accepted a substituted installer"
fi
stop_serving
[ ! -e "$marker" ] || fail "the substituted installer ran"
[ ! -e "$TEMP_ROOT/data2/recovery-ssh" ] || fail "the substituted installer installed"

echo "Checking no unauthenticated short bootstrap is served..."
rs serve --name trust > "$TEMP_ROOT/serve.out" 2>&1 &
HTTP_PID=$!
for _ in 1 2 3 4 5 6 7 8; do
    curl -fsS -o /dev/null "http://127.0.0.1:24601/$TOKEN" 2>/dev/null && break
    sleep 1
done
curl -fsS -o /dev/null "http://127.0.0.1:24601/$TOKEN" ||
    fail "serve does not serve the installer"
status=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:24601/r")
[ "$status" = 404 ] || fail "serve answers /r with $status"
stop_serving

echo "Checking an already-waiting legacy TCP relay is detected with restart instructions..."
LEGACY_PORT=24609
LEGACY_STATE="$STATE_BASE/computers/legacy"
mkdir -p "$LEGACY_STATE"
chmod 700 "$LEGACY_STATE"
ssh-keygen -q -t ed25519 -N '' -C "recovery-ssh-controller:legacy" -f "$LEGACY_STATE/id_ed25519"
LEGACY_PUB=$(awk '{print $1 " " $2; exit}' "$LEGACY_STATE/id_ed25519.pub")
cat > "$LEGACY_STATE/config" <<EOF
TRANSPORT='lan'
USB_INTERFACE=''
LAN_HOST='127.0.0.1'
USB_HOST=''
CONTROLLER_HOST='127.0.0.1'
CONTROLLER_USER='$(id -un)'
LISTEN_PORT='$LEGACY_PORT'
HTTP_PORT='24602'
TOKEN='legacytesttoken'
EOF
printf 'restrict,command="%s -l 127.0.0.1 %s" %s recovery-ssh-controller:legacy\n' \
    "$NC" "$LEGACY_PORT" "$LEGACY_PUB" >> "$TEMP_ROOT/authorized_keys"
python3 - "$LEGACY_PORT" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(1)
time.sleep(30)
PY
LEGACY_PID=$!
for _ in 1 2 3 4 5; do
    lsof -nP -a -iTCP:"$LEGACY_PORT" -sTCP:LISTEN >/dev/null 2>&1 && break
    sleep 1
done
lsof -nP -a -iTCP:"$LEGACY_PORT" -sTCP:LISTEN >/dev/null 2>&1 ||
    fail "legacy TCP listener fixture did not start"

rs status --name legacy > "$TEMP_ROOT/legacy-status.out"
grep -q "legacy TCP relay on 127.0.0.1:$LEGACY_PORT" "$TEMP_ROOT/legacy-status.out" ||
    fail "status did not report the waiting legacy TCP relay"
rs list > "$TEMP_ROOT/legacy-list.out"
grep -q '^legacy .*legacy-tcp$' "$TEMP_ROOT/legacy-list.out" ||
    fail "list did not report the waiting legacy TCP relay"

# Regression: list must scope legacy authorized_keys lookup to each row's
# MARKER, so an active legacy listener on default does not mark an unrelated
# offline socket-relay profile as legacy-tcp, while a non-default legacy
# profile whose config omits LISTEN_PORT is still reported as legacy-tcp.
DEFAULT_LEGACY_PORT=$(python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)
DEFAULT_STATE="$STATE_BASE/computers/default"
MODERN_STATE="$STATE_BASE/computers/modern-offline"
mkdir -p "$DEFAULT_STATE" "$MODERN_STATE"
cat > "$DEFAULT_STATE/config" <<EOF
TRANSPORT='lan'
USB_INTERFACE=''
LAN_HOST='127.0.0.1'
USB_HOST=''
CONTROLLER_HOST='127.0.0.1'
CONTROLLER_USER='$(id -un)'
HTTP_PORT='24603'
TOKEN='defaultlegacytoken'
EOF
cat > "$MODERN_STATE/config" <<EOF
TRANSPORT='lan'
USB_INTERFACE=''
LAN_HOST='127.0.0.1'
USB_HOST=''
CONTROLLER_HOST='127.0.0.1'
CONTROLLER_USER='$(id -un)'
HTTP_PORT='24604'
TOKEN='modernofflinetoken'
EOF
printf 'restrict,command="%s -l 127.0.0.1 %s" %s recovery-ssh-controller:default\n' \
    "$NC" "$DEFAULT_LEGACY_PORT" "$LEGACY_PUB" >> "$TEMP_ROOT/authorized_keys"
grep -v '^LISTEN_PORT=' "$LEGACY_STATE/config" > "$TEMP_ROOT/legacy-config.tmp"
mv "$TEMP_ROOT/legacy-config.tmp" "$LEGACY_STATE/config"
python3 - "$DEFAULT_LEGACY_PORT" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(1)
time.sleep(30)
PY
DEFAULT_LEGACY_PID=$!
for _ in 1 2 3 4 5; do
    lsof -nP -a -iTCP:"$DEFAULT_LEGACY_PORT" -sTCP:LISTEN >/dev/null 2>&1 && break
    sleep 1
done
lsof -nP -a -iTCP:"$DEFAULT_LEGACY_PORT" -sTCP:LISTEN >/dev/null 2>&1 ||
    fail "default legacy TCP listener fixture did not start"

rs list > "$TEMP_ROOT/list-isolation.out"
grep -q '^default .*legacy-tcp$' "$TEMP_ROOT/list-isolation.out" ||
    fail "list did not report default legacy TCP relay"
grep -q '^legacy .*legacy-tcp$' "$TEMP_ROOT/list-isolation.out" ||
    fail "list did not report non-default legacy TCP relay without LISTEN_PORT in config"
grep -q '^modern-offline .*offline$' "$TEMP_ROOT/list-isolation.out" ||
    fail "list misreported offline socket-relay profile when default has a legacy TCP relay"

kill "$DEFAULT_LEGACY_PID" 2>/dev/null || true
wait "$DEFAULT_LEGACY_PID" 2>/dev/null || true
DEFAULT_LEGACY_PID=
rm -rf "${DEFAULT_STATE:?}" "${MODERN_STATE:?}"
grep -v 'recovery-ssh-controller:default$' "$TEMP_ROOT/authorized_keys" > "$TEMP_ROOT/authorized_keys.tmp"
mv "$TEMP_ROOT/authorized_keys.tmp" "$TEMP_ROOT/authorized_keys"
printf "LISTEN_PORT='%s'\n" "$LEGACY_PORT" >> "$LEGACY_STATE/config"

if rs connect --name legacy > "$TEMP_ROOT/legacy-connect.out" 2>&1; then
    fail "connect succeeded while a legacy TCP relay was still waiting"
fi
grep -q "127.0.0.1:$LEGACY_PORT" "$TEMP_ROOT/legacy-connect.out" ||
    fail "connect error did not name the legacy TCP listener"
grep -q "sh /Volumes/Data/recovery-ssh" "$TEMP_ROOT/legacy-connect.out" ||
    fail "connect error did not include restart instructions"
grep -q "command=\"'$LEGACY_STATE/relay'\"" "$TEMP_ROOT/authorized_keys" ||
    fail "connect did not rewrite authorized_keys to the socket relay"

if rs update --name legacy > "$TEMP_ROOT/legacy-update.out" 2>&1; then
    fail "update succeeded while a legacy TCP relay was still waiting"
fi
grep -q "127.0.0.1:$LEGACY_PORT" "$TEMP_ROOT/legacy-update.out" ||
    fail "update error did not name the legacy TCP listener"

kill "$LEGACY_PID" 2>/dev/null || true
wait "$LEGACY_PID" 2>/dev/null || true
LEGACY_PID=
mkfifo "$TEMP_ROOT/legacy-channel"
{ printf 'LEGACY_MIGRATED_OK\n'; sleep 5; } > "$TEMP_ROOT/legacy-channel" &
RELAY_RUN_PID=$!
sh "$LEGACY_STATE/relay" < "$TEMP_ROOT/legacy-channel" > "$TEMP_ROOT/legacy-relay.out" &
RELAY_SH_PID=$!
for _ in 1 2 3 4 5; do
    [ -S "$LEGACY_STATE/relay.sock" ] && break
    sleep 1
done
rs connect --name legacy > "$TEMP_ROOT/legacy-reconnected.out" 2>&1 &
CONNECT_PID=$!
for _ in 1 2 3 4 5 6; do
    grep -q LEGACY_MIGRATED_OK "$TEMP_ROOT/legacy-reconnected.out" && break
    sleep 1
done
grep -q LEGACY_MIGRATED_OK "$TEMP_ROOT/legacy-reconnected.out" ||
    fail "controller did not attach after legacy relay restarted on socket"
kill "$CONNECT_PID" "$RELAY_SH_PID" "$RELAY_RUN_PID" 2>/dev/null || true
wait "$CONNECT_PID" "$RELAY_SH_PID" "$RELAY_RUN_PID" 2>/dev/null || true
CONNECT_PID=
RELAY_RUN_PID=

echo "All relay and bootstrap trust tests passed."
