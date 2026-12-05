#!/bin/sh
set -eu
FM_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ "${1-}" = clean ]; then
    if [ "$#" -ne 1 ]; then
        echo 'Usage: ./build.sh clean' >&2
        exit 64
    fi
    rm -rf -- "$FM_ROOT/build"
    exit 0
fi
# The coordinator launches each tool phase in its offline sandbox. Standalone
# distribution probes use one stricter sandbox instead of nesting profiles.
exec python3 -B "$FM_ROOT/tools/offline.py" "$@"
