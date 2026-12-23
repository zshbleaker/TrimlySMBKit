#!/usr/bin/env bash
# Run the package's tests on this Mac, the ones against the fake server included.
#
# A skipped test counts as success for `swift test`, so this fails when a test
# that needs the fake server was skipped, or when none of them ran.
#
#   Tools/test.sh                   all tests
#   Tools/test.sh --asan            under AddressSanitizer
#   Tools/test.sh --tsan            under ThreadSanitizer
#   Tools/test.sh --filter SMBPath  further arguments go to `swift test`
#
# Each sanitizer builds into a directory of its own under .build, so switching
# between them does not rebuild everything.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARGS=()
SCRATCH="${ROOT}/.build"
SANITIZER=""

for argument in "$@"; do
    case "${argument}" in
        --asan | --tsan)
            if [[ -n "${SANITIZER}" ]]; then
                echo "test.sh: --asan and --tsan cannot be combined" >&2
                exit 2
            fi
            SANITIZER="${argument}"
            ;;
        *) ARGS+=("${argument}") ;;
    esac
done
case "${SANITIZER}" in
    --asan) ARGS+=(--sanitize=address); SCRATCH="${ROOT}/.build/asan" ;;
    --tsan) ARGS+=(--sanitize=thread); SCRATCH="${ROOT}/.build/tsan" ;;
esac

LOG="$(mktemp "${TMPDIR:-/tmp}/smbkit-test.XXXXXX")"
trap 'rm -f "${LOG}"' EXIT

STATUS=0
swift test --package-path "${ROOT}" --scratch-path "${SCRATCH}" ${ARGS[@]+"${ARGS[@]}"} 2>&1 \
    | tee "${LOG}" || STATUS=$?
if [[ "${STATUS}" -ne 0 ]]; then
    exit "${STATUS}"
fi

# Swift Testing names each skipped test with the reason given by its trait, and
# the fixture prints a line for each server it starts.
if grep -q 'skipped.*the fake SMB server' "${LOG}"; then
    echo "test.sh: tests that need the fake SMB server were skipped" >&2
    exit 1
fi
if ! grep -q 'fake SMB server listening' "${LOG}"; then
    # A filter may leave those tests out; that is the caller's choice.
    case " ${ARGS[*]-} " in
        *" --filter"* | *" --skip"*) ;;
        *)
            echo "test.sh: no test ran against the fake SMB server" >&2
            exit 1
            ;;
    esac
fi
