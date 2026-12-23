#!/usr/bin/env bash
# Measure on an Apple TV, iPhone or iPad: build Examples/ProbeApp, install it,
# run it and print what `smbprobe bench` would print.
#
#   DEVELOPMENT_TEAM=ABCDE12345 SMB_HOST=nas.local SMB_USER=me \
#       Tools/bench-device.sh --device ID "share/folder/file.mov"
#
#   --device ID        identifier, UDID or name, see `xcrun devicectl list devices`
#   --seconds N        how long each scenario measures, 10 by default
#   --scenarios A,B    all by default
#   --bitrate N        what playback consumes, in Mbit/s, 100 by default
#   --encrypt          require encryption
#   --guest            sign in as guest
#   --json             print the results as JSON instead of the table
#   --compare FILE     show the change against an earlier --json result
#   --skip-build       install what was built last
#   --verbose          show the library's log
#
# The server comes from SMB_HOST and SMB_USER, also SMB_PORT and SMB_DOMAIN, and
# the file may be given as SMB_FILE. The password comes from SMB_PASSWORD or is
# asked for. All of it reaches the app as environment variables, never as
# arguments, which `ps` would show. CONFIGURATION is Debug by default; measure
# the library's own speed with CONFIGURATION=Release. The device has to be
# awake, and unlocked if it is a phone or a tablet; the app asks once to use the
# local network.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLE_ID="me.zshbleaker.SMBProbe"
CONFIGURATION="${CONFIGURATION:-Debug}"
DERIVED="${ROOT}/.build/device"

fail() {
    echo "bench-device.sh: $1" >&2
    exit "${2:-1}"
}

DEVICE=""
FILE="${SMB_FILE:-}"
SECONDS_EACH="${SMB_SECONDS:-10}"
SCENARIOS="${SMB_SCENARIOS:-}"
BITRATE="${SMB_BITRATE:-100}"
ENCRYPT="${SMB_ENCRYPT:-}"
VERBOSE="${SMB_VERBOSE:-}"
GUEST=""
JSON=""
EARLIER=""
SKIP_BUILD=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --device | --seconds | --scenarios | --bitrate | --compare)
            [[ $# -ge 2 ]] || fail "$1 needs a value" 2
            case "$1" in
                --device) DEVICE="$2" ;;
                --seconds) SECONDS_EACH="$2" ;;
                --scenarios) SCENARIOS="$2" ;;
                --bitrate) BITRATE="$2" ;;
                --compare) EARLIER="$2" ;;
            esac
            shift 2
            continue
            ;;
        --encrypt) ENCRYPT=1 ;;
        --guest) GUEST=1 ;;
        --json) JSON=1 ;;
        --skip-build) SKIP_BUILD=1 ;;
        --verbose) VERBOSE=1 ;;
        --help | -h)
            awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
            exit 0
            ;;
        -*) fail "unknown option $1" 2 ;;
        *) FILE="$1" ;;
    esac
    shift
done

[[ -n "${DEVICE}" ]] || fail "name the device with --device ID" 2
[[ -n "${FILE}" ]] || fail "name the file to measure, as share/folder/name" 2
[[ -n "${SMB_HOST:-}" ]] || fail "set SMB_HOST" 2
[[ "${SECONDS_EACH}" =~ ^[0-9]+$ && "${SECONDS_EACH}" -gt 0 ]] || fail "--seconds needs a whole number above 0" 2
[[ -z "${EARLIER}" || -f "${EARLIER}" ]] || fail "${EARLIER} is not a file" 2
if [[ -z "${SKIP_BUILD}" ]]; then
    [[ -n "${DEVELOPMENT_TEAM:-}" ]] || fail "set DEVELOPMENT_TEAM to the team that signs the app" 2
fi
if [[ -n "${GUEST}" ]]; then
    SMB_USER="" SMB_PASSWORD=""
else
    [[ -n "${SMB_USER:-}" ]] || fail "set SMB_USER, or sign in with --guest" 2
    if [[ -z "${SMB_PASSWORD+set}" ]]; then
        [[ -t 0 ]] || fail "set SMB_PASSWORD, or run in a terminal to be asked for it" 2
        IFS= read -r -s -p "Password: " SMB_PASSWORD
        echo >&2
    fi
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/smbkit-device.XXXXXX")"
LAUNCH=""
# Ending `devicectl` ends the app with it.
stop_app() {
    if [[ -n "${LAUNCH}" ]]; then
        kill "${LAUNCH}" 2>/dev/null || true
        wait "${LAUNCH}" 2>/dev/null || true
        LAUNCH=""
    fi
}
trap 'stop_app; rm -rf "${WORK}"' EXIT
trap 'exit 130' INT TERM

