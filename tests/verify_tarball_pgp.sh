#!/usr/bin/env bash
set -euo pipefail

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
RUN_DIR=$(mktemp -d /tmp/nginx-pgp-test.XXXXXX)
SERVER_PID=""

cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    rm -rf "$RUN_DIR"
}
trap cleanup EXIT

mkdir -p "$RUN_DIR/bin" "$RUN_DIR/tmp" "$RUN_DIR/www/download" "$RUN_DIR/src/nginx-1.28.0"

CANARY_FILE="$RUN_DIR/configure-ran"

# Create a tampered nginx-1.28.0.tar.gz whose ./configure creates a canary file.
cat > "$RUN_DIR/src/nginx-1.28.0/configure" <<EOF
#!/bin/sh
: > "$CANARY_FILE"
exit 42
EOF
chmod +x "$RUN_DIR/src/nginx-1.28.0/configure"
tar czf "$RUN_DIR/www/download/nginx-1.28.0.tar.gz" -C "$RUN_DIR/src" nginx-1.28.0

# Start a local loopback HTTP server on an ephemeral port.
python3 - "$RUN_DIR/www" "$RUN_DIR/port" <<'PY' &
import functools
import http.server
import socketserver
import sys

directory, port_file = sys.argv[1], sys.argv[2]
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=directory)

class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

handler = functools.partial(QuietHandler, directory=directory)
with socketserver.TCPServer(("127.0.0.1", 0), handler) as httpd:
    with open(port_file, "w") as f:
        f.write(str(httpd.server_address[1]))
    httpd.serve_forever()
PY
SERVER_PID=$!

for _ in $(seq 1 50); do
    [[ -s "$RUN_DIR/port" ]] && break
    sleep 0.1
done
PORT=$(cat "$RUN_DIR/port")
REAL_CURL=$(command -v curl)

# Shim apk as a no-op so scripts/build.sh can run outside Alpine.
cat > "$RUN_DIR/bin/apk" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$RUN_DIR/bin/apk"

# Shim curl to redirect only https://nginx.org/* to http://127.0.0.1:$PORT/*.
cat > "$RUN_DIR/bin/curl" <<EOF
#!/bin/sh
set -eu
args=""
for arg in "\$@"; do
    case "\$arg" in
        https://nginx.org/*)
            arg="http://127.0.0.1:$PORT/\${arg#https://nginx.org/}"
            ;;
    esac
    set -- "\$@" "\$arg"
    shift
done
exec "$REAL_CURL" "\$@"
EOF
chmod +x "$RUN_DIR/bin/curl"

# 1. Unsigned tampered tarball (no .asc file): must fail before ./configure runs.
rm -f "$CANARY_FILE" "$RUN_DIR/www/download/nginx-1.28.0.tar.gz.asc"
if TMPDIR="$RUN_DIR/tmp" PATH="$RUN_DIR/bin:$PATH" sh "$REPO_DIR/scripts/build.sh" "1.28.0" >/dev/null 2>&1; then
    echo "FAIL: scripts/build.sh succeeded on unsigned tarball" >&2
    exit 1
fi
test ! -f "$CANARY_FILE"
echo "PASS: unsigned tarball rejected before ./configure"

# Generate an ephemeral rogue PGP key not present in keys/nginx_signing.asc.
ROGUE_GPG="$RUN_DIR/rogue-gpg"
mkdir -p "$ROGUE_GPG"
chmod 700 "$ROGUE_GPG"
GNUPGHOME="$ROGUE_GPG" gpg --batch --passphrase '' --quick-generate-key "Rogue Signer <rogue@example.invalid>" default default never >/dev/null 2>&1
GNUPGHOME="$ROGUE_GPG" gpg --batch --yes --armor --detach-sign \
    --output "$RUN_DIR/www/download/nginx-1.28.0.tar.gz.asc" \
    "$RUN_DIR/www/download/nginx-1.28.0.tar.gz"

# 2. Tampered tarball signed by an untrusted PGP key: must fail before ./configure runs.
rm -f "$CANARY_FILE"
if TMPDIR="$RUN_DIR/tmp" PATH="$RUN_DIR/bin:$PATH" sh "$REPO_DIR/scripts/build.sh" "1.28.0" >/dev/null 2>&1; then
    echo "FAIL: scripts/build.sh succeeded on tarball signed by untrusted key" >&2
    exit 1
fi
test ! -f "$CANARY_FILE"
echo "PASS: untrusted PGP signature rejected before ./configure"

# 3. Tampered tarball with corrupted .asc signature: must fail before ./configure runs.
rm -f "$CANARY_FILE"
printf 'not a valid pgp signature\n' > "$RUN_DIR/www/download/nginx-1.28.0.tar.gz.asc"
if TMPDIR="$RUN_DIR/tmp" PATH="$RUN_DIR/bin:$PATH" sh "$REPO_DIR/scripts/build.sh" "1.28.0" >/dev/null 2>&1; then
    echo "FAIL: scripts/build.sh succeeded on corrupted signature" >&2
    exit 1
fi
test ! -f "$CANARY_FILE"
echo "PASS: corrupted PGP signature rejected before ./configure"

# 4. Valid signature matching the pinned keyring proceeds to extraction and ./configure.
rm -f "$CANARY_FILE"
GNUPGHOME="$ROGUE_GPG" gpg --batch --armor --export > "$RUN_DIR/test_signing.asc"
GNUPGHOME="$ROGUE_GPG" gpg --batch --yes --armor --detach-sign \
    --output "$RUN_DIR/www/download/nginx-1.28.0.tar.gz.asc" \
    "$RUN_DIR/www/download/nginx-1.28.0.tar.gz"
rc=0
NGINX_SIGNING_KEYS="$RUN_DIR/test_signing.asc" TMPDIR="$RUN_DIR/tmp" PATH="$RUN_DIR/bin:$PATH" \
    sh "$REPO_DIR/scripts/build.sh" "1.28.0" >/dev/null 2>&1 || rc=$?
if [[ "$rc" -ne 42 || ! -f "$CANARY_FILE" ]]; then
    echo "FAIL: valid signature did not reach ./configure (rc=$rc)" >&2
    exit 1
fi
echo "PASS: valid PGP signature verified and proceeded to ./configure"

# 5. Committed keyring imports cleanly with pinned official nginx keys.
CHECK_GPG="$RUN_DIR/check-gpg"
mkdir -p "$CHECK_GPG"
chmod 700 "$CHECK_GPG"
GNUPGHOME="$CHECK_GPG" gpg --batch --import "$REPO_DIR/keys/nginx_signing.asc" >/dev/null 2>&1
key_count=$(GNUPGHOME="$CHECK_GPG" gpg --batch --with-colons --list-keys | grep -c '^pub:')
if [[ "$key_count" -lt 1 ]]; then
    echo "FAIL: keys/nginx_signing.asc contains no importable public keys" >&2
    exit 1
fi
echo "PASS: keys/nginx_signing.asc imported $key_count public keys"
