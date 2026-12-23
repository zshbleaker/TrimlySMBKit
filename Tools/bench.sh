#!/usr/bin/env bash
# Measure the library against the fake server over a few links, for comparing
# before and after a change. It takes about two minutes.
#
#   Tools/bench.sh                    one table, a column for each link
#   Tools/bench.sh --json DIR         also keep the results, a file for each link
#   Tools/bench.sh --compare DIR      show the change against results kept in DIR
#   Tools/bench.sh --seconds 10 --scenarios seek,mixed
#
# Loopback with a capped rate and an added round trip says how the library uses
# a link, not how fast a real server is. Run it on an otherwise quiet machine.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# name, round trip in ms, rate in MB/s (0: unlimited), playback bit rate in
# Mbit/s, chosen so that the link can carry it.
LINKS=(
    "unlimited 0 0 400"
    "2ms-110MBps 2 110 200"
    "10ms-20MBps 10 20 40"
    "30ms-5MBps 30 5 10"
)

usage() {
    echo "usage: bench.sh [--json DIR] [--compare DIR] [--seconds N] [--scenarios A,B]" >&2
    exit 2
}

KEEP=""
EARLIER=""
SECONDS_EACH=4
OPTIONS=()
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] || usage
    case "$1" in
        --json) KEEP="$2" ;;
        --compare) EARLIER="$2" ;;
        --seconds) SECONDS_EACH="$2" ;;
        --scenarios) OPTIONS+=(--scenarios "$2") ;;
        *) usage ;;
    esac
    shift 2
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/smbkit-bench.XXXXXX")"
SERVER=""
stop_server() {
    if [[ -n "${SERVER}" ]]; then
        kill "${SERVER}" 2>/dev/null || true
        wait "${SERVER}" 2>/dev/null || true
        SERVER=""
    fi
}
trap 'stop_server; rm -rf "${WORK}"' EXIT
trap 'exit 130' INT TERM

# A copy, so that --json and --compare may name the same folder.
if [[ -n "${EARLIER}" ]]; then
    if [[ ! -d "${EARLIER}" ]]; then
        echo "bench.sh: ${EARLIER} is not a folder of earlier results" >&2
        exit 2
    fi
    cp -R "${EARLIER}" "${WORK}/earlier"
fi
RESULTS="${KEEP:-${WORK}/results}"
mkdir -p "${RESULTS}"

echo "==> Building smbprobe (release)" >&2
swift build --package-path "${ROOT}" -c release --product smbprobe >&2
PROBE="$(swift build --package-path "${ROOT}" -c release --show-bin-path)/smbprobe"

# The server ends with this script, however that happens: it watches its parent.
# Its standard input must stay open, which the pipe does.
mkfifo "${WORK}/stdin"

start_server() {
    python3 "${ROOT}/Tools/fake-smb-server.py" --port 0 --control 0 --rtt "$1" --rate "$2" \
        --exit-with-parent <>"${WORK}/stdin" >"${WORK}/server.log" &
    SERVER=$!
    local word
    for _ in $(seq 100); do
        if read -r word PORT _ <"${WORK}/server.log" && [[ "${word}" == ready ]]; then
            return
        fi
        sleep 0.1
    done
    echo "bench.sh: the fake SMB server did not start" >&2
    exit 1
}

STATUS=0
COLUMNS_GIVEN=()
for link in "${LINKS[@]}"; do
    read -r name rtt rate bitrate <<<"${link}"
    echo "==> ${name}" >&2
    start_server "${rtt}" "${rate}"
    # The fake server takes any login.
    SMB_PASSWORD=bench "${PROBE}" bench "share/media/clip 00.mov" \
        --host 127.0.0.1 --port "${PORT}" --user bench \
        --seconds "${SECONDS_EACH}" --bitrate "${bitrate}" ${OPTIONS[@]+"${OPTIONS[@]}"} \
        --json >"${RESULTS}/${name}.json" || STATUS=$?
    stop_server
    if [[ -s "${RESULTS}/${name}.json" ]]; then
        COLUMNS_GIVEN+=("${name}=${RESULTS}/${name}.json")
    else
        rm -f "${RESULTS}/${name}.json"
    fi
done

if [[ ${#COLUMNS_GIVEN[@]} -eq 0 ]]; then
    echo "bench.sh: nothing was measured" >&2
    exit 1
fi
if [[ -n "${EARLIER}" ]]; then
    "${PROBE}" report "${COLUMNS_GIVEN[@]}" --compare "${WORK}/earlier"
else
    "${PROBE}" report "${COLUMNS_GIVEN[@]}"
fi
exit "${STATUS}"
