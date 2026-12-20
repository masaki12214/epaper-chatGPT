#!/bin/sh
# ChatGPT for KOReader: Bluetooth on the Kobo Sage — headsets for voice (HFP/HSP microphone + A2DP) and keyboards.
# KOReader's koreader.sh stops bluealsa and bluetoothd and may power the chip down, so `up` brings the stack back the
# way InkTunes' btaudio.sh does (same chip handling), but starts bluealsa with the hands-free profiles too, because
# a headset's microphone only exists over HFP/HSP. What it started is remembered in /tmp/chatgpt-bt-started.
#
#   sh bt.sh up                     chip, bluetoothd, bluealsa (A2DP + HFP-AG + HSP-AG), adapter on
#   sh bt.sh down                   stop what `up` started (left alone while InkTunes has the stack)
#   sh bt.sh headsets               paired audio devices: MAC<TAB>1|0 connected<TAB>name
#   sh bt.sh scan [s]               nearby unpaired audio devices: MAC<TAB>icon<TAB>name
#   sh bt.sh pair MAC | connect MAC | disconnect MAC
#   sh bt.sh pairkbd MAC [PIN]      pair a keyboard with a PIN typed on it (default 1)
#   sh bt.sh diag                   state of the stack, input devices and the log, for the Pi
#   sh bt.sh voicepcm [MAC]         the headset's microphone and speaker: <mic pcm> <speaker pcm> <rate>
#   sh bt.sh pcm [MAC]              the A2DP output: <pcm> <rate>
#   sh bt.sh keyboards              connect every paired keyboard; prints MAC<TAB>1|0<TAB>name
#   sh bt.sh status                 one line for the settings page
# Lines "msg: ..." are for the screen. Log: /tmp/chatgpt-bt.log (never keys).
PATH=/sbin:/usr/sbin:/bin:/usr/bin:${PATH}
RFKILL=/sys/devices/platform/bt/rfkill/rfkill0/state
STARTED=/tmp/chatgpt-bt-started
LOG=/tmp/chatgpt-bt.log
TAB="$(printf '\t')"
KO="$(cd "$(dirname "$0")/../../.." 2>/dev/null && pwd)"
[ -x "${KO}/luajit" ] || KO=/mnt/onboard/.adds/koreader
chip_power() { ( cd "${KO}" && ./luajit frontend/device/kobo/ntx_io.lua 126 "$1" ) >>"${LOG}" 2>&1; }

