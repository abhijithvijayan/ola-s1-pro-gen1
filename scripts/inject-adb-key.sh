#!/bin/bash
# inject-adb-key.sh — Authorize your local ADB public key on the scooter.
#
# For Ola electric vehicles whose head unit exposes the wifican gRPC daemon
# (the S1 family and later). The bind targets below cover the known firmware
# variants (MoveOS 3 through 5); add paths there for a build that uses another.
#
# This enables `adb connect <scooter-ip>:5555` for interactive shell, fast file
# transfer, scrcpy screen mirroring, and logcat.
#
# Two methods, tried in this order (override with ADB_KEY_METHOD=bind|append|auto):
#
#   bind   (primary, non-destructive) — Writes a copy of the scooter's own
#          adb_keys plus your key to /data/local/tmp/adb_keys_mine, then
#          `mount --bind`s that file over the real adb_keys locations. The real
#          /data/misc/adb/adb_keys on disk is never modified; a reboot (or
#          revert-adb-key.sh) drops the bind mount and the scooter is back to
#          stock with nothing to restore. Needs the gRPC daemon to run as root
#          in the global mount namespace (true on the Ola head units tested).
#
#   append (fallback) — The older method: back up /data/misc/adb/adb_keys and
#          append your key to it on disk. Used automatically when the bind mount
#          cannot be confirmed in `mount` output. Reverted from the .bak backup.
#
# What both methods then do:
#   - Set persist/service.adb.tcp.port=5555 so adbd listens on TCP
#   - Restart adbd with `ctl.restart` (not stop/start, which leaves it in USB
#     mode) and wait for it to listen on 5555
#
# The ${IFS} trick: the gRPC daemon splits arguments on whitespace. Replacing
# spaces with the literal text ${IFS} keeps the whole sh -c command as one token
# through the split; sh on the device then expands ${IFS} back to spaces. It
# must reach the device unexpanded, hence the \${IFS} escapes below: expanded
# locally it is space+tab+newline, which is not valid inside a JSON string and
# grpcurl refuses it. File bodies are base64-encoded locally (no whitespace) and
# decoded on the device, which sidesteps the split entirely.
#
# Usage:
#   bash scripts/inject-adb-key.sh
#
# Environment:
#   SCOOTER_IP      — head unit IP (required, e.g. 192.168.1.100)
#   ADB_KEY_METHOD  — bind | append | auto (default: auto = bind, then append)
#
# Note: ADB key does NOT survive reboot. The scooter overwrites (append) or
# re-exposes (bind) the stock adb_keys at every boot. Re-run this script after
# each reboot (gRPC root is always available).
#
# After running:
#   adb connect <scooter-ip>:5555

set -euo pipefail

PROTO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCOOTER_IP="${SCOOTER_IP:?Set SCOOTER_IP to the scooter IP address}"
SCOOTER="${SCOOTER_IP}:50005"
PROTO="wifican.proto"
METHOD="${ADB_KEY_METHOD:-auto}"

# The real authorized-keys file, and the candidate mount targets the bind method
# masks. The scooter re-exposes one or more of these at boot; binding over all of
# them that exist covers every firmware variant (the moveos3 path included).
ADB_KEYS="/data/misc/adb/adb_keys"
MINE="/data/local/tmp/adb_keys_mine"
BIND_TARGETS="/adbkeymoveos3_pub_prod /adb_keys /data/misc/adb/adbkeymoveos3_pub_prod /data/misc/adb/adb_keys"

grpc() {
  grpcurl -plaintext \
    -import-path "$PROTO_DIR/proto" -proto "$PROTO" \
    -d "{\"cmd_msg\": \"$1\"}" \
    "$SCOOTER" wifican.WifiCanRpc/ExecuteADBCommand
}

# The command's stdout (ExecuteADBCommand returns it in statusMsg), for reading
# device state. The command is sent verbatim; a pipeline must be written as
# `sh -c ...` with ${IFS} in place of spaces, since the daemon splits the
# message on whitespace (see the ${IFS} note above).
grpc_out() {
  grpcurl -plaintext \
    -import-path "$PROTO_DIR/proto" -proto "$PROTO" \
    -d "{\"cmd_msg\": \"$1\"}" \
    "$SCOOTER" wifican.WifiCanRpc/ExecuteADBCommand 2>/dev/null \
    | sed -n 's/.*"statusMsg": "\(.*\)"/\1/p'
}

if [ ! -f ~/.android/adbkey.pub ]; then
  echo "Error: ~/.android/adbkey.pub not found."
  echo "Run 'adb start-server' first to generate your ADB keypair."
  exit 1
fi

echo "=== ADB Key Injection for Ola electric vehicles ==="
echo "Target: $SCOOTER"
echo "Method: $METHOD"
echo ""

ENCODED=$(base64 < ~/.android/adbkey.pub | tr -d '\n')
# A grep-safe marker from the pubkey body — alphanumerics only, so no `+` or `/`
# to escape through the shell and through grep.
MARKER=$(awk '{print $2}' ~/.android/adbkey.pub | tr -d '+/=' | cut -c20-39)
echo "Key: ${#ENCODED} chars encoded, marker ${MARKER:0:12}…"
echo ""

