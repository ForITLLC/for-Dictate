#!/bin/bash
# Native build/render executor only; source preparation is separate from execution.
set -euo pipefail
cd "$(dirname "$0")"
if [[ ${1:-} != --execute || $# != 1 ]]; then
    printf '%s\n' 'Usage on the supported macOS execution host: bash macbook/tinycast/forit-dictate/native-render/render-history.sh --execute' >&2
    exit 64
fi
attempt=""
finish() {
    result=$?
    trap - EXIT
    if [[ -n $attempt ]]; then
        /usr/bin/python3 -I prepare.py collect --attempt "$attempt" --exit-code "$result" || {
            if [[ $result == 0 ]]; then result=1; fi
        }
    fi
    exit "$result"
}
trap finish EXIT
# Allocate the identity before initialization can create or claim artifacts.
# EXIT collection retains this UUID even when begin itself fails.
attempt=$(/usr/bin/python3 -I -c 'import uuid; print(uuid.uuid4())')
/usr/bin/python3 -I prepare.py begin --attempt "$attempt"
output=$(/usr/bin/python3 -I prepare.py path --attempt "$attempt")
/usr/bin/python3 -I prepare.py prepare --attempt "$attempt" \
    2>&1 | /usr/bin/tee "$output/preparation.log"
FORIT_HISTORY_RENDER_INPUTS="$output/inputs" FORIT_HISTORY_RENDER_OUTPUT="$output" \
    /usr/bin/xcrun swift test --package-path "$output/package" \
    --scratch-path "$output/swift-build" --configuration release \
    --filter TinycastHistoryNativeProofTests.testRenderHistory \
    2>&1 | /usr/bin/tee "$output/native-build.log"
