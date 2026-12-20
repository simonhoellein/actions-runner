#!/bin/bash
# Runs as root only to fetch runner tokens. config.sh, run.sh and every job run
# as the unprivileged "runner" user, which cannot read the environment or
# memory of this process and therefore never sees the access token.
set -euo pipefail

RUNNER_DIR=/opt/actions-runner
RUNNER_USER=runner

if [[ $(id -u) -ne 0 ]]; then
    echo "start.sh must start as root, it drops to '${RUNNER_USER}' on its own" >&2
    exit 1
fi

# $1: registration-token or remove-token
# the PAT goes in via stdin so it never shows up in /proc/*/cmdline
runner_token() {
    curl -fsSL -X POST \
        -H @- \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "https://api.github.com/repos/${REPO}/actions/runners/$1" \
        <<<"Authorization: Bearer ${pat}" \
        | jq -er .token
}

as_runner() {
    setpriv --reuid="${RUNNER_USER}" --regid="${RUNNER_USER}" --init-groups --no-new-privs \
        env -i \
            HOME="/home/${RUNNER_USER}" \
            USER="${RUNNER_USER}" \
            LANG=C.UTF-8 \
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            "$@"
}

: "${REPO:?REPO must be set}"

if [[ -n "${ACCESS_TOKEN_FILE:-}" ]]; then
    if as_runner test -r "${ACCESS_TOKEN_FILE}"; then
        echo "${ACCESS_TOKEN_FILE} is readable by '${RUNNER_USER}', make it owned by root with mode 0400" >&2
        exit 1
    fi
    ACCESS_TOKEN=$(<"${ACCESS_TOKEN_FILE}")
fi
: "${ACCESS_TOKEN:?ACCESS_TOKEN or ACCESS_TOKEN_FILE must be set}"

pat=${ACCESS_TOKEN}
unset ACCESS_TOKEN ACCESS_TOKEN_FILE

# a restarted container keeps its filesystem, so delete everything a previous
# job may have left behind before the next job can run. Jobs may have removed
# permissions from their own directories to block this, so restore them first.
as_runner find / -xdev -user "${RUNNER_USER}" -type d ! -perm -u=rwx \
    -exec chmod u+rwx {} \; 2>/dev/null || true
as_runner find / -xdev -user "${RUNNER_USER}" ! -path "/home/${RUNNER_USER}" \
    -prune -exec rm -rf -- {} + 2>/dev/null || true
leftover=$(as_runner find / -xdev -user "${RUNNER_USER}" ! -path "/home/${RUNNER_USER}" -print -quit 2>/dev/null || true)
if [[ -n "${leftover}" ]]; then
    echo "could not remove '${leftover}' left by a previous job, refusing to start" >&2
    exit 1
fi

cd "${RUNNER_DIR}"

reg_token=$(runner_token registration-token)
as_runner ./config.sh \
    --unattended \
    --url "https://github.com/${REPO}" \
    --token "${reg_token}" \
    --name "${RUNNER_NAME:-$(hostname)}" \
    --ephemeral \
    --replace \
    --disableupdate
unset reg_token

cleanup() {
    echo "Removing runner..."
    wait "${pid}" || true
    # an ephemeral runner removes itself after its job, so this may fail
    as_runner ./config.sh remove --token "$(runner_token remove-token)" || true
}

trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

as_runner ./run.sh &
pid=$!
wait "${pid}"
