#!/bin/bash
# App-owned adapter for the shared Apple launcher. No SSH, Actions, queue,
# gate lifecycle, credential provisioning, keychain mutation or host setup lives here.
#
# A release is two launcher calls of this command in one checkout, chosen by
# FORIT_DICTATE_RELEASE_PHASE with the same FORIT_DICTATE_RELEASE_WORK:
#   prepare  builds and verifies the app. No keychain, notary key or private input may be visible.
#   deliver  takes the keychain and the private input, installs the grant and signs. It never compiles.
# Between them the launcher hashes the prepared app, binds it to its job and has the supervisor
# check it (--verify-prepared BUILD) before the keychain is opened. Deliver checks it again.
set -euo pipefail

fail() { printf 'forit-mini-release: %s\n' "$*" >&2; exit 64; }
usage() { echo 'Usage: scripts/forit-mini-release.sh BUILD [--plan | --check-only]'; }
[[ ${1:-} != --help ]] || { usage; exit 0; }
BUILD=${1:-}
[[ $BUILD =~ ^[1-9][0-9]*$ ]] || fail 'an explicit positive integer BUILD is required'
shift
MODE=release
for argument in "$@"; do
  case $argument in
    --plan) [[ $MODE == release ]] || fail 'choose one mode'; MODE=plan ;;
    --check-only) [[ $MODE == release ]] || fail 'choose one mode'; MODE=checks ;;
    --upload) fail 'Dictate ships a notarized DMG; this adapter does not upload to TestFlight' ;;
    *) usage >&2; fail "unsupported argument: $argument" ;;
  esac
done
[[ ${GITHUB_ACTIONS:-false} != true ]] || fail 'Apple builds through GitHub Actions are retired'

PHASE=${FORIT_DICTATE_RELEASE_PHASE:-}
[[ -z $PHASE || $MODE == release ]] || fail 'a release phase is only accepted for a release'
# Transfer control before even dirname, git or the host checks can inherit
# the launcher's pipes. The supervisor re-enters with a sanitized sign stage.
if [[ $PHASE == deliver ]]; then
  exec /usr/bin/python3 -I -S -B "${0%/*}/forit-package-dictionary-capability.py" "$BUILD"
fi
# Only the deliver phase takes the launcher's pipes. The former single call,
# pipes without a phase, is retired: it compiled with the keychain present.
[[ -z ${FORIT_DICTATE_CAPABILITY_READY_FD+x}${FORIT_DICTATE_CAPABILITY_INPUT_FD+x}${FORIT_DICTATE_CAPABILITY_FINGERPRINT+x} ]] || fail 'private input is accepted only in the deliver phase'
# The sign stage is the supervisor's re-entry during deliver. It never compiles.
[[ $MODE != release || $PHASE == prepare || $PHASE == sign ]] || fail 'a release needs FORIT_DICTATE_RELEASE_PHASE prepare, then deliver'
# Prepare compiles and runs fresh code, so it must start without signing custody.
[[ $PHASE != prepare || -z ${FORIT_CODESIGN_KEYCHAIN+x}${NOTARY_KEY+x} ]] || fail 'the prepare phase refuses a visible signing keychain or notary key'
# The digest of the prepared app exists only after prepare. A value offered earlier is not the launcher's.
[[ $PHASE != prepare || -z ${FORIT_DICTATE_INPUT_SHA256+x} ]] || fail 'the prepare phase refuses FORIT_DICTATE_INPUT_SHA256'

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO_ROOT"
export FORIT_BUILD_NUMBER="$BUILD"
CHECKOUT_SOURCE_COMMIT=$(git rev-parse HEAD)
if [[ -n ${FORIT_SOURCE_COMMIT:-} ]]; then
  [[ $FORIT_SOURCE_COMMIT =~ ^[0-9a-f]{40}$ ]] || fail 'inherited FORIT_SOURCE_COMMIT must be a full lowercase 40-hex SHA'
  [[ $FORIT_SOURCE_COMMIT == "$CHECKOUT_SOURCE_COMMIT" ]] || fail 'inherited FORIT_SOURCE_COMMIT does not match checkout HEAD'
else
  FORIT_SOURCE_COMMIT=$CHECKOUT_SOURCE_COMMIT
