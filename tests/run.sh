#!/bin/bash
# Runs the test suites in a capped container: tests/run.sh [functional|lint] [test_name...]
#   functional (default)  create.sh against real Borg 1.2, with a 10 MB tmpfs at /full for the disk-full cases
#   lint                  ShellCheck over all scripts
# Builds the image (test-borgscripts) first if it is missing.
set -euo pipefail

cd "$(dirname "$0")/.."
suite=${1:-functional}
[ $# -gt 0 ] && shift
image=test-borgscripts:3
disk=$(findmnt -n -o SOURCE /)
limits=(--cpus=4 --cpuset-cpus=0-3 --memory=4g --memory-swap=4g
        --device-read-bps "$disk:100mb" --device-write-bps "$disk:100mb")

if ! docker image inspect "$image" > /dev/null 2>&1; then
    DOCKER_BUILDKIT=0 docker build -q --cpuset-cpus 0-3 --memory 4g --memory-swap 4g --build-arg UID="$(id -u)" -t "$image" tests
fi

while [ "$(docker ps --filter name=^test- -q | wc -l)" -ge 2 ]; do
    echo "== waiting: 2 test containers run" >&2
    sleep 120
done

case "$suite" in
    functional) cmd=(tests/test.sh "$@") ;;
    lint) cmd=(sh -c 'shellcheck -x *.sh tests/*.sh tests/fake-ssh') ;;
    *) echo "unknown suite: $suite" >&2; exit 2 ;;
esac

exec docker run --rm --name "test-backup-$suite-$(date +%H%M)" "${limits[@]}" \
    --user "$(id -u):$(id -g)" --tmpfs /full:size=10m,uid="$(id -u)" \
    -v "$PWD:/src:ro" -w /src "$image" "${cmd[@]}"