log() { echo "$(date '+%H:%M:%S') $*" >>"${LOG}"; }
bg() { setsid "$@" </dev/null >/dev/null 2>&1 & }
btctl() { bluetoothctl 2>&1 | tr -d '\033\r' | sed -e 's/\[[0-9;]*m//g' -e 's/\[K//g'; }
bt_run() { # "cmd|seconds" ...
    for step in "$@"; do
        echo "${step%|*}"
        sleep "${step##*|}"
    done | { cat; echo quit; } | btctl
}
# A chip in use (hci0 up and running, or connections on it) is fine: no HCI command, because during a call the chip
# can be too busy to answer one, and a "dead" verdict power-cycled it and dropped the earbuds and the keyboard
# (12/15 01:31:55, "每次都先 disconnected 再 connect"). Only a chip that stays silent for 3 tries is dead.
chip_alive() {
    # rfkill 0 = the radio is off (KOReader turns it off at start), whatever hciconfig still says (12/15 01:43:
    # "UP RUNNING" on a chip that was off → no power-on → the Pudding could not connect)
    [ "$(cat ${RFKILL} 2>/dev/null)" = "1" ] || return 1
    [ -e /sys/class/bluetooth/hci0 ] || return 1
    hciconfig hci0 2>/dev/null | grep -q 'UP RUNNING' && return 0
    ls -d /sys/class/bluetooth/hci0:* >/dev/null 2>&1
}
chip_ok() {
    [ "$(cat ${RFKILL} 2>/dev/null)" = "1" ] || return 1
    chip_alive && return 0
    [ -e /sys/class/bluetooth/hci0 ] || return 1
    n=0
    while [ "${n}" -lt 3 ]; do
        hciconfig hci0 up >/dev/null 2>&1
        hciconfig hci0 version >/dev/null 2>&1 && return 0
        chip_alive && return 0
        sleep 1
        n=$((n + 1))
    done
    return 1
}
valid_mac() { echo "$1" | grep -q -i -E '^([0-9a-f]{2}:){5}[0-9a-f]{2}$'; }
info() { bt_run "info $1|2"; }
is_audio() { grep -q -E "${TAB}Icon: audio-|${TAB}Name: .*(DJI|[Mm]ic)|0000110b-0000-1000-8000-00805f9b34fb|0000111e-0000-1000-8000-00805f9b34fb|00001108-0000-1000-8000-00805f9b34fb"; }
is_keyboard() { grep -q -E "${TAB}Icon: input-keyboard|00001124-0000-1000-8000-00805f9b34fb"; }
mark() { grep -q "^$1\$" "${STARTED}" 2>/dev/null || echo "$1" >>"${STARTED}"; }
# bluealsa can do the hands-free profiles: started with them (its command line), or says so, or has such a PCM.
# (Only `status` was asked before; a bluealsa-cli without it made every voice start restart bluealsa, which
# dropped the earbuds: 12/15 "連上了又斷連".)
has_hfp() {
    for p in $(pidof bluealsa); do tr '\0' ' ' <"/proc/${p}/cmdline" 2>/dev/null | grep -q -E 'hfp-ag|hsp-ag' && return 0; done
    bluealsa-cli status 2>/dev/null | grep -q -i -E 'HFP-AG|HSP-AG' && return 0
    bluealsa-cli list-pcms 2>/dev/null | grep -q -E '/(hfp|hsp)'
}
a2dp_pcms() { # mac with underscores (or empty: any)
    for p in $(bluealsa-cli list-pcms 2>/dev/null); do
        case "${p}" in
        */a2dpsrc/sink | */a2dp/sink) ;;
        *) continue ;;
        esac
        if [ -z "$1" ] || echo "${p}" | grep -q "dev_$1/"; then echo "${p}"; fi
    done
}

start_bluealsa() {
    bg /bin/bluealsa -S -i hci0 -p a2dp-source -p hfp-ag -p hsp-ag
    i=0
    while [ "${i}" -lt 10 ] && ! pidof bluealsa >/dev/null 2>&1; do sleep 1; i=$((i + 1)); done
    if ! pidof bluealsa >/dev/null 2>&1; then
        # an older bluealsa without -p: the defaults
        log "bluealsa with -p failed, plain start"
        bg /bin/bluealsa -S -i hci0
        sleep 2
    fi
    pidof bluealsa >/dev/null 2>&1
}

