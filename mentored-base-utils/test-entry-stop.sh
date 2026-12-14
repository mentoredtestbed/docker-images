#!/usr/bin/env bash
set -eu

dir="$(cd "$(dirname "$0")" && pwd)"
image="${1:-ghcr.io/khalilsantana/mentored-base-utils:latest}"

podman run --rm --entrypoint bash -v "$dir/entry.sh:/entry.sh:ro" "$image" -c '
    set -eu
    date +%s > /MENTORED_READY
    /entry.sh sh -c "echo \$\$ > /tmp/command.pid; exec sleep 300" >/tmp/entry.log 2>&1 &
    parent=$!
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -s /tmp/command.pid ]; then break; fi
        sleep 1
    done
    test -s /tmp/command.pid
    child=$(cat /tmp/command.pid)
    kill -0 "$child"
    touch /MENTORED_STOP
    for i in 1 2 3 4 5; do
        if ! kill -0 "$child" 2>/dev/null; then break; fi
        sleep 1
    done
    if kill -0 "$child" 2>/dev/null; then
        echo "command still running after stop" >&2
        exit 1
    fi
    kill -0 "$parent"
'

podman run --rm --entrypoint bash -v "$dir/entry.sh:/entry.sh:ro" "$image" -c '
    set -eu
    /entry.sh sh -c "touch /tmp/command-started" >/tmp/entry.log 2>&1 &
    parent=$!
    sleep 2
    touch /MENTORED_STOP
    sleep 3
    kill -0 "$parent"
    test ! -f /tmp/command-started
'

echo "MENTORED_STOP lifecycle tests passed"
