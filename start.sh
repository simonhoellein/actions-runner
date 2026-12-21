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

# $1: HTTP method, $2: path below /repos/$REPO/actions/runners, then extra curl options
# the PAT goes in via stdin so it never shows up in /proc/*/cmdline
runners_api() {
    local method=$1 path=$2
    shift 2
    curl -sSL -X "${method}" \
        -H @- \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$@" \
        "https://api.github.com/repos/${REPO}/actions/runners${path}" \
        <<<"Authorization: Bearer ${pat}"
}

runner_token() {
    runners_api POST /registration-token -f | jq -er .token
}

# GitHub refuses to delete a runner while it still runs a job, so retry until
# the cancelled job is gone. 404 means an ephemeral runner already removed itself.
unregister() {
    [[ -n "${runner_id:-}" ]] || return 0
    local attempt status
    for attempt in {1..15}; do
        status=$(runners_api DELETE "/${runner_id}" -o /dev/null -w '%{http_code}' || true)
        case "${status}" in
            204) echo "Removed runner ${runner_name} from ${REPO}"; return 0 ;;
            404) return 0 ;;
        esac
        sleep 2
    done
    echo "could not remove runner ${runner_name} (id ${runner_id}) from ${REPO}, last status ${status}" >&2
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

runner_name=${RUNNER_NAME:-$(hostname)}
runner_id=

# unregister on every exit after registration: docker stop, a crash of the
# listener or a failed ID lookup
trap unregister EXIT

reg_token=$(runner_token)
as_runner ./config.sh \
    --unattended \
    --url "https://github.com/${REPO}" \
    --token "${reg_token}" \
    --name "${runner_name}" \
    --ephemeral \
    --replace \
    --disableupdate
unset reg_token

# take the ID from the API before any job runs. The local .runner file belongs
# to the runner user, so a job could point it at another runner.
runner_id=$(runners_api GET "?name=$(jq -rn --arg n "${runner_name}" '$n|@uri')" -f \
    | jq -er --arg n "${runner_name}" '.runners[] | select(.name == $n) | .id')

stop_runner() {
    echo "Stopping runner..."
    # tini -g has already passed the signal on to run.sh
    wait "${pid}" || true
}

trap 'stop_runner; exit 130' INT
trap 'stop_runner; exit 143' TERM

# with RUNNER_MANUALLY_TRAP_SIG run.sh forwards the signal to the listener and
# waits for it to cancel a running job and exit
as_runner RUNNER_MANUALLY_TRAP_SIG=1 ./run.sh &
pid=$!
wait "${pid}"