up() {
    [ -e /tmp/chatgpt-bt-log-cut ] || { tail -c 30000 "${LOG}" >"${LOG}.n" 2>/dev/null && mv -f "${LOG}.n" "${LOG}"; : >/tmp/chatgpt-bt-log-cut; }
    command -v bluetoothctl >/dev/null 2>&1 || { echo "msg: 這台沒有 bluetoothctl"; return 1; }
    log "up: rfkill $(cat ${RFKILL} 2>/dev/null) bluetoothd $(pidof bluetoothd || echo -) bluealsa $(pidof bluealsa || echo -)"
    [ "$(cat ${RFKILL} 2>/dev/null)" = "0" ] && mark rfkill
    if ! chip_ok; then
        log "up: chip off or not answering, power-cycle"
        killall -q rtk_hciattach
        sleep 1
        echo 0 >"${RFKILL}" 2>/dev/null
        sleep 2
        mark ntx
        chip_power 1 || log "up: ntx_io 126 1 failed (KO=${KO})"
        sleep 1
        echo 1 >"${RFKILL}" 2>/dev/null
        sleep 2
        bg /sbin/rtk_hciattach -n -s 115200 /dev/ttyS1 rtk_h5
        i=0
        while [ "${i}" -lt 30 ] && ! chip_ok; do sleep 1; i=$((i + 1)); done
        chip_ok || { log "up: chip dead"; echo "msg: 藍牙晶片沒有回應：重開機後再試一次"; return 1; }
        log "up: chip ok after ${i} s"
        # a bluetoothd / bluealsa started on the chip while it was off knows nothing that works: start them again
        if pidof bluetoothd >/dev/null 2>&1; then
            log "up: restart bluetoothd and bluealsa on the powered chip"
            killall -q bluealsa
            killall -q bluetoothd
            sleep 1
        fi
    fi
    if ! pidof bluetoothd >/dev/null 2>&1; then
        mark bluetoothd
        bg /libexec/bluetooth/bluetoothd -P autopair
        i=0
        while [ "${i}" -lt 10 ] && ! pidof bluetoothd >/dev/null 2>&1; do sleep 1; i=$((i + 1)); done
        pidof bluetoothd >/dev/null 2>&1 || { echo "msg: 藍牙服務（bluetoothd）沒有啟動"; return 1; }
        sleep 2
    fi
    if ! pidof bluealsa >/dev/null 2>&1; then
        mark bluealsa
        start_bluealsa || { echo "msg: 藍牙音訊（bluealsa）沒有啟動"; return 1; }
    fi
    # already powered by this bluetoothd: skip bluetoothctl (2-3 s at every voice start)
    BD="$(pidof bluetoothd | cut -d' ' -f1)"
    if [ "$(cat /tmp/chatgpt-bt-powered 2>/dev/null)" = "${BD}" ] && hciconfig hci0 2>/dev/null | grep -q 'UP RUNNING'; then
        return 0
    fi
    bt_run "power on|2" >/dev/null
    echo "${BD}" >/tmp/chatgpt-bt-powered
    log "up: ok (hfp: $(has_hfp && echo yes || echo no))"
    return 0
}

# bluealsa without the hands-free profiles (started by InkTunes or an older run): restart it with them, then the
# headset has to connect again for HFP to come up.
ensure_hfp() {
    has_hfp && return 0
    if [ -e /tmp/inktunes-play.pid ] || pidof mpg123 >/dev/null 2>&1; then
        echo "msg: 音樂播放中，先在 InkTunes 停止播放再用語音"
        return 1
    fi
    log "ensure_hfp: restart bluealsa with HFP/HSP"
    killall -q bluealsa
    sleep 1
    mark bluealsa
    start_bluealsa || { echo "msg: 藍牙音訊（bluealsa）重新啟動失敗"; return 1; }
    has_hfp || log "ensure_hfp: still no HFP (status: $(bluealsa-cli status 2>&1 | tr '\n' ' ' | cut -c1-200))"
    return 0
}

down() {
    [ -e "${STARTED}" ] || return 0
    if [ -e /tmp/inktunes-bt-started ] || [ -e /tmp/inktunes-play.pid ]; then
        log "down: InkTunes uses Bluetooth, left on"
        return 0
    fi
    log "down: $(tr '\n' ' ' <"${STARTED}")"
    grep -q '^bluealsa$' "${STARTED}" && killall -q bluealsa
    grep -q '^bluetoothd$' "${STARTED}" && killall -q bluetoothd
    if grep -q '^rfkill$' "${STARTED}"; then
        killall -q rtk_hciattach
        echo 0 >"${RFKILL}" 2>/dev/null
    fi
    grep -q '^ntx$' "${STARTED}" && grep -q '^rfkill$' "${STARTED}" && chip_power 0
    rm -f "${STARTED}"
}

