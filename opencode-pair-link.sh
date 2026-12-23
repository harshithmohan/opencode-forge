#!/bin/sh
# opencode-pair-link [base-url] — print a fresh one-time pairing link for the
# running opencode server.
#
# The `opencode pair` CLI can't discover a remote/headless `serve` instance: it
# issues each code against its own ephemeral instance instead of the listening
# one, so the printed link never redeems. This helper creates the code through
# the authenticated API on localhost:4096 and prints the link to open.
#
#   opencode-pair-link                              # local link (http://localhost:4096/...)
#   opencode-pair-link https://your-proxy.example   # link via your reverse proxy
#
# Requires OPENCODE_PASSWORD in the environment (set on the serve container).
set -u

BASE="${1:-http://localhost:4096}"

if [ -z "${OPENCODE_PASSWORD:-}" ]; then
    echo "opencode-pair-link: OPENCODE_PASSWORD is not set" >&2
    exit 1
fi

# Pass credentials via stdin config (-K -) so the password never appears in
# curl's argv (/proc/*/cmdline).
ESCAPED_PW=$(printf '%s' "$OPENCODE_PASSWORD" | sed 's/[\\"]/\\&/g')
CODE=$(printf 'user = "opencode:%s"\n' "$ESCAPED_PW" \
    | curl -sf --connect-timeout 5 --max-time 10 -K - -X POST \
        "http://localhost:4096/api/pair" 2>/dev/null \
    | jq -r '.code // empty' 2>/dev/null)

if [ -z "${CODE:-}" ]; then
    echo "opencode-pair-link: could not create a pairing code (is the server running? is the password correct?)" >&2
    exit 1
fi

echo "${BASE%/}/auth/connect/${CODE}"