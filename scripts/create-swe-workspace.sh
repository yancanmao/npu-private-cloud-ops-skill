#!/usr/bin/env bash
# Workspace creation belongs to the external Coder session.
set -euo pipefail

if [[ -n "${CODER+x}${CODER_AGENT_TOKEN+x}${CODER_AGENT_URL+x}${CODER_WORKSPACE_ID+x}${CODER_WORKSPACE_NAME+x}" ]] ||
    { [[ -r /proc/1/environ ]] && grep -zq '^CODER_AGENT_TOKEN=' /proc/1/environ 2>/dev/null; }; then
    echo "Refusing workspace creation inside a Coder workspace. Run from the authenticated external Coder session." >&2
    exit 64
fi

if [[ ${1:-} == --check-origin ]]; then
    exit 0
fi

if (( $# < 2 )); then
    echo "Usage: create-swe-workspace.sh CODER_CONFIG_DIR WORKSPACE [coder create options]" >&2
    exit 64
fi

config_dir=$1
shift
# Use the explicitly selected user's saved Coder session.
unset CODER_URL CODER_SESSION_TOKEN
coder --global-config "$config_dir" whoami >/dev/null
exec coder --global-config "$config_dir" create "$@"
