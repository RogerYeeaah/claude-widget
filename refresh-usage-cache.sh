#!/bin/bash
# Refresh ~/.claude/usage-cache.json if stale (> 10 min)
# Called by Claude Code Stop hook; uses OAuth token + minimal haiku call
#
# Two constraints worth knowing before editing:
#
# 1. The HTTP request must stay in curl. A python.org python3 earlier on PATH may ship
#    without a configured CA bundle, in which case urllib dies with
#    CERTIFICATE_VERIFY_FAILED. The python3 steps below only parse text, never network.
#
# 2. /v1/messages is the only endpoint that works here. /v1/messages/count_tokens is free
#    but returns no anthropic-ratelimit-unified-* headers at all (verified 2026-07-28), so
#    it cannot replace the real call. The cost of this request is one haiku token, well
#    below the rounding error of the utilization figure it reads back.
#
# This runs on every Stop, so it uses exactly two python3 invocations (parse in, parse out)
# rather than one per value — process startup was the bulk of the non-network time.

CACHE="$HOME/.claude/usage-cache.json"

# --force skips the 10-minute freshness check. The app's "refresh now" button passes it,
# because otherwise a manual refresh would silently no-op most of the time. The lock below
# still applies, so a manual refresh during a hook run is skipped rather than racing it.
FORCE=0
[ "$1" = "--force" ] && FORCE=1

# Prevent concurrent Stop hooks (multiple Claude Code sessions ending at once) from racing
# on the same cache file — mkdir is atomic; if another run already holds the lock, skip.
LOCK="$HOME/.claude/.refresh-usage.lock.d"
mkdir "$LOCK" 2>/dev/null || exit 0
TMPFILE=""
trap 'rmdir "$LOCK" 2>/dev/null; [ -n "$TMPFILE" ] && rm -f "$TMPFILE"' EXIT

# Get OAuth credentials from Keychain
CREDS=$(security find-generic-password -s "Claude Code-credentials" -w 2>/dev/null)
[ -z "$CREDS" ] && exit 0

# One pass for cache freshness, token extraction and expiry check. Prints the access token,
# or nothing at all if this run should be skipped. Credentials come in on stdin so they
# never appear in argv or the environment.
TOKEN=$(printf '%s' "$CREDS" | CACHE="$CACHE" FORCE="$FORCE" python3 -c '
import json, os, sys, time

now_ms = int(time.time() * 1000)

# Skip if the cache is still fresh (< 600 s old), unless --force was passed
if os.environ.get("FORCE") != "1":
    try:
        with open(os.environ["CACHE"]) as f:
            if now_ms - json.load(f).get("fetchedAt", 0) < 600_000:
                sys.exit(0)
    except (OSError, ValueError):
        pass  # missing or corrupt cache — treat as stale and refresh

try:
    oauth = json.load(sys.stdin)["claudeAiOauth"]
except (ValueError, KeyError):
    sys.exit(0)

expires_at = oauth.get("expiresAt", 0)
if expires_at and now_ms > expires_at:
    with open(os.path.expanduser("~/.claude/widget-hook-status.json"), "w") as f:
        json.dump({"tokenExpired": True, "expiresAt": expires_at, "fetchedAt": now_ms}, f)
    sys.exit(0)

print(oauth.get("accessToken", ""))
' 2>/dev/null)
[ -z "$TOKEN" ] && exit 0

# Minimal API call — the body is discarded, only the response headers matter
TMPFILE=$(mktemp)
# Pass the token via a header file (process substitution) so it never appears in
# curl's argv — otherwise any local user running `ps aux` could read the OAuth token.
curl -s -D "$TMPFILE" -o /dev/null \
    -X POST "https://api.anthropic.com/v1/messages" \
    -H @<(printf 'Authorization: Bearer %s' "$TOKEN") \
    -H "anthropic-version: 2023-06-01" \
    -H "Content-Type: application/json" \
    -d '{"model":"claude-haiku-4-5-20251001","max_tokens":1,"messages":[{"role":"user","content":"hi"}]}' \
    2>/dev/null

# Parse headers and write cache (TMPFILE is removed by the EXIT trap)
HEADERS="$TMPFILE" python3 -c '
import json, os, re, sys, tempfile, time

with open(os.environ["HEADERS"]) as f:
    headers = f.read()

def get_header(name):
    # Anchored to line start so one header name cannot match inside another
    m = re.search(rf"^{re.escape(name)}:\s*(.+)$", headers, re.IGNORECASE | re.MULTILINE)
    return m.group(1).strip() if m else None

five_util   = get_header("anthropic-ratelimit-unified-5h-utilization")
five_reset  = get_header("anthropic-ratelimit-unified-5h-reset")
seven_util  = get_header("anthropic-ratelimit-unified-7d-utilization")
seven_reset = get_header("anthropic-ratelimit-unified-7d-reset")

if not five_util or not five_reset:
    sys.exit(0)

rate_limits = {
    "five_hour": {
        "used_percentage": round(float(five_util) * 100),
        "resets_at": int(five_reset),
    }
}
# The 7d headers always accompany the 5h ones, but a missing pair must not take the
# whole refresh down with a TypeError — publish what we have.
if seven_util and seven_reset:
    rate_limits["seven_day"] = {
        "used_percentage": round(float(seven_util) * 100),
        "resets_at": int(seven_reset),
    }

cache = {"fetchedAt": int(time.time() * 1000), "rate_limits": rate_limits}

# Atomic write: write a temp file in the same dir then rename, so the Swift file-watcher
# never reads a half-written file and concurrent writers cannot interleave.
path = os.path.expanduser("~/.claude/usage-cache.json")
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
with os.fdopen(fd, "w") as f:
    json.dump(cache, f)
os.replace(tmp, path)
'