fi
export FORIT_SOURCE_COMMIT
export FORIT_XCODEBUILD=${FORIT_XCODEBUILD:-"$HOME/bin/xcodebuild"}
if [[ $PHASE != prepare ]]; then
export FORIT_CODESIGN_IDENTITY=${FORIT_CODESIGN_IDENTITY:-'Developer ID Application: ForIT Limited Liability Company (UUSSWWML2A)'}
export NOTARY_KEY=${NOTARY_KEY:-"$HOME/AppleCerts/AuthKey_78ND83SSBB.p8"}
export NOTARY_KEY_ID=${NOTARY_KEY_ID:-78ND83SSBB}
export NOTARY_ISSUER=${NOTARY_ISSUER:-b21bbf92-e667-43f9-b358-29908a814489}
fi

if [[ $MODE == plan ]]; then
  # This branch reads source metadata only. It never probes the Mac, keys or network.
  python3 - "$FORIT_SOURCE_COMMIT" "$BUILD" <<'PY'
import json, sys
print(json.dumps({
    "app": "for-Dictate", "commit": sys.argv[1], "platform": "macos", "build": sys.argv[2],
    "channel": "Developer ID notarized DMG", "nativeExecution": False, "upload": False,
    "requiredEnvironment": ["FORIT_GATE_RUN", "FORIT_CODESIGN_KEYCHAIN", "FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT"],
    "releasePhases": ["prepare", "deliver"],
    "phaseEnvironment": {
        "prepare": {
            "required": ["FORIT_DICTATE_RELEASE_PHASE", "FORIT_DICTATE_RELEASE_WORK", "FORIT_GATE_RUN"],
            "refused": ["FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", "FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT", "FORIT_DICTATE_INPUT_SHA256"]
        },
        "deliver": {
            "required": ["FORIT_DICTATE_RELEASE_PHASE", "FORIT_DICTATE_RELEASE_WORK", "FORIT_SOURCE_COMMIT", "FORIT_GATE_RUN", "FORIT_CODESIGN_KEYCHAIN", "FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT", "FORIT_DICTATE_RELEASE_JOB_ID", "FORIT_DICTATE_PACKAGING_COMMIT", "FORIT_DICTATE_INPUT_SHA256"]
        }
    },
    "preparedProof": {
        "after": "prepare", "before": "deliver",
        "command": ["/usr/bin/python3", "-I", "-B", "scripts/forit-package-dictionary-capability.py", "--verify-prepared", "{build}"],
        "required": ["FORIT_DICTATE_RELEASE_WORK", "FORIT_SOURCE_COMMIT", "FORIT_GATE_RUN", "FORIT_DICTATE_RELEASE_JOB_ID", "FORIT_DICTATE_PACKAGING_COMMIT", "FORIT_DICTATE_INPUT_SHA256"],
        "refused": ["FORIT_DICTATE_RELEASE_PHASE", "FORIT_CODESIGN_KEYCHAIN", "NOTARY_KEY", "FORIT_DICTATE_CAPABILITY_READY_FD", "FORIT_DICTATE_CAPABILITY_INPUT_FD", "FORIT_DICTATE_CAPABILITY_FINGERPRINT"],
        "prints": ["status", "jobID", "productCommit", "packagingCommit", "inputSHA256"]
    },
    "outerOwner": "forit-build-submit apple",
    "tests": 196, "receipt": "build/forit-release/release-evidence.log",
    "executionRequires": "qualified source, Mini slot, signing keychain and private launcher input"
}, indent=2))
PY
  exit 0
fi

[[ $(uname -s) == Darwin ]] || fail 'native execution requires the maintained Mac'
[[ ${FORIT_GATE_RUN:-} == /* && -f $FORIT_GATE_RUN/lane ]] || fail 'an inherited active Common gate run is required'
[[ -x $FORIT_XCODEBUILD ]] || fail 'the installed slot-aware xcodebuild wrapper is unavailable'
if [[ $MODE == checks ]]; then
  exec /usr/bin/python3 scripts/check-dictate-integrations.py --output build/forit-release/integration-tests
fi
[[ ${FORIT_SKIP_NOTARIZE:-0} != 1 ]] || fail 'the shared release adapter requires notarization'
[[ $PHASE == prepare || -n ${FORIT_CODESIGN_KEYCHAIN:-} ]] || fail 'supply the approved existing signing keychain path; this adapter does not provision one'
exec /bin/bash scripts/forit-release.sh
