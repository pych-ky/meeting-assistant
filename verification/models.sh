#!/bin/sh
# Restart the model checks with synthetic documents and a dedicated cache.
set -eu
cd "$(dirname "$0")/.."
mode=${1:-mock}
case "$mode" in
    mock|local) ;;
    openai)
        if [ "$#" -ne 2 ]; then
            echo "Usage: verification/models.sh openai <model>" >&2
            exit 2
        fi
        if [ -z "${OPENAI_API_KEY:-}" ]; then
            echo "OPENAI_API_KEY is required for the OpenAI model check." >&2
            exit 2
        fi
        ;;
    *)
        echo "Usage: verification/models.sh [mock|local|openai <model>]" >&2
        exit 2
        ;;
esac
out=$(mktemp -d "${TMPDIR:-/tmp}/meeting-models.XXXXXXXX")
printf '%s\n' "$out"
swiftc -O -target arm64-apple-macos26.0 -swift-version 6 -DMEETING_TESTING \
    Sources/Meeting/Knowledge.swift Sources/Meeting/Models.swift Sources/Meeting/HostedModels.swift Sources/Meeting/ReplyCosts.swift Sources/Meeting/TimingTrace.swift \
    verification/ModelChecks.swift \
    -o "$out/model-check"
if [ "$mode" = mock ]; then
    python3 verification/model_wire.py "$out" "$out/model-check" > "$out/results.log" 2>&1 &&
        cat "$out/results.log"
else
    /usr/bin/git init -q "$out/git"
    printf 'max_limit = 30\n' > "$out/git/limit.py"
    /usr/bin/git -C "$out/git" add limit.py
    /usr/bin/git -C "$out/git" -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm '最大値を更新'
    hash=$(/usr/bin/git -C "$out/git" rev-parse --short HEAD)
    if [ "$mode" = openai ]; then
        "$out/model-check" "$out" real "$hash" "$2" > "$out/results.log" 2>&1
    else
        "$out/model-check" "$out" real "$hash" > "$out/results.log" 2>&1
    fi
    cat "$out/results.log"
fi
