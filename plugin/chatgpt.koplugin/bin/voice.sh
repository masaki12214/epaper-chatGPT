#!/bin/sh
# ChatGPT for KOReader: one voice session or one read-aloud, in its own session (setsid) so the plugin can stop
# the whole pipeline with kill -TERM -<pid>.
#   sh voice.sh run HOST PORT TOKEN SID MODE STATE [MAC]    MODE live | dictate | rec
#   sh voice.sh tts HOST PORT TOKEN MSGID STATE [MAC]
# STATE gets "running <rate>" once audio flows, then "ended" or "error <message for the screen>".
# CHATGPT_FAKE_MIC=<raw s16le 16 kHz file> replaces the headset (the emulator has no Bluetooth).
PATH=/sbin:/usr/sbin:/bin:/usr/bin:${PATH}
DIR="$(cd "$(dirname "$0")" && pwd)"
KO="$(cd "${DIR}/../../.." 2>/dev/null && pwd)"
[ -x "${KO}/luajit" ] || KO=/mnt/onboard/.adds/koreader
LOG=/tmp/chatgpt-voice.log
cmd="$1"; HOST="$2"; PORT="$3"; TOKEN="$4"; ID="$5"
if [ "${cmd}" = "run" ]; then MODE="$6"; STATE="$7"; MAC="$8"; else STATE="$6"; MAC="$7"; fi
echo "$$" >"${STATE}.pid"
rm -f "${STATE}"
fail() { echo "error $*" >"${STATE}"; rm -f "${STATE}.pid"; exit 1; }
echo "=== $(date '+%H:%M:%S') ${cmd} ${MODE}" >>"${LOG}"

if [ "${cmd}" = "run" ]; then
    if [ -n "${CHATGPT_FAKE_MIC}" ]; then
        echo "running 16000" >"${STATE}"
        ( cd "${KO}" && ./luajit "${DIR}/voice.lua" live "${HOST}" "${PORT}" "SCG1 ${TOKEN} ${ID} ${MODE} 16000" ) \
            </dev/null >/dev/null 2>>"${LOG}"
        echo ended >"${STATE}"; rm -f "${STATE}.pid"; exit 0
    fi
    OUT="$(sh "${DIR}/bt.sh" voicepcm "${MAC}")" || fail "$(echo "${OUT}" | sed -n 's/^msg: //p' | head -n 1)"
    set -- ${OUT}
    MIC="$1"; SPK="$2"; RATE="$3"
    case "${RATE}" in 8000 | 16000) ;; *) RATE=8000 ;; esac
    echo "pcm ${MIC} ${SPK} ${RATE}" >>"${LOG}"
    # (12/15: WiFi power save off made the call voice robotic again — the chip shares its air time with Bluetooth;
    # left on.) The earpiece volume, for the Pi's diagnostics:
    [ "${SPK}" != "-" ] && echo "volume: $(bluealsa-cli volume "${SPK}" 2>&1 | tr '\n' ' ')" >>"${LOG}"
    echo "running ${RATE}" >"${STATE}"
    if [ "${MODE}" = "live" ] && [ "${SPK}" != "-" ]; then
        bluealsa-cli open "${MIC}" 2>>"${LOG}" |
            ( cd "${KO}" && ./luajit "${DIR}/voice.lua" live "${HOST}" "${PORT}" "SCG1 ${TOKEN} ${ID} ${MODE} ${RATE}" ) 2>>"${LOG}" |
            bluealsa-cli open "${SPK}" 2>>"${LOG}"
    else
        bluealsa-cli open "${MIC}" 2>>"${LOG}" |
            ( cd "${KO}" && ./luajit "${DIR}/voice.lua" live "${HOST}" "${PORT}" "SCG1 ${TOKEN} ${ID} ${MODE} ${RATE}" ) \
            >/dev/null 2>>"${LOG}"
    fi
    echo ended >"${STATE}"
elif [ "${cmd}" = "tts" ]; then
    if [ -n "${CHATGPT_FAKE_MIC}" ]; then
        echo "running 24000" >"${STATE}"
        ( cd "${KO}" && ./luajit "${DIR}/voice.lua" tts "${HOST}" "${PORT}" "${TOKEN}" "/api/tts?m=${ID}&rate=24000&ch=1" ) \
            >/tmp/chatgpt-tts-fake.raw 2>>"${LOG}"
        echo ended >"${STATE}"; rm -f "${STATE}.pid"; exit 0
    fi
    OUT="$(sh "${DIR}/bt.sh" pcm "${MAC}")" || fail "$(echo "${OUT}" | sed -n 's/^msg: //p' | head -n 1)"
    set -- ${OUT}
    PCM="$1"; RATE="$2"
    echo "running ${RATE}" >"${STATE}"
    ( cd "${KO}" && ./luajit "${DIR}/voice.lua" tts "${HOST}" "${PORT}" "${TOKEN}" "/api/tts?m=${ID}&rate=${RATE}&ch=2" ) 2>>"${LOG}" |
        bluealsa-cli open "${PCM}" 2>>"${LOG}"
    echo ended >"${STATE}"
fi
rm -f "${STATE}.pid"