# --- primary method: bind mount (non-destructive) -------------------------
# Returns 0 if a bind over at least one real adb_keys path is visible in `mount`
# afterwards, 1 otherwise (so the caller can fall back to the append method).
# Does not touch the on-disk adb_keys.
try_bind() {
  echo "[bind] Building $MINE from the scooter's own keys plus yours..."
  # Seed adb_keys_mine with the current stock keys (if any) so anything that
  # relies on them keeps working while the bind is in place, then append ours
  # once. The `>` creates MINE even when the source is missing (cat then just
  # writes nothing); the `echo` adds a newline separator before our key. No
  # `2>/dev/null` here: with the ${IFS} join a literal `2>` is tokenised into
  # the preceding word and becomes a `cat` argument instead of a redirect.
  grpc "sh -c cat\${IFS}${ADB_KEYS}\${IFS}>${MINE};echo>>${MINE}"
  grpc "sh -c grep\${IFS}-q\${IFS}${MARKER}\${IFS}${MINE}||echo\${IFS}${ENCODED}|base64\${IFS}-d>>${MINE}"
  grpc "chmod 644 ${MINE}"

  echo "[bind] Writing and running the bind-mount script..."
  # The loop, base64-encoded locally so its newlines and spaces survive the
  # daemon's whitespace split. For each existing target: drop a prior bind, then
  # bind adb_keys_mine over it.
  local script
  script=$(cat <<EOF | base64 | tr -d '\n'
#!/system/bin/sh
for T in ${BIND_TARGETS}; do
    [ -f "\$T" ] || continue
    mount | grep -q " \$T " && umount "\$T"
    mount --bind ${MINE} "\$T" && echo "bound \$T"
done
EOF
)
  grpc "sh -c echo\${IFS}${script}|base64\${IFS}-d>/data/local/tmp/bind_key.sh"
  grpc "chmod 755 /data/local/tmp/bind_key.sh"
  grpc "sh /data/local/tmp/bind_key.sh"

  # Confirm the bind is present in the daemon's mount table. A stock adb_keys is
  # a plain file, never a mount, so any adb_keys line in `mount` is our bind.
  case "$(grpc_out 'sh -c mount|grep${IFS}-c${IFS}adb_keys')" in
    *[1-9]*) echo "[bind] Bind mount confirmed."; return 0 ;;
    *)       echo "[bind] Bind mount not visible in mount table."; return 1 ;;
  esac
}

# --- fallback method: append on disk --------------------------------------
do_append() {
  echo "[append] Backing up existing adb_keys (only if no .bak yet)..."
  # Idempotent — a repeat run without a reboot must not overwrite .bak with a
  # file that already contains our key, or revert-adb-key.sh will no longer
  # restore stock.
  grpc "sh -c [\${IFS}-f\${IFS}${ADB_KEYS}.bak\${IFS}]||cp\${IFS}${ADB_KEYS}\${IFS}${ADB_KEYS}.bak"

  echo "[append] Adding newline separator..."
  grpc "sh -c echo>>${ADB_KEYS}"

  echo "[append] Appending key (only if not already present)..."
  grpc "sh -c grep\${IFS}-q\${IFS}${MARKER}\${IFS}${ADB_KEYS}||echo\${IFS}${ENCODED}|base64\${IFS}-d>>${ADB_KEYS}"
}

# --- choose a method ------------------------------------------------------
case "$METHOD" in
  bind)
    try_bind || { echo "Error: bind method failed and ADB_KEY_METHOD=bind forbids fallback."; exit 1; }
    ;;
  append)
    do_append
    ;;
  auto)
    if ! try_bind; then
      echo ""
      echo "Bind mount unavailable — falling back to the append method."
      do_append
    fi
    ;;
  *)
    echo "Error: ADB_KEY_METHOD must be bind, append, or auto (got '$METHOD')."
    exit 1
    ;;
esac

echo ""
echo "[tcp] Enabling TCP mode on adbd..."
# Both: service.* is the live lever adbd reads at (re)start, persist.* keeps it
# across a reboot.
grpc "setprop persist.adb.tcp.port 5555"
grpc "setprop service.adb.tcp.port 5555"

echo "[tcp] Restarting adbd on the TCP port..."
# `stop adbd; start adbd` leaves adbd running in USB mode on this build — it
# comes back without binding TCP, so `adb connect :5555` is refused though the
# port property is set and the firewall accepts 5555. `ctl.restart` forces init
# to re-exec adbd, which then reads service.adb.tcp.port and listens on TCP.
grpc "setprop ctl.restart adbd"

echo ""
echo "Waiting for adbd to listen on 5555..."
listening=""
for _ in 1 2 3 4 5 6 7 8; do
  sleep 1
  # Grep on the device (statusMsg comes back as one escaped-newline line, so
  # host-side line matching does not work): count LISTEN sockets (state 0A) on
  # local port 15B3 (5555), IPv4 or IPv6. A non-zero count means bound. ${IFS}
  # is literal here (single quotes) and is expanded on the device.
  case "$(grpc_out 'sh -c cat${IFS}/proc/net/tcp${IFS}/proc/net/tcp6|grep${IFS}-c${IFS}-iE${IFS}:15B3.*0A')" in
    *[1-9]*) listening="yes"; break ;;
  esac
done

echo ""
if [ -n "$listening" ]; then
  echo "=== Done: adbd is listening on 5555 ==="
else
  echo "=== Done, but adbd is NOT listening on 5555 yet ==="
  echo "Re-run this script, or restart adbd again:"
  echo "  grpcurl ... -d '{\"cmd_msg\":\"setprop ctl.restart adbd\"}' ${SCOOTER} wifican.WifiCanRpc/ExecuteADBCommand"
  echo "If it still refuses, the build may gate Wi-Fi ADB; use USB-C ADB"
  echo "(docs/opening-sealed-scooter.md, scootermode-and-recovery.md)."
fi
echo ""
echo "Connect with:  adb connect ${SCOOTER_IP}:5555"
echo "Verify with:   adb -s ${SCOOTER_IP}:5555 shell id"
echo ""
echo "To revert:     bash scripts/revert-adb-key.sh"