paired_list() { # filter function name
    for MAC in $(bt_run "devices|2" | grep '^Device ' | grep -o -i -E '([0-9a-f]{2}:){5}[0-9a-f]{2}' | sort -u); do
        I="$(info "${MAC}")"
        echo "${I}" | grep -q "${TAB}Paired: yes" || continue
        echo "${I}" | "$1" || continue
        NAME="$(echo "${I}" | grep "${TAB}Name:" | head -n 1 | cut -d: -f2- | sed 's/^ //')"
        C=0
        echo "${I}" | grep -q "${TAB}Connected: yes" && C=1
        printf '%s\t%s\t%s\n' "${MAC}" "${C}" "${NAME:-${MAC}}"
    done
}

scan() {
    secs="${1:-12}"
    bt_run "scan on|${secs}" "devices|2" "scan off|1" >/tmp/chatgpt-scan.txt
    MACS="$(grep -o -i -E 'Device ([0-9a-f]{2}:){5}[0-9a-f]{2}' /tmp/chatgpt-scan.txt | cut -d' ' -f2 | sort -u | head -n 60)"
    [ -n "${MACS}" ] || { rm -f /tmp/chatgpt-scan.txt; log "scan: nothing"; return 0; }
    # one bluetoothctl for every "info" (one each took ~2 s a device: a classroom has dozens)
    for MAC in ${MACS}; do echo "info ${MAC}|0.4"; done >/tmp/chatgpt-scan.steps
    set --
    while read -r step; do set -- "$@" "${step}"; done </tmp/chatgpt-scan.steps
    bt_run "$@" "version|1" >/tmp/chatgpt-scan.txt
    log "scan: $(echo "${MACS}" | wc -l) devices"
    awk -v TAB="${TAB}" '
        function flush() {
            if (mac != "" && paired != "yes" && name != "") {
                keep = (icon ~ /^audio-/ || icon == "input-keyboard" || icon == "")
                if (!keep && name ~ /DJI|[Mm]ic/) { icon = "audio-input-microphone"; keep = 1 }
                if (keep) printf "%s%s%s%s%s\n", mac, TAB, (icon == "" ? "-" : icon), TAB, name
            }
            mac = ""; name = ""; icon = ""; paired = ""
        }
        /^Device ([0-9A-Fa-f][0-9A-Fa-f]:)+[0-9A-Fa-f][0-9A-Fa-f]/ { flush(); mac = $2; next }
        /^\tName: / { sub(/^\tName: /, ""); if (name == "") name = $0; next }
        /^\tIcon: / { sub(/^\tIcon: /, ""); icon = $0; next }
        /^\tPaired: / { sub(/^\tPaired: /, ""); paired = $0; next }
        END { flush() }
    ' /tmp/chatgpt-scan.txt
    rm -f /tmp/chatgpt-scan.txt /tmp/chatgpt-scan.steps
}

connect() {
    valid_mac "$1" || { echo "msg: 裝置位址不對"; return 1; }
    n=0
    while [ "${n}" -lt 3 ]; do
        R="$(bt_run "connect $1|8" "info $1|1")"
        log "connect $1: $(echo "${R}" | grep -o -E 'Connection successful|Failed to connect: [^ ]*' | head -n 1)"
        echo "${R}" | grep -q "${TAB}Connected: yes" && return 0
        n=$((n + 1))
    done
    echo "msg: 連不上。請確認裝置開著、沒有連著手機"
    return 1
}

pair() {
    valid_mac "$1" || { echo "msg: 裝置位址不對"; return 1; }
    R="$(bt_run "pairable on|1" "pair $1|12" "trust $1|2" "connect $1|8" "info $1|1")"
    log "pair $1: $(echo "${R}" | grep -o -E 'Pairing successful|Failed to pair: [^ ]*|Connection successful|Failed to connect: [^ ]*' | tr '\n' ' ')"
    echo "${R}" | grep -q "${TAB}Paired: yes" || { echo "msg: 配對失敗。請讓裝置進入配對模式再試"; return 1; }
    echo "${R}" | grep -q "${TAB}Connected: yes" && return 0
    connect "$1"
}

