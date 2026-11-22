#!/bin/bash
# revert-adb-key.sh — Remove the ADB key authorization added by inject-adb-key.sh.
#
# Undoes whichever method inject-adb-key.sh used:
#   - bind:   unmounts the bind over every adb_keys target and removes the
#             temporary /data/local/tmp files. The on-disk adb_keys was never
#             touched, so nothing needs restoring.
#   - append: restores /data/misc/adb/adb_keys from the .bak backup.
# Both are attempted; each is a no-op if that method was not used.
#
# Usage:
#   bash scripts/revert-adb-key.sh
#
# Environment:
#   SCOOTER_IP — head unit IP (required, e.g. 192.168.1.100)

set -euo pipefail

PROTO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SCOOTER_IP="${SCOOTER_IP:?Set SCOOTER_IP to the scooter IP address}"
SCOOTER="${SCOOTER_IP}:50005"
PROTO="wifican.proto"

ADB_KEYS="/data/misc/adb/adb_keys"
MINE="/data/local/tmp/adb_keys_mine"
BIND_TARGETS="/adbkeymoveos3_pub_prod /adb_keys /data/misc/adb/adbkeymoveos3_pub_prod /data/misc/adb/adb_keys"

grpc() {
  grpcurl -plaintext \
    -import-path "$PROTO_DIR/proto" -proto "$PROTO" \
    -d "{\"cmd_msg\": \"$1\"}" \
    "$SCOOTER" wifican.WifiCanRpc/ExecuteADBCommand
}

echo "=== Reverting ADB Key Injection ==="

echo "[1/4] Dropping any bind mounts over adb_keys..."
# Unmount each target until it is no longer a mount (a repeated inject could, in
# principle, stack binds; the inject unmounts before re-binding, so normally one
# layer). base64-encoded locally so the loop survives the daemon's whitespace
# split.
UNMOUNT_SCRIPT=$(cat <<EOF | base64 | tr -d '\n'
#!/system/bin/sh
for T in ${BIND_TARGETS}; do
    while mount | grep -q " \$T "; do
        umount "\$T" && echo "unmounted \$T" || break
    done
done
EOF
)
grpc "sh -c echo\${IFS}${UNMOUNT_SCRIPT}|base64\${IFS}-d>/data/local/tmp/unbind_key.sh"
grpc "chmod 755 /data/local/tmp/unbind_key.sh"
grpc "sh /data/local/tmp/unbind_key.sh"

echo "[2/4] Removing temporary key files..."
grpc "rm -f ${MINE} /data/local/tmp/bind_key.sh /data/local/tmp/unbind_key.sh"

echo "[3/4] Restoring the on-disk backup if the append method was used..."
# No-op when only the bind method ran (no .bak exists).
grpc "sh -c [\${IFS}-f\${IFS}${ADB_KEYS}.bak\${IFS}]&&cp\${IFS}${ADB_KEYS}.bak\${IFS}${ADB_KEYS}||true"

echo "[4/4] Restarting adbd..."
grpc "setprop ctl.restart adbd"

echo ""
echo "Verifying..."
grpc "wc -c ${ADB_KEYS}"

echo ""
echo "=== Original keys restored. ADB access from your laptop is now revoked. ==="
echo "(A reboot also clears a bind mount on its own.)"
