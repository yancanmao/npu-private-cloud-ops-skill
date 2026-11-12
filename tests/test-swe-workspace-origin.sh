#!/usr/bin/env bash
set -euo pipefail

repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
test_dir=$(mktemp -d)
trap 'rm "$test_dir/coder" "$test_dir/calls"; rmdir "$test_dir"' EXIT
export PATH="$test_dir:$PATH"
export CODER_TEST_CALLS="$test_dir/calls"
unset CODER CODER_AGENT_TOKEN CODER_AGENT_URL CODER_WORKSPACE_ID CODER_WORKSPACE_NAME
: >"$CODER_TEST_CALLS"

cat >"$test_dir/coder" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CODER_TEST_CALLS"
if [[ $3 == whoami && ${CODER_TEST_DENY_LOGIN:-0} == 1 ]]; then
    exit 1
fi
FAKE
chmod +x "$test_dir/coder"

for marker in CODER CODER_AGENT_TOKEN CODER_AGENT_URL CODER_WORKSPACE_ID CODER_WORKSPACE_NAME; do
    status=0
    env "$marker=" "$repo/scripts/run-swe-bench-pro.sh" /test researcher-swe-test test-node "$test_dir/forbidden" || status=$?
    test "$status" -eq 64
    test ! -e "$test_dir/forbidden"
done
test ! -s "$CODER_TEST_CALLS"

if CODER_TEST_DENY_LOGIN=1 "$repo/scripts/create-swe-workspace.sh" /test researcher-swe-test; then
    echo "Creation continued after authentication failed" >&2
    exit 1
fi
test "$(cat "$CODER_TEST_CALLS")" = '--global-config /test whoami'

: >"$CODER_TEST_CALLS"
"$repo/scripts/create-swe-workspace.sh" /test researcher-swe-test --template swe-bench-pro-cpu
expected=$(printf '%s\n' '--global-config /test whoami' '--global-config /test create researcher-swe-test --template swe-bench-pro-cpu')
test "$(cat "$CODER_TEST_CALLS")" = "$expected"
echo 'PASS workspace origin and authentication checks'