# A keyboard: legacy PIN pairing as InkVT's bt.sh v4 did it on this Sage (12/12, hereu CL-888). bluetoothd runs
# with -P autopair (up starts it so), agent KeyboardOnly answers "Enter PIN code" with PIN; the user types PIN + Enter
# on the keyboard. PIN is sent every 2 s because the prompt takes the next input line.
pairkbd() {
    valid_mac "$1" || { echo "msg: 裝置位址不對"; return 1; }
    PIN="${2:-1}"
    {
        echo "agent off"; sleep 1
        echo "agent KeyboardOnly"; sleep 1
        echo "default-agent"; sleep 1
        echo "pairable on"
        echo "remove $1"; sleep 2
        echo "scan on"; sleep 6
        echo "pair $1"
        i=0
        while [ "${i}" -lt 15 ]; do sleep 2; echo "${PIN}"; i=$((i + 1)); done
        echo "trust $1"; sleep 2
        echo "connect $1"; sleep 10
        echo "scan off"; sleep 1
        echo "info $1"; sleep 2
        echo quit
    } | btctl >/tmp/chatgpt-pairkbd.txt
    log "pairkbd $1: $(grep -o -E 'Pairing successful|Failed to pair: [^ ]*|Connection successful|Failed to connect: [^ ]*|Request PIN code|Enter PIN code' /tmp/chatgpt-pairkbd.txt | sort -u | tr '\n' ' ')"
    P="$(grep -c "${TAB}Paired: yes" /tmp/chatgpt-pairkbd.txt)"
    C="$(grep -c "${TAB}Connected: yes" /tmp/chatgpt-pairkbd.txt)"
    rm -f /tmp/chatgpt-pairkbd.txt
    [ "${P}" -gt 0 ] || { echo "msg: 鍵盤配對失敗：讓鍵盤藍燈快閃（配對模式）再試，看到提示後打 ${PIN} 再按 Enter"; return 1; }
    [ "${C}" -gt 0 ] && return 0
    connect "$1"
}

# Everything needed to tell why Bluetooth or a keyboard does not work, for /api/diag (no keys, no link keys).
diag() {
    echo "rfkill $(cat ${RFKILL} 2>/dev/null) hci [$(ls /sys/class/bluetooth 2>/dev/null | tr '\n' ' ')] bluetoothd $(pidof bluetoothd || echo -) bluealsa $(pidof bluealsa || echo -) rtk_hciattach $(pidof rtk_hciattach || echo -)"
    echo "bluetoothd args: $(tr '\0' ' ' </proc/$(pidof bluetoothd | cut -d' ' -f1)/cmdline 2>/dev/null)"
    echo "/dev/uhid $([ -e /dev/uhid ] && echo yes || echo no), hidp $([ -d /sys/module/hidp ] && echo yes || echo no), uhid $([ -d /sys/module/uhid ] && echo yes || echo no), hid_generic $([ -d /sys/module/hid_generic ] && echo yes || echo no)"
    [ -r /proc/config.gz ] && echo "kernel: $(zcat /proc/config.gz 2>/dev/null | grep -E '^CONFIG_(BT_HIDP|UHID|HID_GENERIC|INPUT_EVDEV)=' | tr '\n' ' ')"
    echo "--- input devices"
    grep -E '^(N: Name|H: Handlers|B: EV)=' /proc/bus/input/devices 2>/dev/null
    if pidof bluetoothd >/dev/null 2>&1; then
        echo "--- paired"
        for MAC in $(bt_run "devices|2" | grep '^Device ' | grep -o -i -E '([0-9a-f]{2}:){5}[0-9a-f]{2}' | sort -u | head -n 12); do
            info "${MAC}" | grep -E "^${TAB}(Name|Icon|Paired|Trusted|Connected):" | tr '\n' ' '
            echo " ${MAC}"
        done
    fi
    echo "--- bluealsa pcms"
    bluealsa-cli list-pcms 2>&1 | head -n 12
    echo "--- /tmp/chatgpt-bt.log"
    tail -n 60 "${LOG}" 2>/dev/null
    echo "--- /tmp/chatgpt-net.log"
    tail -n 25 /tmp/chatgpt-net.log 2>/dev/null
    echo "--- /tmp/chatgpt-voice.log"
    tail -n 40 /tmp/chatgpt-voice.log 2>/dev/null
    echo "--- /tmp/inktunes-bt.log"
    tail -n 15 /tmp/inktunes-bt.log 2>/dev/null
}