# `xcodebuild` wants the hardware UDID and to know the platform.
xcrun devicectl list devices --json-output "${WORK}/devices.json" >/dev/null
read -r UDID PLATFORM < <(python3 -I - "${WORK}/devices.json" "${DEVICE}" <<'PY'
import json, sys
for device in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware = device.get("hardwareProperties", {})
    names = [device.get("identifier"), device.get("deviceProperties", {}).get("name"), str(hardware.get("ecid")),
             hardware.get("udid"), hardware.get("serialNumber")]
    if sys.argv[2] in names:
        print(hardware.get("udid"), hardware.get("platform"))
        break
PY
) || fail "devicectl knows no device ${DEVICE}"
case "${PLATFORM}" in
    tvOS) SDK=appletvos ;;
    iOS) SDK=iphoneos ;;
    *) fail "the app runs on tvOS and iOS, not on ${PLATFORM}" ;;
esac

# First, so that a build failure does not waste a run on the device.
echo "==> Building smbprobe" >&2
swift build --package-path "${ROOT}" -c release --product smbprobe >&2
PROBE="$(swift build --package-path "${ROOT}" -c release --show-bin-path)/smbprobe"

APP="${DERIVED}/Build/Products/${CONFIGURATION}-${SDK}/ProbeApp.app"
if [[ -z "${SKIP_BUILD}" ]]; then
    echo "==> Building ProbeApp for ${PLATFORM} (${CONFIGURATION})" >&2
    xcodebuild build \
        -project "${ROOT}/Examples/ProbeApp/ProbeApp.xcodeproj" \
        -scheme ProbeApp \
        -configuration "${CONFIGURATION}" \
        -destination "platform=${PLATFORM},id=${UDID}" \
        -derivedDataPath "${DERIVED}" \
        -allowProvisioningUpdates \
        -quiet \
        DEVELOPMENT_TEAM="${DEVELOPMENT_TEAM}" >&2
fi
[[ -d "${APP}" ]] || fail "there is no built app at ${APP}"

echo "==> Installing" >&2
xcrun devicectl device install app --device "${DEVICE}" "${APP}" >&2

# `devicectl` hands variables with this prefix to the app, without the prefix.
export DEVICECTL_CHILD_SMB_HOST="${SMB_HOST}"
export DEVICECTL_CHILD_SMB_PORT="${SMB_PORT:-445}"
export DEVICECTL_CHILD_SMB_USER="${SMB_USER}"
export DEVICECTL_CHILD_SMB_PASSWORD="${SMB_PASSWORD}"
export DEVICECTL_CHILD_SMB_DOMAIN="${SMB_DOMAIN:-}"
export DEVICECTL_CHILD_SMB_FILE="${FILE}"
export DEVICECTL_CHILD_SMB_SCENARIOS="${SCENARIOS}"
export DEVICECTL_CHILD_SMB_SECONDS="${SECONDS_EACH}"
export DEVICECTL_CHILD_SMB_BITRATE="${BITRATE}"
export DEVICECTL_CHILD_SMB_ENCRYPT="${ENCRYPT}"
export DEVICECTL_CHILD_SMB_VERBOSE="${VERBOSE}"

echo "==> Measuring on the device" >&2
mkfifo "${WORK}/console"
xcrun devicectl device process launch --console --terminate-existing --device "${DEVICE}" "${BUNDLE_ID}" \
    >"${WORK}/console" 2>&1 &
LAUNCH=$!

# A scenario is the longest the app stays silent, and it limits itself.
QUIET=$((2 * SECONDS_EACH + 180))
FINISHED=""
REFUSED=""
: >"${WORK}/results"
: >"${WORK}/log"
while IFS= read -r -t "${QUIET}" line; do
    line="${line%$'\r'}"
    printf '%s\n' "${line}" >>"${WORK}/log"
    case "${line}" in
        "{"*)
            printf '%s\n' "${line}" >>"${WORK}/results"
            scenario="${line##*\"scenario\":\"}"
            echo "    ${scenario%%\"*}" >&2
            ;;
        "PROBE FAILED "*) REFUSED="${line#PROBE FAILED }" ;;
        "PROBE DONE"*)
            FINISHED=1
            break
            ;;
        "debug "* | "info "* | "warning "* | "error "*) echo "    ${line}" >&2 ;;
    esac
done <"${WORK}/console"
stop_app

[[ -z "${REFUSED}" ]] || fail "${REFUSED}"
if [[ -z "${FINISHED}" ]]; then
    if grep -q "System is asleep" "${WORK}/log"; then
        fail "the device is asleep, so it starts no app: wake it and run again with --skip-build"
    fi
    tail -n 20 "${WORK}/log" >&2
    fail "the app ended or fell silent before it was done"
fi

ARGUMENTS=(report "result=${WORK}/results")
[[ -z "${EARLIER}" ]] || ARGUMENTS+=(--compare "${EARLIER}")
[[ -z "${JSON}" ]] || ARGUMENTS+=(--json)
"${PROBE}" "${ARGUMENTS[@]}"
if grep -q '"failure":' "${WORK}/results"; then
    fail "a scenario failed"
fi