# The connected headset (or the one asked for, or the first paired one, connected now).
headset_mac() {
    if [ -n "$1" ] && valid_mac "$1"; then echo "$1"; return 0; fi
    L="$(paired_list is_audio)"
    M="$(echo "${L}" | awk -F"${TAB}" '$2 == "1" { print $1; exit }')"
    [ -n "${M}" ] || M="$(echo "${L}" | head -n 1 | cut -f1)"
    [ -n "${M}" ] && echo "${M}"
}

sco_pcms() { # mac with underscores
    for p in $(bluealsa-cli list-pcms 2>/dev/null); do
        case "${p}" in
        */dev_$1/hfp*/* | */dev_$1/hsp*/*) echo "${p}" ;;
        esac
    done
}

voicepcm() {
    UP="$(up)" || { echo "${UP}"; return 1; }
    ensure_hfp || return 1
    MAC="$(headset_mac "$1")"
    [ -n "${MAC}" ] || { echo "msg: 還沒有配對耳機：到「設定 → 語音 → 耳機」配對"; return 1; }
    U="$(echo "${MAC}" | tr ':a-f' '_A-F')"
    P="$(sco_pcms "${U}")"
    if [ -z "${P}" ]; then
        connect "${MAC}" >/dev/null 2>&1
        i=0
        while [ "${i}" -lt 8 ] && [ -z "${P}" ]; do sleep 1; P="$(sco_pcms "${U}")"; i=$((i + 1)); done
    fi
    MIC="$(echo "${P}" | grep '/source$' | head -n 1)"
    SPK="$(echo "${P}" | grep '/sink$' | head -n 1)"
    if [ -z "${MIC}" ]; then
        log "voicepcm: no sco pcm for ${MAC}; pcms: $(bluealsa-cli list-pcms 2>&1 | tr '\n' ' ' | cut -c1-300)"
        echo "msg: 耳機沒有提供麥克風（HFP）。請確認是有麥克風的藍牙耳機，關掉再開一次後重試"
        return 1
    fi
    INFO="$(bluealsa-cli info "${MIC}" 2>&1)"
    RATE="$(echo "${INFO}" | grep -i -E '^(Sampling|Rate)' | grep -o -E '[0-9]{4,6}' | head -n 1)"
    log "voicepcm: ${MIC} | $(echo "${INFO}" | grep -i -E 'codec|rate|sampling|transport' | tr '\n' ' ' | cut -c1-200)"
    echo "${MIC} ${SPK:--} ${RATE:-8000}"
}

# The A2DP output for reading aloud. Like InkTunes' Bt.output: when the earbuds are not connected (or came back
# from a Live call without their music profile), connect them and wait for it. (12/15: "沒有連著的耳機" right
# after the earbuds had been connected.)
pcm() {
    P="$(a2dp_pcms "$(echo "$1" | tr ':a-f' '_A-F')" | head -n 1)"
    if [ -z "${P}" ]; then
        MAC="$(headset_mac "$1")"
        [ -n "${MAC}" ] || { echo "msg: 還沒有配對耳機：到「設定 → 語音 → 耳機與麥克風」配對"; return 1; }
        U="$(echo "${MAC}" | tr ':a-f' '_A-F')"
        log "pcm: no A2DP for ${MAC}, connecting"
        info "${MAC}" | grep -q "${TAB}Connected: yes" || connect "${MAC}" >/dev/null 2>&1
        i=0
        while [ "${i}" -lt 5 ] && [ -z "${P}" ]; do sleep 1; P="$(a2dp_pcms "${U}" | head -n 1)"; i=$((i + 1)); done
        if [ -z "${P}" ]; then
            # connected without the music profile (left over from a call): ask for A2DP itself, then reconnect
            bt_run "connect ${MAC} 0000110b-0000-1000-8000-00805f9b34fb|6" >/dev/null
            P="$(a2dp_pcms "${U}" | head -n 1)"
        fi
        if [ -z "${P}" ]; then
            log "pcm: still no A2DP, reconnecting ${MAC}"
            bt_run "disconnect ${MAC}|3" >/dev/null
            connect "${MAC}" >/dev/null 2>&1
            i=0
            while [ "${i}" -lt 6 ] && [ -z "${P}" ]; do sleep 1; P="$(a2dp_pcms "${U}" | head -n 1)"; i=$((i + 1)); done
        fi
        [ -n "${P}" ] || { log "pcm: no A2DP; pcms: $(bluealsa-cli list-pcms 2>&1 | tr '\n' ' ' | cut -c1-300)"; echo "msg: 耳機連不上：確認耳機開著、沒有連著手機，再試一次"; return 1; }
        log "pcm: ${P}"
    fi
    RATE="$(bluealsa-cli info "${P}" 2>/dev/null | grep -i -E '^(Sampling|Rate)' | grep -o -E '[0-9]{4,6}' | head -n 1)"
    echo "${P} ${RATE:-44100}"
}

keyboards() {
    UP="$(up)" || { echo "${UP}"; return 1; }
    L="$(paired_list is_keyboard)"
    [ -n "${L}" ] || { echo "msg: 還沒有配對過的藍牙鍵盤：到「設定 → 耳機與麥克風」搜尋，點鍵盤配對"; return 1; }
    echo "${L}" | while IFS="${TAB}" read -r MAC C NAME; do
        if [ "${C}" != "1" ]; then
            bt_run "trust ${MAC}|1" "connect ${MAC}|8" >/dev/null
            info "${MAC}" | grep -q "${TAB}Connected: yes" && C=1
        fi
        printf '%s\t%s\t%s\n' "${MAC}" "${C}" "${NAME}"
    done
}

status() {
    if ! pidof bluetoothd >/dev/null 2>&1; then echo "藍牙關閉"; return 0; fi
    H="$(paired_list is_audio | awk -F"${TAB}" '$2 == "1" { print $3; exit }')"
    if [ -n "${H}" ]; then
        if has_hfp; then echo "已連線：${H}"; else echo "已連線：${H}（尚未啟用麥克風）"; fi
    else
        echo "沒有連著的耳機"
    fi
}

cmd="$1"
[ $# -gt 0 ] && shift
case "${cmd}" in
up) up ;;
down) down ;;
headsets) UP="$(up)" || { echo "${UP}"; exit 1; }; paired_list is_audio ;;
scan) UP="$(up)" || { echo "${UP}"; exit 1; }; scan "$@" ;;
pairkbd) UP="$(up)" || { echo "${UP}"; exit 1; }; pairkbd "$@" ;;
diag) diag ;;
pair) UP="$(up)" || { echo "${UP}"; exit 1; }; pair "$@" ;;
connect) UP="$(up)" || { echo "${UP}"; exit 1; }; connect "$@" ;;
disconnect) bt_run "disconnect $1|3" >/dev/null ;;
voicepcm) voicepcm "$@" ;;
pcm) UP="$(up)" || { echo "${UP}"; exit 1; }; pcm "$@" ;;
keyboards) keyboards ;;
status) status ;;
*) echo "usage: bt.sh up|down|headsets|scan|pair|pairkbd|connect|disconnect|voicepcm|pcm|keyboards|status|diag"; exit 2 ;;
esac
