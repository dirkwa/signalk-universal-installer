#!/usr/bin/env bash
# Verifies installer/linux/signalk-kiosk.tmpl without a display, root or a
# running server.
#
#   1. Monitor scan against a fake sysfs tree, including the EDID name decode,
#      and the warnings for a mode over the GPU's 4096 px and for a connector
#      forced on by video= in the kernel command line.
#   2. Touchscreen detection against a stubbed udevadm.
#   3. The rendered unit, PAM stack and user-slice drop-in carry the lines the
#      kiosk depends on (seat session on tty1, getty conflict, the low CPU
#      weight).
#      The screen watch, run against a fake sysfs and stubbed i2ctransfer and
#      pkill: pauses the browser once a monitor that answered DDC/CI stays
#      silent, resumes it on the next answer, never pauses for a monitor that
#      has never answered, and remembers a monitor that answered across a
#      restart by its connector and EDID.
#   4. The rendered launcher: waits for the server, clears the crash marker a
#      hard power-off leaves, adds touch flags only when a touchscreen exists,
#      starts the browser anyway once the wait runs out, and with token sign-in
#      starts it on a private start page instead of passing the token on the
#      command line.
#      The frame-metrics watch, run against a fake /proc and a browser stub
#      that answers DevTools commands on fds 3 and 4: hides the page behind a
#      black tab when the busiest Compositor thread averages 25% of a core over
#      10 minutes, closes that tab even when the reply to opening it is lost,
#      after a pause in the middle, and at the next sample when closing it got
#      no reply, waits 6 hours when the hide does not halve the load and starts
#      its samples afresh after that, ignores other threads and shorter peaks,
#      starts no hide while the browser is paused, and starts the browser
#      without the pipe from the version that has the Chromium bug fixed.
#   5. enable/disable end to end in a temp root, with every system command and
#      the Signal K server stubbed: packages, the kiosk's Signal K user and its
#      token, signalk-autologin installed or switched to token sign-in only, the
#      display manager disabled — and disable putting all of it back. Each
#      branch of the sign-in setup starts from a fresh box. App Dock's app
#      list gets RPI Manager before Settings when it is installed.
#   6. Both uninstall paths refuse to run while the kiosk is enabled, before
#      they stop the server that `kiosk disable` needs.
#
# Runs on a hermetic PATH (stubs + symlinks to the few real tools the helper
# needs). CI runners ship Chrome and Chromium, and a real browser found on PATH
# would silently skip the install path under test.
#
# Run from the repo root.

set -euo pipefail

TMPL="${TMPL:-installer/linux/signalk-kiosk.tmpl}"
if [[ ! -f "$TMPL" ]]; then
    echo "[ERR] $TMPL not found (run from repo root)" >&2
    exit 2
fi
TMPL="$(cd "$(dirname "$TMPL")" && pwd)/$(basename "$TMPL")"

fail=0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

ok()   { echo "  [OK]   $1"; }
miss() { echo "  [MISS] $1"; fail=1; }

# A token in the shape signalk-generate-token prints.
JWT="eyJhbGciOiJIUzI1NiJ9.eyJpZCI6InNpZ25hbGsta2lvc2sifQ.c2lnbmF0dXJl"

# ── hermetic PATH ─────────────────────────────────────────────────────────
sysbin="$tmp/sysbin"
mkdir -p "$sysbin"
for t in bash sh cat sed grep head tail tr od mktemp rm rmdir install mkdir mv \
         readlink basename dirname env jq printf sort uname cut wc touch chmod ln sha256sum \
         sleep mkfifo getconf; do
    real=$(command -v "$t") || { echo "[ERR] test needs $t" >&2; exit 2; }
    ln -s "$real" "$sysbin/$t"
done

# ── 1. monitors ───────────────────────────────────────────────────────────
echo "monitor scan"
sysfs="$tmp/sys"
drm="$sysfs/class/drm"
mkdir -p "$drm/card0-HDMI-A-1" "$drm/card0-HDMI-A-2" "$drm/card1-DSI-1"
echo connected    >"$drm/card0-HDMI-A-1/status"
printf '1920x1080\n1280x720\n' >"$drm/card0-HDMI-A-1/modes"
echo disconnected >"$drm/card0-HDMI-A-2/status"
: >"$drm/card0-HDMI-A-2/modes"
echo connected    >"$drm/card1-DSI-1/status"
echo 720x1280     >"$drm/card1-DSI-1/modes"
: >"$drm/card1-DSI-1/edid"

# A 128-byte EDID: header, a timing descriptor at 54 that must be skipped, and
# the monitor-name descriptor (tag 0xFC) at 72.
{
    printf '\x00\xff\xff\xff\xff\xff\xff\x00'
    head -c 46 /dev/zero
    printf '\x02\x3a\x80\x18\x71\x38\x2d\x40\x58\x2c\x45\x00\x00\x00\x00\x00\x00\x1e'
    printf '\x00\x00\x00\xfc\x00DELL U2415\x0a\x20\x20'
    head -c 36 /dev/zero
    head -c 2 /dev/zero
} >"$drm/card0-HDMI-A-1/edid"

scan=$(PATH="$sysbin" KIOSK_SYSFS="$sysfs" bash -c ". '$TMPL'; scan_monitors")
if grep -qx $'HDMI-A-1\tconnected\t1920x1080\tDELL U2415' <<<"$scan"; then
    ok "connected monitor with its preferred mode and EDID name"
else
    miss "HDMI-A-1 line wrong: $(tr '\n' '|' <<<"$scan")"
fi
if grep -qx $'HDMI-A-2\tdisconnected\t-\t-' <<<"$scan"; then
    ok "disconnected connector listed without a mode"
else
    miss "HDMI-A-2 line wrong: $(tr '\n' '|' <<<"$scan")"
fi
if grep -qx $'DSI-1\tconnected\t720x1280\t-' <<<"$scan"; then
    ok "empty EDID (virtual/DSI output) gives no name, no error"
else
    miss "DSI-1 line wrong: $(tr '\n' '|' <<<"$scan")"
fi

echo "monitor warnings"
cmdline="$tmp/cmdline"
echo 'console=tty1 video=HDMI-A-1:1920x1080@60D,margin_left=40 video=HDMI-A-2:1280x720@60 quiet *' >"$cmdline"
warn=$(printf '%s\n' $'HDMI-A-1\tconnected\t1920x1080\t-' $'HDMI-A-2\tconnected\t5120x1440\tLG ULTRAWIDE' \
           $'DSI-1\tdisconnected\t5120x1440\t-' \
       | PATH="$sysbin" KIOSK_CMDLINE="$cmdline" bash -c ". '$TMPL'; monitor_warnings")
if grep -q '^  HDMI-A-1: forced on by video=HDMI-A-1:1920x1080@60D,margin_left=40 ' <<<"$warn"; then
    ok "connector forced on with video=...D (options after a comma) is reported"
else
    miss "forced connector not reported: $(tr '\n' '|' <<<"$warn")"
fi
if grep -q '^  HDMI-A-2: 5120x1440 is larger than 4096 px' <<<"$warn"; then
    ok "mode wider than 4096 px is reported"
else
    miss "wide mode not reported: $(tr '\n' '|' <<<"$warn")"
fi
if [[ $(wc -l <<<"$warn") -eq 2 ]]; then
    ok "no warning for a video= without D, a 1080p mode or a disconnected output"
else
    miss "unexpected warnings: $(tr '\n' '|' <<<"$warn")"
fi

# video=<mode>D without a connector forces every connector that has no entry
# of its own.
cmdline_any="$tmp/cmdline-any"
echo 'video=HDMI-A-2:1280x720@60 video=1920x1080@60D quiet' >"$cmdline_any"
warn_any=$(printf '%s\n' $'HDMI-A-1\tconnected\t1920x1080\t-' $'HDMI-A-2\tconnected\t1280x720\t-' \
       | PATH="$sysbin" KIOSK_CMDLINE="$cmdline_any" bash -c ". '$TMPL'; monitor_warnings")
if [[ "$warn_any" == '  HDMI-A-1: forced on by video=1920x1080@60D in the kernel command line; it shows as connected even with nothing plugged in' ]]; then
    ok "video=<mode>D without a connector is reported for connectors without their own entry"
else
    miss "connectorless video= warnings: $(tr '\n' '|' <<<"$warn_any")"
fi

gpu_max=$(sed -n 's/^GPU_MAX_PX=//p' "$TMPL")
if [[ -n "$gpu_max" ]] && [[ $(grep -c "$gpu_max px" "${KIOSK_DOC:-docs/kiosk.md}") -ge 2 ]]; then
    ok "docs/kiosk.md states the ${gpu_max} px limit the template checks"
else
    miss "docs/kiosk.md does not state the template's GPU limit (${gpu_max:-unset} px)"
fi

# ── 2. touchscreens ───────────────────────────────────────────────────────
echo "touchscreen detection"
stubs="$tmp/stubs"
mkdir -p "$stubs" "$tmp/dev/input" "$sysfs/class/input/event0/device" "$sysfs/class/input/event3/device"
: >"$tmp/dev/input/event0"
: >"$tmp/dev/input/event3"
echo "AT keyboard"                  >"$sysfs/class/input/event0/device/name"
echo "Raspberry Pi Touch Display 2" >"$sysfs/class/input/event3/device/name"
cat >"$stubs/udevadm" <<'EOF'
#!/bin/bash
for a in "$@"; do case "$a" in --name=*) dev="${a#--name=}" ;; esac; done
case "${dev##*/}" in
    event0) printf 'ID_INPUT=1\nID_INPUT_KEYBOARD=1\n' ;;
    event3) printf 'ID_INPUT=1\nID_INPUT_TOUCHSCREEN=1\n' ;;
esac
EOF
chmod +x "$stubs/udevadm"

touch_out=$(PATH="$stubs:$sysbin" KIOSK_SYSFS="$sysfs" KIOSK_DEV_INPUT="$tmp/dev/input" \
    bash -c ". '$TMPL'; detect_touchscreens")
if [[ "$touch_out" == $'event3\tRaspberry Pi Touch Display 2' ]]; then
    ok "only the touchscreen is reported, with its name"
else
    miss "touch detection: $(tr '\n' '|' <<<"$touch_out")"
fi

# ── 3. rendered files ─────────────────────────────────────────────────────
echo "rendered unit, PAM stack and user-slice drop-in"
unit=$(PATH="$sysbin" KIOSK_CAGE="$tmp/no-cage" KIOSK_CMDLINE=/dev/null bash -c ". '$TMPL'; render_unit")
for want in 'User=signalk-kiosk' 'PAMName=signalk-kiosk' 'TTYPath=/dev/tty1' \
            'Conflicts=getty@tty1.service' \
            'ExecStart=/usr/bin/cage -s -d -m last -- /usr/local/lib/signalk-kiosk/browser' \
            'Restart=always' 'WantedBy=multi-user.target'; do
    if grep -qxF "$want" <<<"$unit"; then
        ok "unit: $want"
    else
        miss "unit lacks: $want"
    fi
done
# cage 0.1.4 crashes on -m last; the unit leaves it out there.
for v in 0.1.4 0.1.5; do
    mkdir -p "$tmp/cage-$v"
    printf '#!/bin/sh\necho "Cage version %s"\n' "$v" >"$tmp/cage-$v/cage"
    chmod +x "$tmp/cage-$v/cage"
done
unit_old=$(PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.4/cage" KIOSK_CMDLINE=/dev/null bash -c ". '$TMPL'; render_unit")
if grep -qxF 'ExecStart=/usr/bin/cage -s -d -- /usr/local/lib/signalk-kiosk/browser' <<<"$unit_old"; then
    ok "unit: no -m last with cage 0.1.4"
else
    miss "cage 0.1.4 unit: $(grep '^ExecStart=' <<<"$unit_old")"
fi
unit_new=$(PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.5/cage" KIOSK_CMDLINE=/dev/null bash -c ". '$TMPL'; render_unit")
if grep -qxF 'ExecStart=/usr/bin/cage -s -d -m last -- /usr/local/lib/signalk-kiosk/browser' <<<"$unit_new"; then
    ok "unit: -m last with cage 0.1.5"
else
    miss "cage 0.1.5 unit: $(grep '^ExecStart=' <<<"$unit_new")"
fi
# A connector forced on may be the output cage receives last.
unit_forced=$(PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.5/cage" KIOSK_CMDLINE="$cmdline" bash -c ". '$TMPL'; render_unit")
if grep -qxF 'ExecStart=/usr/bin/cage -s -d -- /usr/local/lib/signalk-kiosk/browser' <<<"$unit_forced"; then
    ok "unit: no -m last while video=...D forces a connector on"
else
    miss "forced-connector unit: $(grep '^ExecStart=' <<<"$unit_forced")"
fi
unit_any=$(PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.5/cage" KIOSK_CMDLINE="$cmdline_any" bash -c ". '$TMPL'; render_unit")
if grep -qxF 'ExecStart=/usr/bin/cage -s -d -- /usr/local/lib/signalk-kiosk/browser' <<<"$unit_any"; then
    ok "unit: no -m last while video=<mode>D forces connectors on"
else
    miss "connectorless forced unit: $(grep '^ExecStart=' <<<"$unit_any")"
fi
# scan reports what the installed unit does, not what enable would write now.
spanroot="$tmp/spanroot"
mkdir -p "$spanroot/etc/systemd/system"
printf '%s\n' "$unit_old" >"$spanroot/etc/systemd/system/signalk-kiosk.service"
if PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.5/cage" KIOSK_ROOT="$spanroot" bash -c ". '$TMPL'; kiosk_spans_outputs"; then
    ok "an installed unit without -m last spans the outputs"
else
    miss "an installed unit without -m last reported as one output"
fi
printf '%s\n' "$unit_new" >"$spanroot/etc/systemd/system/signalk-kiosk.service"
if ! PATH="$sysbin" KIOSK_CAGE="$tmp/cage-0.1.4/cage" KIOSK_ROOT="$spanroot" bash -c ". '$TMPL'; kiosk_spans_outputs"; then
    ok "an installed unit with -m last shows one output"
else
    miss "an installed unit with -m last reported as spanning"
fi
# Before enable on a box without cage, the version enable installs decides.
mkdir -p "$tmp/emptyroot"
scan_pre=$(PATH="$sysbin" KIOSK_CAGE="$tmp/no-cage" KIOSK_ROOT="$tmp/emptyroot" KIOSK_CMDLINE=/dev/null bash -c \
    ". '$TMPL'; scan_monitors() { printf '%s\\n' \$'HDMI-A-1\\tconnected\\t1920x1080\\t-' \$'HDMI-A-2\\tconnected\\t1920x1080\\t-'; }; detect_touchscreens() { :; }; print_scan")
if grep -qF '(2 connected — the browser will show on the one cage finds last with cage 0.1.5 or newer, and span all of them with an older cage; leave only the one to use connected)' <<<"$scan_pre"; then
    ok "scan before cage is installed names both outcomes"
else
    miss "scan before cage: $(tr '\n' '|' <<<"$scan_pre")"
fi
# The kiosk's processes leave the unit's cgroup for the kiosk user's slice,
# so a Slice= here would weight an empty cgroup.
if grep -q '^Slice=' <<<"$unit"; then
    miss "unit sets a slice its processes never run in: $(grep '^Slice=' <<<"$unit")"
else
    ok "unit: no Slice= (the processes run in the kiosk user's slice)"
fi
pam=$(PATH="$sysbin" bash -c ". '$TMPL'; render_pam")
if grep -qE '^session +required +pam_systemd\.so class=user type=wayland$' <<<"$pam"; then
    ok "PAM: pam_systemd registers a user-class seat session"
else
    miss "PAM stack lacks the pam_systemd session line"
fi
slice=$(PATH="$sysbin" bash -c ". '$TMPL'; render_user_slice_dropin")
if grep -qxF '[Slice]' <<<"$slice" && grep -qxF 'CPUWeight=50' <<<"$slice"; then
    ok "user-slice drop-in: CPUWeight below the default 100 of the server's user slice"
else
    miss "user-slice drop-in lacks [Slice] CPUWeight=50"
fi
rule=$(PATH="$sysbin" bash -c ". '$TMPL'; render_udev_rule")
if grep -qxF 'ACTION!="remove", SUBSYSTEM=="input", ATTRS{name}=="vc4-hdmi-[0-9]", ENV{ID_INPUT_POINTINGSTICK}=""' <<<"$rule"; then
    ok "udev rule: the Pi's HDMI-CEC inputs lose their pointer tag"
else
    miss "udev rule lacks the vc4-hdmi pointer-tag line"
fi

# ── 3a. screen watch ──────────────────────────────────────────────────────
echo "screen watch"
unit=$(PATH="$sysbin" bash -c ". '$TMPL'; render_screen_unit")
for want in 'BindsTo=signalk-kiosk.service' 'PartOf=signalk-kiosk.service' \
            'ExecStart=/usr/local/lib/signalk-kiosk/screen-watch' \
            'ExecStopPost=/usr/local/lib/signalk-kiosk/screen-watch resume' \
            'WantedBy=signalk-kiosk.service'; do
    if grep -qxF "$want" <<<"$unit"; then
        ok "screen unit: $want"
    else
        miss "screen unit lacks: $want"
    fi
done
watch="$tmp/screen-watch"
PATH="$sysbin" bash -c ". '$TMPL'; render_screen_watch" >"$watch"
wsys="$tmp/wsys"
wstubs="$tmp/wstubs"
wstate="$tmp/wstate"
mkdir -p "$wstubs"
# Answers on DDC bus N as line <round> of $WSTATE/plan-N says, or of
# $WSTATE/plan without one (y or n); the round is counted by the watch's own
# sleep between checks (7s in the tests), which also writes a new EDID when
# $WSTATE/swap says "<round> <edid file> <content>".
cat >"$wstubs/i2ctransfer" <<'EOF'
#!/bin/bash
round=$(cat "$WSTATE/round")
plan="$WSTATE/plan-$2"
[[ -f "$plan" ]] || plan="$WSTATE/plan"
[[ "$(sed -n "${round}p" "$plan")" == y ]]
EOF
cat >"$wstubs/sleep" <<'EOF'
#!/bin/bash
[[ "$1" == 7 ]] || exit 0
round=$(( $(cat "$WSTATE/round") + 1 ))
echo "$round" >"$WSTATE/round"
if [[ -f "$WSTATE/swap" ]]; then
    while read -r at file content; do
        [[ "$at" == "$round" ]] && printf '%s' "$content" >"$file"
    done <"$WSTATE/swap"
fi
exit 0
EOF
cat >"$wstubs/pkill" <<'EOF'
#!/bin/bash
echo "$(cat "$WSTATE/round") pkill $*" >>"$WSTATE/signals"
EOF
cat >"$wstubs/systemctl" <<'EOF'
#!/bin/bash
echo "$(cat "$WSTATE/round") systemctl $*" >>"$WSTATE/signals"
EOF
chmod +x "$wstubs"/*

wmemory="$tmp/wmemory"
# run_watch <plan, one y/n per round> [connected]: the watch over one HDMI
# connector (on DDC bus 14), connected unless the second argument is "no".
# The monitor's EDID is "EDID-$WEDID" (A by default). The watch's memory of
# monitors that answered starts empty unless WKEEP=1 keeps the last run's.
# WSECOND=<plan> adds a second monitor, HDMI-A-2 on bus 15 with EDID
# "EDID-C", answering as that plan says; WSWAP="<round> <content>" gives the
# first connector a new EDID from that round on. WCARD names the DRM card
# (card1 by default), which a Pi may number differently after a reboot.
# WENABLED writes the first connector's enabled file (none without it) and
# the second's as WENABLED2 says (enabled by default); WENABLE_AT="<round>
# <content>" rewrites the first one's from that round on, and a comma
# separates several such entries. WGAP sets the
# watch's KIOSK_SCREEN_RESTART_GAP (600 by default).
run_watch() {
    rm -rf "$wsys" "$wstate"
    [[ "${WKEEP:-}" == 1 ]] || rm -rf "$wmemory"
    mkdir -p "$wsys/class/drm/${WCARD:-card1}-HDMI-A-1" "$wstate"
    printf 'EDID-%s' "${WEDID:-A}" >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-1/edid"
    if [[ -n "${WSECOND:-}" ]]; then
        mkdir -p "$wsys/class/drm/${WCARD:-card1}-HDMI-A-2"
        echo connected >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-2/status"
        printf 'EDID-C' >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-2/edid"
        ln -s ../../../../devices/platform/soc/107d508280.i2c/i2c-15 "$wsys/class/drm/${WCARD:-card1}-HDMI-A-2/ddc"
        tr ' ' '\n' <<<"$WSECOND" >"$wstate/plan-15"
    fi
    if [[ -n "${WSWAP:-}" ]]; then
        echo "${WSWAP%% *} $wsys/class/drm/${WCARD:-card1}-HDMI-A-1/edid ${WSWAP#* }" >>"$wstate/swap"
    fi
    if [[ -n "${WENABLED:-}" ]]; then
        echo "$WENABLED" >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-1/enabled"
        if [[ -n "${WSECOND:-}" ]]; then
            echo "${WENABLED2:-enabled}" >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-2/enabled"
        fi
    fi
    if [[ -n "${WENABLE_AT:-}" ]]; then
        local entries entry
        IFS=, read -ra entries <<<"$WENABLE_AT"
        for entry in "${entries[@]}"; do
            echo "${entry%% *} $wsys/class/drm/${WCARD:-card1}-HDMI-A-1/enabled ${entry#* }" >>"$wstate/swap"
        done
    fi
    if [[ "${2:-yes}" == no ]]; then
        echo disconnected >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-1/status"
    else
        echo connected >"$wsys/class/drm/${WCARD:-card1}-HDMI-A-1/status"
    fi
    ln -s ../../../../devices/platform/soc/107d508280.i2c/i2c-14 "$wsys/class/drm/${WCARD:-card1}-HDMI-A-1/ddc"
    tr ' ' '\n' <<<"$1" >"$wstate/plan"
    echo 1 >"$wstate/round"
    : >"$wstate/signals"
    PATH="$wstubs:$sysbin" WSTATE="$wstate" KIOSK_SYSFS="$wsys" KIOSK_SCREEN_STEP=7 \
        KIOSK_SCREEN_MEMORY="$wmemory/answered" KIOSK_SCREEN_RESTART_GAP="${WGAP:-600}" \
        KIOSK_SCREEN_ROUNDS=$(wc -w <<<"$1") bash "$watch" >"$wstate/out" 2>&1
    tr '\n' '|' <"$wstate/signals"
}
p='-u signalk-kiosk -x chromium|chrome|chromium-browse'
got=$(run_watch "y y n n n n y")
if [[ "$got" == "1 pkill -CONT $p|5 pkill -STOP $p|6 pkill -STOP $p|7 pkill -CONT $p|" ]]; then
    ok "pauses the browser on the third silent check, resumes on the first answer"
else
    miss "monitor switched off and on: $got"
fi
got=$(run_watch "n n n n n")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "a monitor that has never answered DDC never pauses the browser"
else
    miss "monitor without DDC: $got"
fi
got=$(run_watch "n n n n" no)
if [[ "$got" == "1 pkill -CONT $p|3 pkill -STOP $p|4 pkill -STOP $p|" ]]; then
    ok "nothing connected: the browser is paused"
else
    miss "nothing connected: $got"
fi
run_watch "y y y" >/dev/null
if [[ "$(wc -l <"$wmemory/answered" 2>/dev/null)" == 1 ]]; then
    ok "a monitor that answers is remembered, written once"
else
    miss "memory after three answers: $(tr '\n' '|' 2>/dev/null <"$wmemory/answered")"
fi
got=$(WKEEP=1 run_watch "n n n n")
if [[ "$got" == "1 pkill -CONT $p|3 pkill -STOP $p|4 pkill -STOP $p|" ]]; then
    ok "a remembered monitor off since the watch restarted pauses the browser"
else
    miss "remembered monitor, silent after a restart: $got"
fi
if [[ "$(cat "$wmemory/answered" 2>/dev/null)" =~ ^HDMI-A-1:[0-9a-f]{16}$ ]]; then
    ok "the memory names the connector without its DRM card"
else
    miss "memory line: $(tr '\n' '|' 2>/dev/null <"$wmemory/answered")"
fi
got=$(WKEEP=1 WCARD=card0 run_watch "n n n n")
if [[ "$got" == "1 pkill -CONT $p|3 pkill -STOP $p|4 pkill -STOP $p|" ]]; then
    ok "a remembered monitor is recognised when its DRM card is numbered differently"
else
    miss "remembered monitor on card0 after card1: $got"
fi
got=$(WKEEP=1 WEDID=B run_watch "n n n n")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "another monitor on the remembered connector counts as never answered"
else
    miss "another monitor on the same connector: $got"
fi
got=$(WSWAP="2 EDID-B" run_watch "y n n n n")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "a monitor without DDC/CI plugged in where one answered keeps the browser running"
else
    miss "monitor swapped on a connector that answered: $got"
fi
got=$(WSECOND="y n n n n" run_watch "y n n n n")
if [[ "$got" == "1 pkill -CONT $p|4 pkill -STOP $p|5 pkill -STOP $p|" ]]; then
    ok "two monitors that answered together, both switched off: the browser is paused"
else
    miss "two monitors, both off: $got"
fi
r='systemctl --no-block restart signalk-kiosk.service'
got=$(WENABLED=disabled WGAP=0 run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|6 $r|" ]]; then
    ok "monitor connected, no output enabled: the kiosk is restarted at the sixth check"
else
    miss "no output enabled for 7 checks: $got"
fi
if grep -qF 'cage-kiosk/cage/issues/550' "$wstate/out"; then
    ok "the restart is logged with the cage issue"
else
    miss "restart log: $(cat "$wstate/out")"
fi
got=$(WENABLED=disabled WENABLE_AT="6 enabled" WGAP=0 run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "an output enabled at the sixth check keeps the kiosk running"
else
    miss "output enabled after 5 checks: $got"
fi
got=$(WENABLED=disabled WENABLE_AT="4 enabled,5 disabled" WGAP=0 run_watch "y y y y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|10 $r|" ]]; then
    ok "an output enabled for one check starts the count of checks without one afresh"
else
    miss "output enabled at the fourth check only: $got"
fi
got=$(WENABLED=enabled WGAP=0 run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "an enabled output keeps the kiosk running"
else
    miss "output enabled: $got"
fi
got=$(WENABLED=disabled WSECOND="y y y y y y y" WGAP=0 run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "one of two monitors enabled (-m last): the kiosk keeps running"
else
    miss "two monitors, one enabled: $got"
fi
got=$(WGAP=0 run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "no enabled file to read: the kiosk keeps running"
else
    miss "no enabled file: $got"
fi
got=$(WENABLED=disabled WGAP=0 run_watch "n n n n n n n" no)
if [[ "$got" != *systemctl* ]]; then
    ok "nothing connected: the kiosk is not restarted"
else
    miss "nothing connected, no output enabled: $got"
fi
got=$(WENABLED=disabled run_watch "y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|" ]]; then
    ok "no restart before the watch has run for the restart gap"
else
    miss "no output enabled, default gap: $got"
fi
got=$(WENABLED=disabled WGAP=56 run_watch "y y y y y y y y y y y y y y y y y y")
if [[ "$got" == "1 pkill -CONT $p|9 $r|17 $r|" ]]; then
    ok "restarts wait out the restart gap from the start and after each restart"
else
    miss "no output enabled for 18 checks, 56s gap: $got"
fi
kiosk_unit=$(PATH="$sysbin" bash -c ". '$TMPL'; echo \"\$KIOSK_UNIT\"")
if grep -qF "systemctl --no-block restart $kiosk_unit" "$watch"; then
    ok "the watch restarts \$KIOSK_UNIT ($kiosk_unit)"
else
    miss "the watch restarts another unit than \$KIOSK_UNIT ($kiosk_unit)"
fi
state_dir=$(PATH="$sysbin" bash -c ". '$TMPL'; echo \"\$SCREEN_STATE\"")
if grep -qF "MEMORY=\"\${KIOSK_SCREEN_MEMORY:-$state_dir/answered}\"" "$watch"; then
    ok "the watch keeps its memory under \$SCREEN_STATE ($state_dir)"
else
    miss "the watch's memory path differs from \$SCREEN_STATE ($state_dir)"
fi
rm -rf "$wstate"; mkdir -p "$wstate"; echo 1 >"$wstate/round"
PATH="$wstubs:$sysbin" WSTATE="$wstate" bash "$watch" resume
if [[ "$(cat "$wstate/signals" 2>/dev/null)" == "1 pkill -CONT $p" ]]; then
    ok "resume continues the browser once and exits"
else
    miss "resume: $(cat "$wstate/signals" 2>/dev/null)"
fi

# ── 3b. URL resolution ────────────────────────────────────────────────────
echo "URL resolution"
check_url() {
    local got
    got=$(PATH="$sysbin" bash -c ". '$TMPL'; resolve_url \"\$1\" http://127.0.0.1:80" _ "$1")
    if [[ "$got" == "$2" ]]; then
        ok "$3"
    else
        miss "$3: got '$got'"
    fi
}
check_url / "http://127.0.0.1:80/" "the server's landing page"
check_url /@signalk/app-dock/ "http://127.0.0.1:80/@signalk/app-dock/" "a path on this server"
check_url @signalk/app-dock/ "http://127.0.0.1:80/@signalk/app-dock/" "a path without the leading slash"
check_url https://example.test/x "https://example.test/x" "a full URL is used as given"
check_url http://localhost/@signalk/freeboard-sk/ "http://127.0.0.1:80/@signalk/freeboard-sk/" \
    "this server spelled localhost, no port: rewritten onto the base"
check_url http://127.0.0.1:80 "http://127.0.0.1:80/" "this server's bare origin: its landing page"
check_url "http://[::1]:80/app/" "http://127.0.0.1:80/app/" "this server over IPv6 loopback"
check_url HTTP://LOCALHOST/app/ "http://127.0.0.1:80/app/" "this server with scheme and host in capitals"
check_url http://127.0.0.1:3000/app "http://127.0.0.1:3000/app" "another port on this host is another server"

# ── 4. the launcher ───────────────────────────────────────────────────────
echo "launcher"
launcher="$tmp/browser-launcher"
PATH="$sysbin" bash -c ". '$TMPL'; render_launcher" >"$launcher"
chmod +x "$launcher"
if PATH="$sysbin" bash -n "$launcher"; then
    ok "launcher parses"
else
    miss "launcher has a syntax error"
fi

lbin="$tmp/lbin"
mkdir -p "$lbin"
cp "$stubs/udevadm" "$lbin/udevadm"
# Fails until $tmp/server-up exists, like a server still starting. Prints what
# the launcher asks for, "<status> <redirect target>": with $tmp/tls the answer
# of a server with TLS enabled, with $tmp/redirect-http a redirect that is not.
cat >"$lbin/curl" <<EOF
#!/bin/bash
printf '%s\n' "\${@: -1}" >"$tmp/probe-url"
if [[ -e "$tmp/server-up" ]]; then
    if [[ -e "$tmp/tls" ]]; then printf '302 https://127.0.0.1:443/signalk'
    elif [[ -e "$tmp/redirect-http" ]]; then printf '301 http://127.0.0.1:80/signalk/'
    else printf '200 '; fi
    exit 0
fi
echo x >>"$tmp/probes"
printf '000 '
exit 7
EOF
cat >"$lbin/sleep" <<EOF
#!/bin/bash
# The third wait "finds" the server up.
n=\$(wc -l <"$tmp/probes" 2>/dev/null || echo 0)
(( n >= 3 )) && : >"$tmp/server-up"
exit 0
EOF
cat >"$lbin/fakebrowser" <<EOF
#!/bin/bash
printf '%s\n' "\$@" >"$tmp/browser-args"
EOF
chmod +x "$lbin/curl" "$lbin/sleep" "$lbin/fakebrowser"
cat >"$tmp/kiosk.conf" <<EOF
KIOSK_URL=http://127.0.0.1:80/@signalk/app-dock/
KIOSK_BROWSER=$lbin/fakebrowser
KIOSK_BASE=http://127.0.0.1:80
KIOSK_SIGNIN=none
EOF
sed 's/^KIOSK_SIGNIN=none$/KIOSK_SIGNIN=token/' "$tmp/kiosk.conf" >"$tmp/kiosk-token.conf"
# A page whose path carries the characters URLSearchParams splits or decodes on.
cat >"$tmp/kiosk-next.conf" <<EOF
KIOSK_URL=http://127.0.0.1:80/app/?a=1&b=é#x
KIOSK_BROWSER=$lbin/fakebrowser
KIOSK_BASE=http://127.0.0.1:80
KIOSK_SIGNIN=token
EOF
printf '%s\n' "$JWT" >"$tmp/kiosk.token"
profile="$tmp/profile"
mkdir -p "$profile/Default"
printf '{"profile":{"exit_type":"Crashed","exited_cleanly":false,"name":"x"}}' >"$profile/Default/Preferences"

# run_launcher <input dir> <wait step> [conf] [token file]
run_launcher() {
    rm -f "$tmp/browser-args"
    PATH="$lbin:$sysbin" HOME="$tmp" KIOSK_CONF="${3:-$tmp/kiosk.conf}" \
        KIOSK_TOKEN_FILE="${4:-$tmp/kiosk.token}" KIOSK_PROFILE="$profile" \
        KIOSK_SYSFS="$sysfs" KIOSK_DEV_INPUT="$1" KIOSK_WAIT_STEP="$2" "$launcher" 2>/dev/null
}

rm -f "$tmp/server-up" "$tmp/probes"
run_launcher "$tmp/dev/input" 2
if [[ -f "$tmp/server-up" && "$(wc -l <"$tmp/probes")" -ge 3 ]]; then
    ok "waits for the server before starting the browser"
else
    miss "did not wait for the server (probes: $({ wc -l <"$tmp/probes"; } 2>/dev/null || echo 0))"
fi
if [[ "$(cat "$tmp/probe-url" 2>/dev/null)" == http://127.0.0.1:80/signalk ]]; then
    ok "probes the server's /signalk endpoint"
else
    miss "probe URL: $(cat "$tmp/probe-url" 2>/dev/null)"
fi
args=$(cat "$tmp/browser-args" 2>/dev/null || true)
if grep -qx -- '--kiosk' <<<"$args"; then
    ok "browser started with --kiosk"
else
    miss "no --kiosk: $(tr '\n' ' ' <<<"$args")"
fi
if [[ "$(tail -1 <<<"$args")" == http://127.0.0.1:80/@signalk/app-dock/ ]]; then
    ok "no sign-in: the page from the conf file is the last argument, token file or not"
else
    miss "URL wrong: $(tail -1 <<<"$args")"
fi
if grep -qx -- "--user-data-dir=$profile" <<<"$args"; then
    ok "dedicated browser profile"
else
    miss "no --user-data-dir"
fi
if grep -qx -- '--disable-renderer-accessibility' <<<"$args"; then
    ok "renderer accessibility off"
else
    miss "no --disable-renderer-accessibility"
fi
for f in --touch-events=enabled --disable-pinch --overscroll-history-navigation=0; do
    if grep -qx -- "$f" <<<"$args"; then
        ok "touchscreen present: $f"
    else
        miss "touch flag missing: $f"
    fi
done
if grep -qx -- '--force-dark-mode' <<<"$args"; then
    ok "no colour scheme in the conf (an older kiosk): dark mode"
else
    miss "no --force-dark-mode without KIOSK_COLOR_SCHEME"
fi
prefs=$(cat "$profile/Default/Preferences")
if [[ "$prefs" == *'"exit_type":"Normal"'* && "$prefs" == *'"exited_cleanly":true'* && "$prefs" == *'"name":"x"'* ]]; then
    ok "crash marker cleared, rest of Preferences untouched"
else
    miss "Preferences after launch: $prefs"
fi

: >"$tmp/server-up"
mkdir -p "$tmp/dev/noinput"
run_launcher "$tmp/dev/noinput" 2
args=$(cat "$tmp/browser-args" 2>/dev/null || true)
if grep -q -- '--disable-pinch' <<<"$args"; then
    miss "touch flags added with no touchscreen present"
else
    ok "no touchscreen: no touch flags"
fi
printf 'KIOSK_COLOR_SCHEME=light\n' | cat "$tmp/kiosk.conf" - >"$tmp/kiosk-light.conf"
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-light.conf"
args=$(cat "$tmp/browser-args" 2>/dev/null || true)
if [[ -n "$args" ]] && ! grep -q -- '--force-dark-mode' <<<"$args"; then
    ok "KIOSK_COLOR_SCHEME=light: no dark mode"
else
    miss "light scheme: $(tr '\n' ' ' <<<"$args")"
fi

# A server that never answers: the browser still starts after the 300s cap,
# so the operator sees an error page rather than a black screen.
rm -f "$tmp/server-up" "$tmp/probes"
cat >"$lbin/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
run_launcher "$tmp/dev/noinput" 100
if [[ -s "$tmp/browser-args" && "$(wc -l <"$tmp/probes")" -eq 4 ]]; then
    ok "server never answers: gives up after 300s and starts the browser anyway"
else
    miss "wait cap wrong (probes: $({ wc -l <"$tmp/probes"; } 2>/dev/null || echo 0), browser started: $([[ -s "$tmp/browser-args" ]] && echo yes || echo no))"
fi

# Token sign-in.
: >"$tmp/server-up"
rm -f "$tmp/start.html"
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-token.conf"
args=$(cat "$tmp/browser-args" 2>/dev/null || true)
if [[ "$(tail -1 <<<"$args")" == "file://$tmp/start.html" ]]; then
    ok "token sign-in: the browser starts on the start page in the kiosk user's home"
else
    miss "token sign-in start URL: $(tail -1 <<<"$args")"
fi
if grep -qF "$JWT" <<<"$args"; then
    miss "the token is on the browser's command line"
else
    ok "the token is not on the browser's command line"
fi
want_page="<!doctype html><meta charset=\"utf-8\"><script>location.replace(\"http://127.0.0.1:80/signalk-autologin/seed#token=${JWT}&next=%2F%40signalk%2Fapp-dock%2F\")</script>"
if [[ "$(cat "$tmp/start.html" 2>/dev/null)" == "$want_page" ]]; then
    ok "start page: the seed page, token in the fragment, the conf file's page as next"
else
    miss "start page: $(cat "$tmp/start.html" 2>/dev/null)"
fi
if [[ "$(stat -c %a "$tmp/start.html" 2>/dev/null)" == 600 ]]; then
    ok "start page readable by the kiosk user only (0600)"
else
    miss "start page mode: $(stat -c %a "$tmp/start.html" 2>/dev/null)"
fi
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-next.conf"
if grep -qF 'next=%2Fapp%2F%3Fa%3D1%26b%3D%C3%A9%23x")' "$tmp/start.html" 2>/dev/null; then
    ok "next is percent-encoded as UTF-8, so & and # stay part of the path"
else
    miss "next encoding: $(cat "$tmp/start.html" 2>/dev/null)"
fi
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-token.conf" "$tmp/no-such-token"
if [[ "$(tail -1 "$tmp/browser-args" 2>/dev/null)" == http://127.0.0.1:80/@signalk/app-dock/ ]]; then
    ok "token sign-in with no readable token: the page itself, which shows the login"
else
    miss "unreadable token fallback: $(tail -1 "$tmp/browser-args" 2>/dev/null)"
fi

# TLS switched on after the kiosk was set up.
: >"$tmp/tls"
rm -f "$tmp/start.html"
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-token.conf"
last=$(tail -1 "$tmp/browser-args" 2>/dev/null)
if [[ "$last" == data:text/html\;charset=utf-8,* && "$last" == *has%20TLS%20enabled* ]]; then
    ok "server redirects to HTTPS: the browser shows why the kiosk cannot use it"
else
    miss "TLS page: last arg ${last:0:120}"
fi
if [[ -e "$tmp/start.html" ]]; then
    miss "wrote the token start page for a server it cannot sign in to"
else
    ok "no token start page on a TLS server"
fi
cat >"$tmp/kiosk-external.conf" <<EOF
KIOSK_URL=https://example.test/x
KIOSK_BROWSER=$lbin/fakebrowser
KIOSK_BASE=http://127.0.0.1:80
KIOSK_SIGNIN=none
EOF
run_launcher "$tmp/dev/noinput" 2 "$tmp/kiosk-external.conf"
if [[ "$(tail -1 "$tmp/browser-args" 2>/dev/null)" == https://example.test/x ]]; then
    ok "a page on another host still opens while this server redirects to HTTPS"
else
    miss "external page with local TLS: last arg $(tail -1 "$tmp/browser-args" 2>/dev/null)"
fi
rm -f "$tmp/tls"
: >"$tmp/redirect-http"
run_launcher "$tmp/dev/noinput" 2
if [[ "$(tail -1 "$tmp/browser-args" 2>/dev/null)" == http://127.0.0.1:80/@signalk/app-dock/ ]]; then
    ok "a redirect that is not to HTTPS: the page, not the TLS explanation"
else
    miss "plain redirect: last arg $(tail -1 "$tmp/browser-args" 2>/dev/null)"
fi
rm -f "$tmp/redirect-http"

# ── 4a. frame-metrics watch ───────────────────────────────────────────────
echo "frame-metrics watch"
run_launcher "$tmp/dev/noinput" 2
args=$(cat "$tmp/browser-args" 2>/dev/null || true)
for f in --remote-debugging-pipe --disable-blink-features=AutomationControlled; do
    if grep -qx -- "$f" <<<"$args"; then
        ok "browser started with $f"
    else
        miss "no $f: $(tr '\n' ' ' <<<"$args")"
    fi
done

# A fake /proc: renderer 100 with a Compositor thread (101) and a main thread
# (102), and GPU process 200 whose thread 201 is also called Compositor. The
# watch must count 101 only.
fproc="$tmp/proc"
mkdir -p "$fproc/100/task/101" "$fproc/100/task/102" "$fproc/200/task/201"
printf 'chromium\0--type=renderer\0--lang=en-GB\0' >"$fproc/100/cmdline"
printf 'chromium\0--type=gpu-process\0' >"$fproc/200/cmdline"
echo Compositor >"$fproc/100/task/101/comm"
echo CrRendererMain >"$fproc/100/task/102/comm"
echo Compositor >"$fproc/200/task/201/comm"
# The watch's 30s sleep is one round: thread 101 runs line <round> of
# $tmp/stall-plan percent of a core (3000 ticks at 100 per second are 100%),
# 102 and 201 a full core. An empty line ends the run. The 6h backoff is
# recorded, and thread 101 runs at the current line's percentage through it.
# The launcher's 5s wait for a paused browser is logged as "wait", and the
# third one resumes the browser. The sleep at the end of the plan really
# sleeps, 20s, so a launcher that does not stop its watch's sleep is slow to
# exit.
sbin="$tmp/sbin"
mkdir -p "$sbin"
realsleep=$(readlink "$sysbin/sleep")
cat >"$sbin/sleep" <<EOF
#!/bin/bash
stat() { printf '%s (%s) S 1 1 1 0 -1 0 0 0 0 0 %s 0 0 0 20 0\n' "\$1" "\$2" "\$3"; }
r=\$(cat "$tmp/stall-round")
case "\$1" in
30)
    r=\$(( r + 1 ))
    echo "\$r" >"$tmp/stall-round"
    pct=\$(sed -n "\${r}p" "$tmp/stall-plan")
    # The end of the plan: the browser stub exits, and this sleep runs on
    # until the launcher's TERM to the watch stops it.
    if [[ -z "\$pct" ]]; then : >"$tmp/stall-done"; exec "$realsleep" 20; fi
    t=\$(( \$(cat "$tmp/stall-ticks") + pct * 30 ))
    stat 102 CrRendererMain "\$(( r * 3000 ))" >"$fproc/100/task/102/stat"
    stat 201 Compositor "\$(( r * 3000 ))" >"$fproc/200/task/201/stat"
    ;;
21600)
    echo backoff >>"$tmp/stall-events"
    t=\$(( \$(cat "$tmp/stall-ticks") + \$(sed -n "\${r}p" "$tmp/stall-plan") * 21600 ))
    ;;
5)
    # The launcher's wait for a paused browser: the third one resumes it.
    echo wait >>"$tmp/cdp-log"
    if (( \$(grep -c '^wait' "$tmp/cdp-log") >= 3 )); then rm -f "$fproc/\$(cat "$tmp/cdp-pid")/stat"; fi
    exit 0 ;;
*) exit 0 ;;
esac
echo "\$t" >"$tmp/stall-ticks"
stat 101 Compositor "\$t" >"$fproc/100/task/101/stat"
exit 0
EOF
# Answers DevTools commands on fd 3 with replies on fd 4, as Chromium does
# with --remote-debugging-pipe, and logs each "<method> <params>". The tab
# createTarget opens is listed by getTargets until closeTarget. With
# $tmp/stall-paused it writes a stopped state for itself into the fake /proc
# at start, as the screen watch's SIGSTOP leaves it, and with
# $tmp/stall-pause-on-create when it gets createTarget. $tmp/stall-twopages
# lists a second page, and $tmp/stall-mute leaves the first getTargets
# unanswered. $tmp/stall-noreply opens the tab without answering
# createTarget, sends that reply late, right before the next getTargets
# reply, and splits that one into two writes 1.5s apart. A read that times
# out keeps its part of a message for the next one.
cat >"$lbin/cdpbrowser" <<EOF
#!/bin/bash
if [[ "\$1" == --version ]]; then echo "Chromium 155.0.8059.79 built on Debian"; exit 0; fi
printf '%s\n' "\$@" >"$tmp/browser-args"
echo "\$\$" >"$tmp/cdp-pid"
stopped() { mkdir -p "$fproc/\$\$"; printf '%s (chromium) T 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0\n' "\$\$" >"$fproc/\$\$/stat"; }
[[ -e "$tmp/stall-paused" ]] && stopped
[[ " \$* " == *" --remote-debugging-pipe "* ]] || exit 0
buf=
until [[ -e "$tmp/stall-done" ]]; do
    IFS= read -r -d '' -t 1 part <&3
    rc=\$?
    buf+=\$part
    (( rc == 0 )) || continue
    msg=\$buf
    buf=
    method=\$(jq -r .method <<<"\$msg")
    echo "\$method \$(jq -c .params <<<"\$msg")" >>"$tmp/cdp-log"
    case "\$method" in
    Target.getTargets)
        if [[ -e "$tmp/stall-mute" ]]; then rm -f "$tmp/stall-mute"; continue; fi
        if [[ -n "\${late:-}" ]]; then printf '%s\0' "\$late" >&4; late=; split=1; fi
        infos='{"targetId":"UI","type":"browser_ui","url":"chrome://omnibox-popup.top-chrome/"}'
        infos+=',{"targetId":"PAGE","type":"page","url":"http://127.0.0.1:80/@signalk/app-dock/"}'
        [[ -e "$tmp/stall-twopages" ]] && infos+=',{"targetId":"PAGE2","type":"page","url":"http://127.0.0.1:80/other/"}'
        [[ -e "$tmp/cdp-tab" ]] && infos+=",\$(cat "$tmp/cdp-tab")"
        result="{\"targetInfos\":[\$infos]}" ;;
    Target.createTarget)
        jq -c '{targetId: "BLANK", type: "page", url: .params.url}' <<<"\$msg" >"$tmp/cdp-tab"
        [[ -e "$tmp/stall-pause-on-create" ]] && stopped
        if [[ -e "$tmp/stall-noreply" ]]; then
            late="{\"id\":\$(jq -r .id <<<"\$msg"),\"result\":{\"targetId\":\"BLANK\"}}"
            continue
        fi
        result='{"targetId":"BLANK"}' ;;
    Target.closeTarget) rm -f "$tmp/cdp-tab"; result='{"success":true}' ;;
    *) result='{}' ;;
    esac
    reply=\$(printf '{"id":%s,"result":%s}' "\$(jq -r .id <<<"\$msg")" "\$result")
    if [[ -n "\${split:-}" ]]; then
        printf '%s' "\${reply:0:20}" >&4
        "$realsleep" 1.5
        printf '%s\0' "\${reply:20}" >&4
        split=
    else
        printf '%s\0' "\$reply" >&4
    fi
done
EOF
chmod +x "$sbin/sleep" "$lbin/cdpbrowser"
sed "s|^KIOSK_BROWSER=.*|KIOSK_BROWSER=$lbin/cdpbrowser|" "$tmp/kiosk.conf" >"$tmp/kiosk-cdp.conf"
: >"$tmp/server-up"

# run_stall_watch <count>x<percent>...: the launcher on the fake /proc, with
# thread 101 at <percent> for <count> rounds, then the next pair. The first
# round only gives the watch its starting ticks. WLAUNCHER runs another
# launcher.
run_stall_watch() {
    local spec i
    for spec in "$@"; do
        for (( i = 0; i < ${spec%x*}; i++ )); do echo "${spec#*x}"; done
    done >"$tmp/stall-plan"
    echo 0 >"$tmp/stall-round"
    echo 0 >"$tmp/stall-ticks"
    rm -f "$tmp/stall-done" "$tmp/stall-events" "$tmp/cdp-log" "$tmp/cdp-tab" "$tmp/cdp-pid" "$tmp/browser-args"
    timeout 90 env PATH="$sbin:$lbin:$sysbin" HOME="$tmp" KIOSK_CONF="$tmp/kiosk-cdp.conf" \
        KIOSK_TOKEN_FILE="$tmp/kiosk.token" KIOSK_PROFILE="$profile" KIOSK_SYSFS="$sysfs" \
        KIOSK_DEV_INPUT="$tmp/dev/noinput" KIOSK_WAIT_STEP=2 KIOSK_STALL_STEP=30 \
        KIOSK_PROC="$fproc" "${WLAUNCHER:-$launcher}" 2>"$tmp/stall-stderr" \
        || echo "launcher exited with $?" >>"$tmp/stall-stderr"
}
methods() { cut -d' ' -f1 "$tmp/cdp-log" 2>/dev/null | tr '\n' ' '; }
hides() { grep -c '^Target.createTarget' "$tmp/cdp-log" 2>/dev/null || true; }
full_hide="Target.createTarget Target.getTargets Target.closeTarget Target.activateTarget "

# The sample that spans the hide is still at 60%; the one after it decides.
run_stall_watch 21x60 1x60 1x5
if [[ "$(methods)" == "$full_hide" ]]; then
    ok "Compositor thread at 60% for 10 minutes: a new tab over the page, closed again, the page shown"
else
    miss "DevTools commands: $(methods)"
fi
if grep -qx 'Target.createTarget {"url":"data:text/html,<meta name=color-scheme content=dark><title>signalk-kiosk-hide</title><body style=background:black>"}' "$tmp/cdp-log" \
    && grep -qx 'Target.closeTarget {"targetId":"BLANK"}' "$tmp/cdp-log" \
    && grep -qx 'Target.activateTarget {"targetId":"PAGE"}' "$tmp/cdp-log"; then
    ok "the new tab is black with no # in its URL, closed by its id, and the page (not the browser UI) is activated"
else
    miss "DevTools params: $(cat "$tmp/cdp-log" 2>/dev/null)"
fi
if grep -q 'at 60% of a core; hid the page for 0.2s, now 5% (frame metrics reset' "$tmp/stall-stderr" \
    && [[ "$(wc -l <"$tmp/stall-stderr")" -eq 1 && ! -e "$tmp/stall-events" ]]; then
    ok "the thread at 5% a minute after the hide: one line logs the reset, no backoff"
else
    miss "after a reset: $(cat "$tmp/stall-stderr" "$tmp/stall-events" 2>/dev/null)"
fi

run_stall_watch 23x60
if [[ "$(methods)" == "$full_hide" ]] \
    && grep -q 'still 60%: another cause, next check in 6h' "$tmp/stall-stderr" \
    && grep -qx backoff "$tmp/stall-events" 2>/dev/null; then
    ok "the thread stays at 60% after the hide: logged as another cause, the watch waits 6h"
else
    miss "no effect: $(methods) / $(cat "$tmp/stall-stderr" "$tmp/stall-events" 2>/dev/null)"
fi

# Thread 101 runs at 60% through the 6h wait. Counted against one 30s step,
# those ticks would bring the next 10-minute average far over 25%.
run_stall_watch 23x60 22x5
if [[ "$(hides)" == 1 && "$(grep -c backoff "$tmp/stall-events" 2>/dev/null)" == 1 ]]; then
    ok "after the 6h wait the samples start afresh: no second hide at 5%"
else
    miss "after the backoff: $(hides) hides, $(cat "$tmp/stall-events" 2>/dev/null)"
fi

run_stall_watch 30x10
if [[ ! -s "$tmp/cdp-log" && ! -s "$tmp/stall-stderr" ]]; then
    ok "Compositor thread at 10%, and other threads at a full core: nothing happens"
else
    miss "hid the page at 10%: $(methods) $(cat "$tmp/stall-stderr")"
fi

run_stall_watch 1x10 10x40 15x5
if [[ ! -s "$tmp/cdp-log" ]]; then
    ok "5 minutes at 40% in a 10-minute window averaging 22%: nothing happens"
else
    miss "hid the page on a 5-minute peak: $(methods)"
fi

run_stall_watch 1x10 10x40 10x15
if [[ "$(hides)" == 1 ]]; then
    ok "10 minutes averaging 27%, half of them at 15%: the page is hidden"
else
    miss "no hide at a 27% average: $(methods)"
fi

: >"$tmp/stall-paused"
run_stall_watch 30x60
if [[ ! -s "$tmp/cdp-log" ]]; then
    ok "browser stopped by the screen watch: no DevTools command"
else
    miss "sent DevTools commands to a stopped browser: $(methods)"
fi
rm -f "$tmp/stall-paused"
find "$fproc" -mindepth 1 -maxdepth 1 ! -name 100 ! -name 200 -exec rm -rf {} +

# The screen watch stops the browser right as it opens the black tab: the
# launcher waits until the browser runs again before it lists the targets.
: >"$tmp/stall-pause-on-create"
run_stall_watch 21x60 1x60 1x5
if [[ "$(methods)" == "Target.createTarget wait wait wait Target.getTargets Target.closeTarget Target.activateTarget " ]] \
    && grep -q 'now 5% (frame metrics reset' "$tmp/stall-stderr"; then
    ok "browser paused in the middle of a hide: the black tab is closed once it runs again"
else
    miss "paused during the hide: $(methods) / $(cat "$tmp/stall-stderr")"
fi
rm -f "$tmp/stall-pause-on-create"
find "$fproc" -mindepth 1 -maxdepth 1 ! -name 100 ! -name 200 -exec rm -rf {} +

# getTargets after the black tab opened gets no reply: the tab stays open,
# and the next sample closes it.
: >"$tmp/stall-mute"
run_stall_watch 21x60 3x5
if [[ "$(methods)" == "Target.createTarget Target.getTargets Target.getTargets Target.closeTarget Target.activateTarget " ]] \
    && ! [[ -e "$tmp/cdp-tab" ]] \
    && grep -q 'the black tab may still be open: closing it at every sample' "$tmp/stall-stderr" \
    && grep -q 'closed the black tab' "$tmp/stall-stderr" && ! [[ -e "$tmp/stall-events" ]]; then
    ok "no reply while closing the black tab: the next sample closes it, without the 6h wait"
else
    miss "black tab left: $(methods) / tab left: $([[ -e "$tmp/cdp-tab" ]] && echo yes || echo no) / $(cat "$tmp/stall-stderr")"
fi
rm -f "$tmp/stall-mute"

: >"$tmp/stall-twopages"
run_stall_watch 21x60 1x60 1x5
if [[ "$(methods)" == "Target.createTarget Target.getTargets Target.closeTarget " ]] \
    && grep -q 'now 5% (frame metrics reset' "$tmp/stall-stderr"; then
    ok "two pages: the black tab is closed and neither page is activated"
else
    miss "two pages: $(methods) / $(cat "$tmp/stall-stderr")"
fi
rm -f "$tmp/stall-twopages"

# createTarget's reply comes only after the 15s wait for it, right before the
# getTargets reply, which arrives in two parts 1.5s apart: the late reply is
# skipped by its id, the split one is put together, and the black tab closed.
: >"$tmp/stall-noreply"
run_stall_watch 21x60 2x5
if [[ "$(methods)" == "$full_hide" ]] && ! [[ -e "$tmp/cdp-tab" ]] \
    && grep -q 'hiding the page failed, next try in 6h' "$tmp/stall-stderr"; then
    ok "no reply to createTarget: the black tab is closed anyway and the page shown, logged as failed"
else
    miss "no reply: $(methods) / tab left: $([[ -e "$tmp/cdp-tab" ]] && echo yes || echo no) / $(cat "$tmp/stall-stderr")"
fi
rm -f "$tmp/stall-noreply"

# The browser stub exits at the end of the plan while the watch sleeps (20s
# in the stub): the launcher stops that sleep and exits with the browser.
started=$SECONDS
run_stall_watch 3x10
if (( SECONDS - started < 10 )); then
    ok "the launcher exits with the browser, without waiting for the watch's sleep"
else
    miss "launcher took $(( SECONDS - started ))s to exit after the browser"
fi

for v in 150 160; do
    sed "s/^stall_fixed_in=\$/stall_fixed_in=$v/" "$launcher" >"$tmp/launcher-fixed-$v"
    chmod +x "$tmp/launcher-fixed-$v"
done
WLAUNCHER="$tmp/launcher-fixed-150" run_stall_watch 1x10
if [[ -s "$tmp/browser-args" ]] && ! grep -q -- --remote-debugging-pipe "$tmp/browser-args"; then
    ok "browser 155, fixed in 150: started without the pipe"
else
    miss "fixed version: $(tr '\n' ' ' <"$tmp/browser-args" 2>/dev/null)"
fi
WLAUNCHER="$tmp/launcher-fixed-160" run_stall_watch 1x10
if grep -qx -- --remote-debugging-pipe "$tmp/browser-args" 2>/dev/null; then
    ok "browser 155, fixed in 160: started with the pipe"
else
    miss "unfixed version: $(tr '\n' ' ' <"$tmp/browser-args" 2>/dev/null)"
fi

# ── 5. enable / disable end to end ────────────────────────────────────────
echo "enable / disable"
ADMIN_TOKEN="test-admin-token"
# No jq here: enable must install it before the sign-in step uses it.
sysbin5="$tmp/sysbin5"
mkdir -p "$sysbin5"
for l in "$sysbin"/*; do [[ "${l##*/}" == jq ]] || ln -s "$(readlink "$l")" "$sysbin5/${l##*/}"; done
realjq=$(readlink "$sysbin/jq")
root="$tmp/root"
home="$tmp/home"
ebin="$tmp/ebin"
state="$tmp/state"
# The helper's TMPDIR, so a temp file it leaves can be seen.
tmpdir="$tmp/tmpdir"
conf="$root/etc/signalk-kiosk.conf"
tokfile="$root/etc/signalk-kiosk.token"
startpage="$root/var/lib/signalk-kiosk/start.html"
pkg="$home/.signalk/node_modules/signalk-autologin/package.json"
dockpkg="$home/.signalk/node_modules/@signalk/app-dock/package.json"
cfgf="$home/.signalk/plugin-config-data/signalk-autologin.json"
mkdir -p "$ebin"
# Property queries answer as the touch-detection stub; control/trigger/settle
# are logged so the tests can see the CEC rule applied.
cat >"$ebin/udevadm" <<'EOF'
#!/bin/bash
case "$1" in
    control|trigger|settle) echo "udevadm $*" >>"$STUB_STATE/calls"; exit 0 ;;
esac
EOF
cat "$stubs/udevadm" >>"$ebin/udevadm"
chmod +x "$ebin/udevadm"

# The stubs read STUB_* from the environment run_helper sets.
cat >"$ebin/sudo" <<'EOF'
#!/bin/bash
exec "$@"
EOF
# coreutils install deletes its destination, creates it empty with mode 0600,
# then copies. install-fails holds a path: an install to that path, or to a
# name that starts with it, stops after the create and exits 1, which leaves
# what a copy stopped before its first byte leaves.
cat >"$ebin/install" <<'EOF'
#!/bin/bash
dest="${*: -1}"
if [[ -s "$STUB_STATE/install-fails" && "$dest" == "$(cat "$STUB_STATE/install-fails")"* ]]; then
    mkdir -p -- "${dest%/*}"
    rm -f -- "$dest"
    (umask 077 && : >"$dest")
    exit 1
fi
PATH="${PATH#"$STUB_EBIN:"}"
exec install "$@"
EOF
# mv-fails holds a path: renaming a file whose name starts with it fails.
cat >"$ebin/mv" <<'EOF'
#!/bin/bash
src="${*: -2:1}"
if [[ -s "$STUB_STATE/mv-fails" && "$src" == "$(cat "$STUB_STATE/mv-fails")"* ]]; then
    exit 1
fi
PATH="${PATH#"$STUB_EBIN:"}"
exec mv "$@"
EOF
# run_helper keeps the helper's 1s wait step, so every wait loop still ends at
# its limit (a step of 0 would spin forever on a condition that never holds);
# only the sleeping is skipped.
cat >"$ebin/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
# Disabling a unit does not stop it: lightdm runs until a test marks the box
# rebooted with it disabled (lightdm-stopped). The boot target is the
# default.target link under STUB_ROOT; set-default-fails makes set-default fail,
# and daemon-reload-fails makes daemon-reload fail.
cat >"$ebin/systemctl" <<'EOF'
#!/bin/bash
echo "systemctl $*" >>"$STUB_STATE/calls"
case "$*" in
    get-default)
        t=$(readlink "$STUB_ROOT/etc/systemd/system/default.target") || exit 1
        basename "$t" ;;
    daemon-reload)
        [[ ! -e "$STUB_STATE/daemon-reload-fails" ]] || exit 1 ;;
    "set-default "*)
        [[ ! -e "$STUB_STATE/set-default-fails" ]] || exit 1
        ln -sfn "/lib/systemd/system/$2" "$STUB_ROOT/etc/systemd/system/default.target" ;;
    "disable lightdm.service")
        rm -f "$STUB_ROOT/etc/systemd/system/display-manager.service" ;;
    "enable --now lightdm.service")
        if [[ -e "$STUB_STATE/lightdm-removed" ]]; then
            echo "Failed to enable unit: Unit file lightdm.service does not exist." >&2
            exit 1
        fi
        ln -sf /lib/systemd/system/lightdm.service "$STUB_ROOT/etc/systemd/system/display-manager.service"
        rm -f "$STUB_STATE/lightdm-stopped" ;;
    "is-active --quiet lightdm.service")
        [[ ! -e "$STUB_STATE/lightdm-stopped" ]]; exit ;;
    "is-enabled signalk-kiosk.service") echo enabled ;;
    "is-active signalk-kiosk.service") echo active ;;
    "is-active signalk-kiosk-screen.service") echo active ;;
    "stop signalk-kiosk-screen.service")
        if [[ -e "$STUB_STATE/screen-stop-fails" ]]; then
            exit 1
        fi
        if [[ -e "$STUB_ROOT/var/lib/signalk-kiosk-screen/answered" ]]; then
            : >"$STUB_STATE/screen-memory-at-stop"
        fi ;;
esac
exit 0
EOF
# status reads the browser's state: pgrep lists the pids in browser-pids
# (exit 1 when there are none), ps prints the states in browser-stat.
cat >"$ebin/pgrep" <<'EOF'
#!/bin/bash
set -euo pipefail
[[ -s "$STUB_STATE/browser-pids" ]] || exit 1
cat "$STUB_STATE/browser-pids"
EOF
cat >"$ebin/ps" <<'EOF'
#!/bin/bash
set -euo pipefail
cat "$STUB_STATE/browser-stat" 2>/dev/null
EOF
cat >"$ebin/apt-get" <<'EOF'
#!/bin/bash
echo "apt-get $*" >>"$STUB_STATE/calls"
if [[ "$1" == install ]]; then
    for p in "$@"; do
        case "$p" in
            cage|chromium) printf '#!/bin/bash\n' >"$STUB_EBIN/$p"; chmod +x "$STUB_EBIN/$p" ;;
            jq) ln -sf "$STUB_JQ" "$STUB_EBIN/jq" ;;
            fonts-noto-color-emoji) : >"$STUB_STATE/emoji-font" ;;
            i2c-tools) : >"$STUB_STATE/i2c-tools" ;;
        esac
    done
fi
EOF
# Installed once the apt-get stub has installed it.
cat >"$ebin/dpkg-query" <<'EOF'
#!/bin/bash
case "${*: -1}" in
    fonts-noto-color-emoji) [[ -e "$STUB_STATE/emoji-font" ]] || exit 1 ;;
    i2c-tools) [[ -e "$STUB_STATE/i2c-tools" ]] || exit 1 ;;
    *) exit 1 ;;
esac
printf 'install ok installed'
EOF
cat >"$ebin/apt-cache" <<'EOF'
#!/bin/bash
[[ "$*" == "show chromium" ]] && exit 0
[[ "$*" == "show rpi-chromium-mods" && -e "$STUB_STATE/pi-os" ]]
EOF
# getent-fails: no passwd entry, so no uid, even for a user useradd created.
cat >"$ebin/getent" <<'EOF'
#!/bin/bash
[[ -e "$STUB_STATE/user-exists" && ! -e "$STUB_STATE/getent-fails" ]] || exit 2
home=$(cat "$STUB_STATE/kiosk-home" 2>/dev/null || echo /var/lib/signalk-kiosk)
echo "signalk-kiosk:x:999:999::${home}:/usr/sbin/nologin"
EOF
cat >"$ebin/useradd" <<'EOF'
#!/bin/bash
echo "useradd $*" >>"$STUB_STATE/calls"
: >"$STUB_STATE/user-exists"
EOF
cat >"$ebin/userdel" <<'EOF'
#!/bin/bash
echo "userdel $*" >>"$STUB_STATE/calls"
rm -f "$STUB_STATE/user-exists"
EOF
cat >"$ebin/modprobe" <<'EOF'
#!/bin/bash
echo "modprobe $*" >>"$STUB_STATE/calls"
EOF
cat >"$ebin/chgrp" <<'EOF'
#!/bin/bash
echo "chgrp $*" >>"$STUB_STATE/calls"
EOF
cat >"$ebin/podman" <<'EOF'
#!/bin/bash
echo "podman $*" >>"$STUB_STATE/calls"
[[ "$1" == exec ]] && printf '%s\n' "$STUB_JWT"
exit 0
EOF
# Like the updater's restart, this returns once the restart is queued: the
# process being replaced still answers the next three requests (see curl).
cat >"$ebin/signalk" <<'EOF'
#!/bin/bash
echo "signalk $*" >>"$STUB_STATE/calls"
if [[ "$1" == restart ]]; then
    echo 3 >"$STUB_STATE/old-answers"
    # What App Dock reads when the restart loads it.
    cat "$HOME/.signalk/plugin-config-data/signalk-app-dock.json" >"$STUB_STATE/dock-config-at-restart" 2>/dev/null \
        || echo none >"$STUB_STATE/dock-config-at-restart"
fi
exit 0
EOF
# The server and the npm registry, as far as the helper uses them. What is
# installed is where the server keeps it: package.json files and the plugin's
# plugin-config-data file under $HOME/.signalk. What the running process has
# loaded is in $STUB_STATE: loaded-version for signalk-autologin (1.1.0 is the
# first release with token sign-in) and dock-loaded for App Dock.
cat >"$ebin/curl" <<'EOF'
#!/bin/bash
method=GET out="" wfmt="" fail=0 data="" url="" auth=""
while (( $# )); do
    case "$1" in
        -X) method="$2"; shift 2 ;;
        -o) out="$2"; shift 2 ;;
        -w) wfmt="$2"; shift 2 ;;
        -H) [[ "$2" == 'Authorization: Bearer '* ]] && auth="${2#Authorization: Bearer }"; shift 2 ;;
        -m) shift 2 ;;
        --data) data="$2"; shift 2 ;;
        -f*) fail=1; shift ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
s="$STUB_STATE" jq="$STUB_JQ" sk=http://127.0.0.1:80
pkg="$HOME/.signalk/node_modules/signalk-autologin/package.json"
dock="$HOME/.signalk/node_modules/@signalk/app-dock/package.json"
cfg="$HOME/.signalk/plugin-config-data/signalk-autologin.json"
# The admin token the server accepts; the helper sends whatever its token
# file holds.
admin="$STUB_ADMIN"
echo "$method $url" >>"$s/requests"
# A stopped server: connection refused. A number in server-down is how many
# more requests it refuses before it is back.
if [[ -e "$s/server-down" && "$url" == "$sk/"* ]]; then
    n=$(cat "$s/server-down")
    [[ -n "$n" ]] || exit 7
    if (( n > 0 )); then
        echo $(( n - 1 )) >"$s/server-down"
        exit 7
    fi
    rm -f "$s/server-down"
fi
if [[ -e "$s/old-answers" ]]; then
    n=$(cat "$s/old-answers")
    if (( n > 0 )); then
        echo $(( n - 1 )) >"$s/old-answers"
    else
        # The new process: it loaded what is installed now.
        rm -f "$s/old-answers" "$s/loaded-version" "$s/dock-loaded"
        "$jq" -r .version "$pkg" >"$s/loaded-version" 2>/dev/null || rm -f "$s/loaded-version"
        [[ -e "$dock" ]] && : >"$s/dock-loaded"
    fi
fi
loaded() { [[ -s "$s/loaded-version" ]]; }
# Enabled when its config says nothing: the package sets
# signalk-plugin-enabled-by-default.
enabled() { loaded && { [[ ! -e "$cfg" ]] || "$jq" -e '.enabled != false' "$cfg" >/dev/null; }; }
token_signin() { enabled && [[ "$(cat "$s/loaded-version")" == 1.1.0 ]]; }
set_users() { local u; u=$("$jq" -c "$@" "$s/users.json") && printf '%s\n' "$u" >"$s/users.json"; }
body="" code=200 redirect=""
if [[ "$url" == "$sk/skServer/"* && ( -z "$admin" || "$auth" != "$admin" ) ]]; then
    code=401 body=Unauthorized
else
    case "$method $url" in
        "GET https://registry.test/signalk-autologin/latest")
            body='{"name":"signalk-autologin","version":"1.1.0"}' ;;
        "GET https://registry.test/@signalk/app-dock/latest")
            if [[ -e "$s/dock-unavailable" ]]; then code=404 body='Not found'
            else body='{"name":"@signalk/app-dock","version":"1.1.0"}'; fi ;;
        "POST $sk/skServer/appstore/install/signalk-autologin/1.1.0")
            # What the plugin reads when it first starts.
            cat "$cfg" >"$s/config-at-install" 2>/dev/null || echo none >"$s/config-at-install"
            mkdir -p "${pkg%/*}"
            echo '{"name":"signalk-autologin","version":"1.1.0"}' >"$pkg"
            body='"Installing signalk-autologin..."' ;;
        "POST $sk/skServer/appstore/install/@signalk/app-dock/1.1.0")
            # What App Dock reads when it first starts.
            cat "$HOME/.signalk/plugin-config-data/signalk-app-dock.json" >"$s/dock-config-at-install" 2>/dev/null \
                || echo none >"$s/dock-config-at-install"
            mkdir -p "${dock%/*}"
            echo '{"name":"@signalk/app-dock","version":"1.1.0"}' >"$dock"
            body='"Installing @signalk/app-dock..."' ;;
        "GET $sk/skServer/plugins/signalk-app-dock")
            if [[ ! -e "$s/dock-loaded" ]]; then code=404 body='Cannot GET'
            elif [[ -e "$s/dock-disabled" ]]; then body='{"enabled":false}'
            else body='{"enabled":true}'; fi ;;
        "GET $sk/@signalk/app-dock/")
            if [[ -e "$s/dock-loaded" ]]; then body='<!doctype html>'; else code=404; fi ;;
        "GET $sk/skServer/plugins/signalk-autologin")
            if ! loaded; then code=404 body='Cannot GET'
            else
                body=$("$jq" -nc --argjson e "$(enabled && echo true || echo false)" \
                    --arg v "$(cat "$s/loaded-version")" '{enabled: $e, version: $v}')
            fi ;;
        "GET $sk/skServer/plugins/signalk-autologin/config")
            body=$(cat "$cfg" 2>/dev/null || echo '{}') ;;
        "POST $sk/skServer/plugins/signalk-autologin/config")
            printf '%s\n' "$data" >"$cfg"
            printf '%s\n' "$data" >>"$s/config-posts" ;;
        "GET $sk/signalk")
            # TLS enabled: the HTTP port only redirects.
            if [[ -e "$s/tls" ]]; then code=302 redirect="https://127.0.0.1:443/signalk"
            else body='{}'; fi ;;
        "GET $sk/signalk-autologin/seed")
            if token_signin; then body="fetch('/signalk-autologin/session'"; else code=404; fi ;;
        "POST $sk/signalk-autologin/session")
            printf '%s\n' "$auth" >>"$s/session-tokens"
            if ! token_signin; then code=404
            elif [[ "$auth" == "$STUB_JWT" ]]; then code=204
            else code=401; fi ;;
        "GET $sk/skServer/security/users") body=$(cat "$s/users.json") ;;
        "POST $sk/skServer/security/users/signalk-kiosk")
            echo "POST $data" >>"$s/user-calls"
            set_users --argjson d "$data" '. + [{userId: "signalk-kiosk", type: $d.type}]' ;;
        "PUT $sk/skServer/security/users/signalk-kiosk")
            echo "PUT $data" >>"$s/user-calls"
            set_users --argjson d "$data" 'map(if .userId == "signalk-kiosk" then .type = $d.type else . end)' ;;
        "DELETE $sk/skServer/security/users/signalk-kiosk")
            if [[ -e "$s/delete-fails" ]]; then code=500
            else
                echo DELETE >>"$s/user-calls"
                set_users 'map(select(.userId != "signalk-kiosk"))'
            fi ;;
        *)
            code=404 body="unexpected $method $url"
            echo "$method $url" >>"$s/unexpected" ;;
    esac
fi
if (( fail )) && (( code >= 400 )); then exit 22; fi
[[ "$out" == /dev/null ]] || printf '%s' "$body"
if [[ -n "$wfmt" ]]; then
    wfmt=${wfmt//'%{http_code}'/$code}
    printf '%s' "${wfmt//'%{redirect_url}'/$redirect}"
fi
exit 0
EOF
chmod +x "$ebin"/*

run_helper() {
    PATH="$ebin:$sysbin5" HOME="$home" TMPDIR="$tmpdir" KIOSK_ROOT="$root" KIOSK_SYSFS="$sysfs" \
        KIOSK_DEV_INPUT="$tmp/dev/input" SIGNALK_URL="http://127.0.0.1:80/signalk" \
        SIGNALK_CLI="$ebin/signalk" KIOSK_NPM_REGISTRY="https://registry.test" \
        KIOSK_WAIT_STEP=1 NO_COLOR=1 \
        STUB_STATE="$state" STUB_ROOT="$root" STUB_EBIN="$ebin" STUB_JQ="$realjq" STUB_JWT="$JWT" \
        STUB_ADMIN="$ADMIN_TOKEN" bash "$TMPL" "$@"
}

# A box with a desktop installed and running (display-manager.service →
# lightdm, booting to graphical.target), the installer's admin token, one
# admin user on the server, and nothing of the kiosk's.
reset_box() {
    rm -rf "$root" "$home" "$state" "$tmpdir"
    rm -f "$ebin/cage" "$ebin/chromium" "$ebin/jq"
    mkdir -p "$root/etc/systemd/system" "$home/.signalk" "$home/.signalk-doctor" "$state" "$tmpdir"
    printf '%s\n' "$ADMIN_TOKEN" >"$home/.signalk-doctor/signalk-token"
    echo '[{"userId":"admin","type":"admin"}]' >"$state/users.json"
    ln -s /lib/systemd/system/lightdm.service "$root/etc/systemd/system/display-manager.service"
    ln -s /lib/systemd/system/graphical.target "$root/etc/systemd/system/default.target"
}

# An installed signalk-autologin <version> the server has loaded, with <config>.
preinstall_autologin() {
    mkdir -p "${pkg%/*}" "${cfgf%/*}"
    printf '{"name":"signalk-autologin","version":"%s"}\n' "$1" >"$pkg"
    printf '%s\n' "$2" >"$cfgf"
    echo "$1" >"$state/loaded-version"
}

# App Dock installed and served, as after an App Store install and a restart.
preinstall_dock() {
    mkdir -p "${dockpkg%/*}"
    echo '{"name":"@signalk/app-dock","version":"1.1.0"}' >"$dockpkg"
    : >"$state/dock-loaded"
}

restarts() { grep -cx 'signalk restart' "$state/calls" 2>/dev/null || true; }

# conf_has <line> [description]
conf_has() {
    if grep -qxF "$1" "$conf" 2>/dev/null; then
        ok "${2:-conf: $1}"
    else
        miss "${2:-conf} — want '$1', have '$(grep "^${1%%=*}=" "$conf" 2>/dev/null)'"
    fi
}
# call_made <exact call> <description>
call_made() {
    if grep -qxF "$1" "$state/calls" 2>/dev/null; then
        ok "$2"
    else
        miss "$2 — no call: $1"
    fi
}
call_not_made() {
    if grep -qxF "$1" "$state/calls" 2>/dev/null; then
        miss "$2 — unexpected call: $1"
    else
        ok "$2"
    fi
}
out_has() {
    if grep -qF -- "$1" <<<"$out"; then
        ok "$2"
    else
        miss "$2 — output lacks: $1"
    fi
}
# no_temp_left <description>: the helper left nothing in its TMPDIR.
no_temp_left() {
    local left
    left=$(find "$tmpdir" -mindepth 1 2>/dev/null | head -5 | tr '\n' ' ')
    if [[ -z "$left" ]]; then
        ok "$1"
    else
        miss "$1 — left: $left"
    fi
}
no_unexpected_requests() {
    if [[ -s "$state/unexpected" ]]; then
        miss "requests outside the stubbed API: $(tr '\n' '|' <"$state/unexpected")"
    else
        ok "no requests outside the stubbed API"
    fi
}
run_enable() {
    if out=$(run_helper enable "$@" 2>&1); then
        ok "enable $* exits 0"
    else
        miss "enable $* failed: $(tail -5 <<<"$out" | tr '\n' '|')"
    fi
}

echo "  fresh box, desktop running"
reset_box
run_enable
call_made 'apt-get install -y --no-install-recommends cage jq fonts-noto-color-emoji i2c-tools chromium' \
    "installs cage, jq, the emoji font, i2c-tools and the distro chromium package"
call_made 'useradd --system --home-dir /var/lib/signalk-kiosk --create-home --shell /usr/sbin/nologin --user-group signalk-kiosk' \
    "creates the unprivileged kiosk system user"
if [[ -f "$dockpkg" ]]; then
    ok "installs App Dock, the default page, which the server image does not ship"
else
    miss "App Dock not installed"
fi
if jq -e '[.configuration.apps[] | {label, url, enabled, autostart}] == [
        {label: "Freeboard-SK", url: "/@signalk/freeboard-sk/", enabled: true, autostart: true},
        {label: "Settings", url: "/admin/", enabled: true, autostart: false}]
        and .configuration.tourDismissed == true' \
        "$state/dock-config-at-install" >/dev/null 2>&1; then
    ok "App Dock's first start reads Freeboard-SK (autostart), Settings, and no welcome tour"
else
    miss "App Dock config when the install ran: $(cat "$state/dock-config-at-install" 2>/dev/null)"
fi
if [[ "$(cat "$state/config-at-install" 2>/dev/null)" == '{"enabled":true,"configuration":{"networkWideAdmin":false}}' ]]; then
    ok "signalk-autologin's first start reads a token-only configuration"
else
    miss "plugin config when the install ran: $(cat "$state/config-at-install" 2>/dev/null)"
fi
if [[ "$(restarts)" == 1 && -e "$state/dock-loaded" && "$(cat "$state/loaded-version" 2>/dev/null)" == 1.1.0 ]]; then
    ok "one server restart loads both App Dock and signalk-autologin"
else
    miss "restarts: $(restarts), App Dock loaded: $([[ -e "$state/dock-loaded" ]] && echo yes || echo no), plugin loaded: $(cat "$state/loaded-version" 2>/dev/null)"
fi
if [[ -s "$state/config-posts" ]]; then
    miss "re-posted the plugin config: $(tr '\n' '|' <"$state/config-posts")"
else
    ok "no config re-post (a post restarts the plugin)"
fi
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == 'POST {"type":"admin"}' ]]; then
    ok "creates Signal K user signalk-kiosk as an admin, with no password"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
call_made 'podman exec -i -w /home/node/signalk signalk-server node - /home/node/.signalk signalk-kiosk 10y' \
    "mints the kiosk's token inside the server container"
if [[ "$(cat "$state/session-tokens" 2>/dev/null)" == "$JWT" ]]; then
    ok "checks that the token signs in before relying on it"
else
    miss "session POSTs carried: $(tr '\n' '|' <"$state/session-tokens" 2>/dev/null)"
fi
if [[ "$(cat "$tokfile" 2>/dev/null)" == "$JWT" && "$(stat -c %a "$tokfile" 2>/dev/null)" == 640 ]]; then
    ok "token file written, mode 0640"
else
    miss "token file: mode $(stat -c %a "$tokfile" 2>/dev/null), content $(cat "$tokfile" 2>/dev/null)"
fi
call_made "chgrp signalk-kiosk $tokfile" "token file's group is the kiosk user's"
if grep -qF "$JWT" <<<"$out" || grep -qF "$JWT" "$conf" 2>/dev/null; then
    miss "the token is printed or in the conf file"
else
    ok "the token is neither printed nor in the conf file"
fi
call_made 'systemctl disable lightdm.service' "disables the running desktop login"
call_made 'systemctl set-default multi-user.target' \
    "boots to multi-user.target, which does not start display-manager.service"
call_made 'systemctl enable signalk-kiosk.service' "enables the kiosk unit"
call_not_made 'systemctl restart signalk-kiosk.service' \
    "desktop still running: the kiosk waits for the reboot instead of fighting it"
conf_has 'KIOSK_URL=http://127.0.0.1:80/@signalk/app-dock/' "default page: App Dock"
conf_has 'KIOSK_BASE=http://127.0.0.1:80'
conf_has 'KIOSK_SIGNIN=token'
conf_has 'KIOSK_SK_USER_TYPE=admin'
conf_has "KIOSK_BROWSER=$ebin/chromium" "conf: browser path resolved after the install"
conf_has 'KIOSK_PREV_DISPLAY_MANAGER=lightdm.service'
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target'
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed'
conf_has 'KIOSK_SK_USER_CREATED=1'
conf_has 'KIOSK_COLOR_SCHEME=dark' "conf: dark by default"
for f in etc/systemd/system/signalk-kiosk.service etc/systemd/system/user-999.slice.d/50-signalk-kiosk.conf \
         etc/pam.d/signalk-kiosk usr/local/lib/signalk-kiosk/browser \
         etc/udev/rules.d/61-signalk-kiosk-cec.rules \
         etc/systemd/system/signalk-kiosk-screen.service usr/local/lib/signalk-kiosk/screen-watch \
         etc/modules-load.d/signalk-kiosk-i2c.conf; do
    if [[ -f "$root/$f" ]]; then
        ok "written: /$f"
    else
        miss "not written: /$f"
    fi
done
if [[ -x "$root/usr/local/lib/signalk-kiosk/browser" ]]; then
    ok "launcher is executable"
else
    miss "launcher not executable"
fi
call_made 'systemctl set-property --runtime user-999.slice CPUWeight=50' \
    "applies the weight to the running kiosk user's slice"
if [[ -x "$root/usr/local/lib/signalk-kiosk/screen-watch" ]]; then
    ok "screen watch is executable"
else
    miss "screen watch not executable"
fi
call_made 'systemctl enable signalk-kiosk-screen.service' "enables the screen watch with the kiosk"
call_not_made 'systemctl stop signalk-kiosk-screen.service' "a first enable has no screen watch to stop"
call_made 'modprobe i2c-dev' "loads i2c-dev so the DDC buses have /dev/i2c-N nodes"
conf_has 'KIOSK_SCREEN_PAUSE=on' "conf: screen pause on by default"
call_made 'udevadm trigger --action=change --subsystem-match=input' \
    "re-tags the input devices so the CEC rule applies without a reboot"
out_has 'the kiosk signs in as an admin: anyone at this screen' "warns that anyone at the screen is admin"
if grep -q 'every device' <<<"$out"; then
    miss "network-wide note printed: $(grep 'every device' <<<"$out" | tr '\n' '|')"
else
    ok "no network-wide note: the plugin runs token-only"
fi
no_unexpected_requests

echo "  re-enable before the reboot, desktop still running"
: >"$state/calls"
# What an enable before the weight moved to the user's slice wrote.
printf '[Slice]\nCPUWeight=50\n' >"$root/etc/systemd/system/signalk-kiosk.slice"
mkdir -p "$root/etc/systemd/system/user-998.slice.d"
printf '[Slice]\nCPUWeight=50\n' >"$root/etc/systemd/system/user-998.slice.d/50-signalk-kiosk.conf"
run_enable
if [[ ! -e "$root/etc/systemd/system/signalk-kiosk.slice" ]]; then
    ok "removes the old signalk-kiosk.slice"
else
    miss "the old signalk-kiosk.slice stays"
fi
if [[ ! -e "$root/etc/systemd/system/user-998.slice.d" && -f "$root/etc/systemd/system/user-999.slice.d/50-signalk-kiosk.conf" ]]; then
    ok "removes a drop-in left for an earlier kiosk user's uid, writes the current one"
else
    miss "user-slice drop-ins: $(cd "$root/etc/systemd/system" && printf '%s ' user-*.slice.d)"
fi
call_not_made 'systemctl restart signalk-kiosk.service' \
    "the disabled desktop still holds the screen: no kiosk restart"
out_has 'the desktop is still running; reboot' "says to reboot"

echo "  re-enable with --readwrite after the reboot"
: >"$state/lightdm-stopped"
: >"$state/calls"
rm -f "$state/user-calls" "$state/screen-memory-at-stop"
mkdir -p "$root/var/lib/signalk-kiosk-screen"
echo 'HDMI-A-1:0123456789abcdef' >"$root/var/lib/signalk-kiosk-screen/answered"
run_enable --readwrite --light
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == 'PUT {"type":"readwrite"}' ]]; then
    ok "the existing kiosk user is changed to readwrite"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
conf_has 'KIOSK_URL=http://127.0.0.1:80/@signalk/freeboard-sk/' "--readwrite: Freeboard-SK, not App Dock"
conf_has 'KIOSK_SK_USER_TYPE=readwrite'
conf_has 'KIOSK_COLOR_SCHEME=light' "--light: light colours"
if grep -q 'signs in as an admin' <<<"$out"; then
    miss "--readwrite still warns about an admin sign-in"
else
    ok "--readwrite: no admin warning"
fi
conf_has 'KIOSK_PREV_DISPLAY_MANAGER=lightdm.service' "re-enable keeps the recorded display manager"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "re-enable keeps the recorded boot target"
call_not_made 'systemctl set-default multi-user.target' "already multi-user.target: the boot target is left alone"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed' "re-enable keeps the recorded plugin install"
conf_has 'KIOSK_SK_USER_CREATED=1' "re-enable keeps the recorded Signal K user"
call_not_made 'signalk restart' "plugin already loaded: no server restart"
call_made 'systemctl restart signalk-kiosk.service' "no desktop running: restarts the kiosk"
if [[ -e "$state/screen-memory-at-stop" && ! -e "$root/var/lib/signalk-kiosk-screen" ]]; then
    ok "a re-enable stops the running screen watch, then empties its memory"
else
    miss "screen watch stop and memory reset: $(grep -c 'stop signalk-kiosk-screen' "$state/calls") stop calls, memory at stop: $([[ -e "$state/screen-memory-at-stop" ]] && echo yes || echo no)"
fi
no_unexpected_requests

echo "  re-enable with --no-screen-pause, then without"
: >"$state/calls"
mkdir -p "$root/var/lib/signalk-kiosk-screen"
echo 'HDMI-A-1:0123456789abcdef' >"$root/var/lib/signalk-kiosk-screen/answered"
run_enable --readwrite --light --no-screen-pause
call_made 'systemctl disable --now signalk-kiosk-screen.service' \
    "--no-screen-pause stops the screen watch, which resumes the browser"
for f in etc/systemd/system/signalk-kiosk-screen.service usr/local/lib/signalk-kiosk/screen-watch \
         etc/modules-load.d/signalk-kiosk-i2c.conf var/lib/signalk-kiosk-screen; do
    if [[ ! -e "$root/$f" ]]; then
        ok "--no-screen-pause removed: /$f"
    else
        miss "--no-screen-pause left: /$f"
    fi
done
conf_has 'KIOSK_SCREEN_PAUSE=off' "conf: screen pause off"
status_out=$(run_helper status 2>&1)
if grep -qF 'screen pause off: no screen watch pauses the browser or restarts a kiosk without output' <<<"$status_out"; then
    ok "status: screen pause off says no screen watch pauses the browser"
else
    miss "status screen-pause line: $(grep 'screen pause' <<<"$status_out")"
fi
if grep -qE '^  browser now +not running$' <<<"$status_out"; then
    ok "status: no browser process shows as not running"
else
    miss "status browser line: $(grep 'browser now' <<<"$status_out")"
fi
: >"$state/calls"
mkdir -p "$root/var/lib/signalk-kiosk-screen"
echo 'HDMI-A-1:0123456789abcdef' >"$root/var/lib/signalk-kiosk-screen/answered"
run_enable --readwrite --light
call_made 'systemctl enable signalk-kiosk-screen.service' "a re-enable without the flag puts the screen watch back"
if [[ ! -e "$root/var/lib/signalk-kiosk-screen" ]]; then
    ok "a re-enable starts the screen watch's memory afresh"
else
    miss "re-enable kept the screen watch's memory"
fi
conf_has 'KIOSK_SCREEN_PAUSE=on' "conf: screen pause on again"
printf '101\n102\n' >"$state/browser-pids"
printf 'Sl\nSl\n' >"$state/browser-stat"
status_out=$(run_helper status 2>&1)
if grep -qF 'screen pause on, watch active: it pauses the browser while every monitor that answers DDC/CI is off, and restarts the kiosk when cage has no output enabled' <<<"$status_out" \
    && grep -qE '^  browser now +running$' <<<"$status_out"; then
    ok "status: screen pause on with its watch's state, the browser running"
else
    miss "status with screen pause on: $(grep -E 'screen pause|browser now' <<<"$status_out")"
fi
# A watch installed by an older enable, as `signalk update` leaves it.
cp "$root/usr/local/lib/signalk-kiosk/screen-watch" "$state/screen-watch.current"
sed -i '/^output_lost()/,/^}/d' "$root/usr/local/lib/signalk-kiosk/screen-watch"
status_out=$(run_helper status 2>&1)
if grep -qF 'is off, and does not restart a kiosk without output until enable runs again' <<<"$status_out"; then
    ok "status: a watch from an older enable is not said to restart the kiosk"
else
    miss "status with an older watch: $(grep 'screen pause' <<<"$status_out")"
fi
cp "$state/screen-watch.current" "$root/usr/local/lib/signalk-kiosk/screen-watch"
printf 'Tl\nTl\n' >"$state/browser-stat"
status_out=$(run_helper status 2>&1)
if grep -qE '^  browser now +paused \(its processes are stopped\)$' <<<"$status_out"; then
    ok "status: a stopped browser shows as paused"
else
    miss "status with a stopped browser: $(grep 'browser now' <<<"$status_out")"
fi
# A browser process started after the watch's STOP round runs until the next
# round, beside the stopped ones.
printf 'Sl\nTl\n' >"$state/browser-stat"
status_out=$(run_helper status 2>&1)
if grep -qE '^  browser now +partly paused \(1 of 2 processes stopped\)$' <<<"$status_out"; then
    ok "status: one stopped browser process beside a running one shows as partly paused"
else
    miss "status with mixed browser states: $(grep 'browser now' <<<"$status_out")"
fi
printf 'Z\nZ\n' >"$state/browser-stat"
status_out=$(run_helper status 2>&1)
if grep -qE '^  browser now +not running$' <<<"$status_out"; then
    ok "status: browser processes that are only zombies show as not running"
else
    miss "status with only zombie processes: $(grep 'browser now' <<<"$status_out")"
fi
rm -f "$state/browser-pids" "$state/browser-stat"
mkdir -p "$root/var/lib/signalk-kiosk-screen"
echo 'HDMI-A-1:0123456789abcdef' >"$root/var/lib/signalk-kiosk-screen/answered"
: >"$state/screen-stop-fails"
run_enable --readwrite --light
rm -f "$state/screen-stop-fails"
if [[ -f "$root/var/lib/signalk-kiosk-screen/answered" ]] && grep -qF 'could not stop' <<<"$out"; then
    ok "a screen watch that does not stop keeps its memory, with a warning"
else
    miss "failed stop: memory $([[ -f "$root/var/lib/signalk-kiosk-screen/answered" ]] && echo kept || echo removed), output: $(grep -i 'screen' <<<"$out" | tr '\n' '|')"
fi

echo "  disable --purge"
: >"$state/calls"
rm -f "$state/user-calls" "$state/config-posts"
mkdir -p "${startpage%/*}"
printf '%s\n' "$JWT" >"$startpage"
# A setting changed in the plugin's own panel in the meantime.
new=$(jq -c '.configuration.adminUser = "skipper"' "$cfgf") && printf '%s\n' "$new" >"$cfgf"
if out=$(run_helper disable --purge 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
call_made 'systemctl disable --now signalk-kiosk.service' "stops and disables the kiosk unit"
call_made 'systemctl disable --now signalk-kiosk-screen.service' "stops and disables the screen watch"
call_made 'systemctl enable --now lightdm.service' "gives the desktop login back"
call_made 'systemctl set-default graphical.target' "boots to graphical.target again"
call_made 'systemctl set-property --runtime user-999.slice CPUWeight=100' \
    "puts the running kiosk user's slice back to the default weight"
for f in etc/systemd/system/signalk-kiosk.service etc/systemd/system/user-999.slice.d \
         etc/pam.d/signalk-kiosk etc/signalk-kiosk.conf etc/signalk-kiosk.token \
         etc/udev/rules.d/61-signalk-kiosk-cec.rules \
         etc/systemd/system/signalk-kiosk-screen.service etc/modules-load.d/signalk-kiosk-i2c.conf \
         var/lib/signalk-kiosk-screen var/lib/signalk-kiosk/start.html usr/local/lib/signalk-kiosk; do
    if [[ ! -e "$root/$f" ]]; then
        ok "removed: /$f"
    else
        miss "left behind: /$f"
    fi
done
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "deletes Signal K user signalk-kiosk, which revokes its token"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
if jq -e '.enabled == false and .configuration == {"networkWideAdmin": false, "adminUser": "skipper"}' "$cfgf" >/dev/null 2>&1; then
    ok "switches signalk-autologin off again, keeping its settings"
else
    miss "plugin config after disable: $(cat "$cfgf" 2>/dev/null)"
fi
call_made 'userdel --remove signalk-kiosk' "--purge removes the kiosk system user"
no_unexpected_requests

echo "  re-enable with --no-autologin"
reset_box
run_helper enable >/dev/null 2>&1 || true
mkdir -p "${startpage%/*}"
printf '%s\n' "$JWT" >"$startpage"
rm -f "$state/user-calls"
run_enable --no-autologin
conf_has 'KIOSK_SIGNIN=none'
if [[ -e "$tokfile" || -e "$startpage" ]]; then
    miss "a file holding the token is left: $(for f in "$tokfile" "$startpage"; do [[ -e "$f" ]] && printf '%s ' "$f"; done)"
else
    ok "token file and start page removed"
fi
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "deletes the Signal K user the first enable created, which signs the browser out"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
conf_has 'KIOSK_SK_USER_CREATED=' "the deleted user is no longer recorded"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed' "the plugin install stays recorded for disable"
rm -f "$state/user-calls"
run_helper disable >/dev/null 2>&1 || true
if [[ -e "$state/user-calls" ]]; then
    miss "disable touched Signal K users again: $(tr '\n' '|' <"$state/user-calls")"
else
    ok "disable does not delete the user a second time"
fi
if jq -e '.enabled == false' "$cfgf" >/dev/null 2>&1; then
    ok "disable still switches off the plugin the kiosk installed"
else
    miss "plugin config after disable: $(cat "$cfgf" 2>/dev/null)"
fi
no_unexpected_requests

echo "  disable with the server stopped"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/server-down"
: >"$state/requests"
if out=$(run_helper disable --purge 2>&1); then
    ok "disable exits 0 with the server stopped"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
if grep -qx '\[!\]   the Signal K user signalk-kiosk' <<<"$out" && grep -qx '\[!\]   signalk-autologin, switched on' <<<"$out"; then
    ok "says what stays behind in the server's data"
else
    miss "server-down message: $(grep -A3 'not answering' <<<"$out" | tr '\n' '|')"
fi
if [[ "$(cat "$state/requests")" == "GET http://127.0.0.1:80/signalk" ]]; then
    ok "one probe, no further server calls"
else
    miss "requests with the server down: $(tr '\n' '|' <"$state/requests")"
fi
if grep -qe 'Security → Users' -e 'Plugin Config' <<<"$out"; then
    miss "points at an Admin UI that is not running: $(grep -e 'Security → Users' -e 'Plugin Config' <<<"$out" | tr '\n' '|')"
else
    ok "does not point at the Admin UI of a stopped server"
fi
if [[ ! -e "$tokfile" && ! -e "$root/etc/systemd/system/signalk-kiosk.service" ]]; then
    ok "boot files and token removed regardless"
else
    miss "kiosk files left with the server stopped"
fi
call_made 'systemctl enable --now lightdm.service' "gives the desktop login back"
conf_has 'KIOSK_URL=' "the conf keeps nothing but the sign-in record"
conf_has 'KIOSK_SK_USER_CREATED=1' "the record of the Signal K user stays for a retry"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed' "the record of the plugin install stays for a retry"
out_has 'again to put them back' "says how to finish"
# The server is back: disable again finishes the sign-in part only.
rm -f "$state/server-down" "$state/user-calls" "$state/config-posts"
: >"$state/calls"
if out=$(run_helper disable 2>&1); then
    ok "disable again exits 0"
else
    miss "second disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]] && jq -e '.enabled == false' "$cfgf" >/dev/null 2>&1; then
    ok "the second disable deletes the user and switches the plugin off"
else
    miss "second disable: users $(tr '\n' '|' <"$state/user-calls" 2>/dev/null), plugin $(cat "$cfgf" 2>/dev/null)"
fi
if [[ -e "$conf" ]]; then
    miss "the record is still there after the cleanup: $(grep -v '^#' "$conf" | tr '\n' '|')"
else
    ok "the record is gone once the cleanup is done"
fi
if grep -q 'getty@tty1\|lightdm\|set-default' "$state/calls"; then
    miss "the second disable touched tty1, the desktop or the boot target: $(grep 'getty\|lightdm\|set-default' "$state/calls" | tr '\n' '|')"
else
    ok "the second disable leaves tty1, the desktop and the boot target alone"
fi

echo "  re-enable while the server is down"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/server-down"
: >"$state/calls"
rm -f "$state/user-calls" "$state/session-tokens"
run_enable
out_has 'the Signal K server is not answering; waiting up to 300s' "waits for the server before the sign-in"
out_has 'the kiosk keeps the sign-in an earlier enable set up' "says the earlier sign-in stays"
if [[ "$(cat "$tokfile" 2>/dev/null)" == "$JWT" ]]; then
    ok "the token file stays"
else
    miss "token file after a failed re-enable: $(cat "$tokfile" 2>/dev/null)"
fi
conf_has 'KIOSK_SIGNIN=token' "conf: still token sign-in"
conf_has 'KIOSK_SK_USER_TYPE=admin' "conf: the user's type as it is"
conf_has 'KIOSK_SK_USER_CREATED=1' "conf: still records the user the kiosk created"
call_not_made 'systemctl stop signalk-kiosk.service' "the browser's session cookie is not cleared"
if [[ -s "$state/user-calls" ]]; then
    miss "Signal K user calls with the server down: $(tr '\n' '|' <"$state/user-calls")"
else
    ok "no attempt to delete the kiosk's Signal K user"
fi

echo "  re-enable --readwrite while the server is down"
# An admin kiosk asked to drop to readwrite must not stay admin.
: >"$state/server-down"
: >"$state/calls"
rm -f "$state/user-calls"
run_enable --readwrite
out_has "the kiosk's admin sign-in could not be switched to readwrite, so it is removed" \
    "says the admin sign-in goes"
if [[ ! -e "$tokfile" ]]; then
    ok "the admin token file is removed"
else
    miss "the admin token file stays after a failed switch to readwrite"
fi
conf_has 'KIOSK_SIGNIN=none' "conf: no sign-in"
call_made 'systemctl stop signalk-kiosk.service' "the browser is stopped so its admin session cookie can be cleared"
conf_has 'KIOSK_SK_USER_CREATED=1' "conf: the user it could not delete stays recorded for disable"
rm -f "$state/server-down"
run_helper enable >/dev/null 2>&1 || true

echo "  re-enable while the server restarts"
# Refuses the next 5 requests: the TLS probe and App Dock's status before the
# sign-in step, then the sign-in step's first probe and two of its waits.
echo 5 >"$state/server-down"
: >"$state/calls"
rm -f "$state/session-tokens"
run_enable
out_has 'the Signal K server is not answering; waiting up to 300s' "waits for the server before the sign-in"
if [[ "$(cat "$state/session-tokens" 2>/dev/null)" == "$JWT" ]] && ! grep -q 'keeps the sign-in' <<<"$out"; then
    ok "the server came back during the wait: a fresh token, checked against it"
else
    miss "after the wait: session POSTs $(tr '\n' '|' <"$state/session-tokens" 2>/dev/null), output $(grep -e 'keeps' -e 'signed out' <<<"$out" | tr '\n' '|')"
fi
conf_has 'KIOSK_SIGNIN=token' "conf: token sign-in"
no_unexpected_requests

echo "  disable after the desktop was uninstalled"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/lightdm-removed"
: >"$state/calls"
rm -f "$state/user-calls"
if out=$(run_helper disable --purge 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
out_has 'could not re-enable lightdm.service' "says the desktop login could not be re-enabled"
call_made 'systemctl start getty@tty1.service' "gives tty1 the console login instead"
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "still deletes the kiosk's Signal K user"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
if jq -e '.enabled == false' "$cfgf" >/dev/null 2>&1; then
    ok "still switches signalk-autologin off"
else
    miss "plugin config after disable: $(cat "$cfgf" 2>/dev/null)"
fi
call_made 'userdel --remove signalk-kiosk' "still removes the kiosk system user"

echo "  a lightdm upgrade on a kiosk enabled before the boot target was set"
reset_box
run_helper enable >/dev/null 2>&1 || true
# What an enable that left the boot target alone wrote, then lightdm's
# postinst linking the alias again.
sed -i '/^KIOSK_PREV_DEFAULT_TARGET=/d' "$conf"
ln -sfn /lib/systemd/system/graphical.target "$root/etc/systemd/system/default.target"
status_out=$(run_helper status 2>&1)
if grep -qF 'lightdm.service is disabled, but the box boots to graphical.target: an upgrade that enables lightdm.service again gives it the screen at the next boot' <<<"$status_out"; then
    ok "status: before the upgrade, warns that one would give the desktop login the screen"
else
    miss "status desktop line before the upgrade: $(grep 'desktop' <<<"$status_out")"
fi
ln -sfn /lib/systemd/system/lightdm.service "$root/etc/systemd/system/display-manager.service"
status_out=$(run_helper status 2>&1)
if grep -qF 'lightdm.service is enabled and the box boots to graphical.target, so the desktop login starts at boot and holds the screen' <<<"$status_out" \
    && grep -qF ' again with the options it was enabled with)' <<<"$status_out"; then
    ok "status: says the desktop login enabled again holds the screen, and to re-run enable with its options"
else
    miss "status desktop line: $(grep 'desktop' <<<"$status_out")"
fi
: >"$state/calls"
run_enable
call_made 'systemctl disable lightdm.service' "disables the desktop login again"
call_made 'systemctl set-default multi-user.target' "sets the boot target the earlier enable left alone"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "records graphical.target for disable"
# The next lightdm upgrade links the alias again.
ln -sfn /lib/systemd/system/lightdm.service "$root/etc/systemd/system/display-manager.service"
status_out=$(run_helper status 2>&1)
if grep -qE '^  desktop +lightdm\.service does not start at boot while the kiosk is on$' <<<"$status_out"; then
    ok "status: on multi-user.target the linked desktop login does not start"
else
    miss "status desktop line: $(grep 'desktop' <<<"$status_out")"
fi

echo "  a box without a desktop, booting to multi-user.target"
reset_box
rm -f "$root/etc/systemd/system/display-manager.service"
ln -sfn /lib/systemd/system/multi-user.target "$root/etc/systemd/system/default.target"
run_enable
call_not_made 'systemctl set-default multi-user.target' "already multi-user.target: the boot target is left alone"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=' "no boot target recorded for disable"
call_made 'systemctl restart signalk-kiosk.service' "no desktop: starts the kiosk at once"
: >"$state/calls"
if out=$(run_helper disable 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
if grep -q 'set-default\|lightdm' "$state/calls"; then
    miss "disable touched the boot target or a desktop: $(grep 'set-default\|lightdm' "$state/calls" | tr '\n' '|')"
else
    ok "disable leaves the boot target alone and starts no desktop"
fi
call_made 'systemctl start getty@tty1.service' "tty1 gets the console login"

echo "  the boot target cannot be set"
reset_box
: >"$state/set-default-fails"
run_enable
rm -f "$state/set-default-fails"
out_has 'could not make multi-user.target the boot target' "warns that the box still boots to graphical.target"
call_made 'systemctl enable signalk-kiosk.service' "still enables the kiosk unit"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "records graphical.target although set-default failed"
: >"$state/calls"
run_enable
call_made 'systemctl set-default multi-user.target' "a re-enable tries the boot target again"

echo "  disable cannot set the boot target back"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/set-default-fails"
: >"$state/calls"
rm -f "$state/user-calls"
if out=$(run_helper disable 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
rm -f "$state/set-default-fails"
out_has 'could not make graphical.target the boot target again' "warns that the boot target stays"
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "still deletes the kiosk's Signal K user"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "the boot target stays recorded for a second disable"
conf_has 'KIOSK_SK_USER_CREATED=' "the deleted Signal K user is not recorded"
out_has 'again to put them back' "says how to finish"
: >"$state/calls"
if out=$(run_helper disable 2>&1); then
    ok "disable again exits 0"
else
    miss "second disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
call_made 'systemctl set-default graphical.target' "the second disable sets the boot target back"
if [[ -e "$conf" ]]; then
    miss "the record is still there after the second disable: $(grep -v '^#' "$conf" | tr '\n' '|')"
else
    ok "the record is gone once the boot target is back"
fi
if grep -q 'getty@tty1\|lightdm' "$state/calls"; then
    miss "the second disable touched tty1 or the desktop: $(grep 'getty\|lightdm' "$state/calls" | tr '\n' '|')"
else
    ok "the second disable leaves tty1 and the desktop alone"
fi

echo "  disable without a sign-in to undo cannot set the boot target back"
reset_box
run_helper enable --no-autologin >/dev/null 2>&1 || true
: >"$state/set-default-fails"
: >"$state/calls"
if out=$(run_helper disable 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
rm -f "$state/set-default-fails"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "the boot target stays recorded with no sign-in step left"
out_has 'again to put them back' "says how to finish"

echo "  a disable that stops before it is done"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/daemon-reload-fails"
: >"$state/calls"
if out=$(run_helper disable 2>&1); then
    miss "disable exits 0 although daemon-reload failed"
else
    ok "disable stops when daemon-reload fails"
fi
rm -f "$state/daemon-reload-fails"
call_made 'systemctl daemon-reload' "the run got as far as daemon-reload"
if [[ ! -e "$root/etc/systemd/system/signalk-kiosk.service" ]]; then
    ok "the kiosk files were removed before the stop"
else
    miss "the kiosk unit is still there: the run stopped before the removal"
fi
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "the boot target stays recorded"
conf_has 'KIOSK_PREV_DISPLAY_MANAGER=lightdm.service' "the desktop login stays recorded"
conf_has 'KIOSK_SK_USER_CREATED=1' "the Signal K user stays recorded"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed' "the plugin install stays recorded"
: >"$state/calls"
rm -f "$state/user-calls"
if out=$(run_helper disable 2>&1); then
    ok "disable again exits 0"
else
    miss "second disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
call_made 'systemctl set-default graphical.target' "the second disable sets the boot target back"
call_made 'systemctl enable --now lightdm.service' "the second disable gives the desktop login back"
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "the second disable deletes the kiosk's Signal K user"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
if jq -e '.enabled == false' "$cfgf" >/dev/null 2>&1; then
    ok "the second disable switches signalk-autologin off"
else
    miss "plugin config after the second disable: $(cat "$cfgf" 2>/dev/null)"
fi
if [[ -e "$conf" ]]; then
    miss "the record is still there after the second disable: $(grep -v '^#' "$conf" | tr '\n' '|')"
else
    ok "the record is gone once the second disable is done"
fi

echo "  an enable that stops while it copies the conf"
reset_box
run_helper enable >/dev/null 2>&1 || true
printf '%s' "$conf" >"$state/install-fails"
if out=$(run_helper enable --light 2>&1); then
    miss "enable exits 0 although the copy of the conf failed"
else
    ok "enable stops when the copy of the conf fails"
fi
rm -f "$state/install-fails"
if [[ -e "$conf.new" ]]; then
    ok "the stopped copy leaves its .new file"
else
    miss "no ${conf#"$root"}.new after the stopped copy"
fi
conf_has 'KIOSK_COLOR_SCHEME=dark' "the conf the first enable wrote is still there"
conf_has 'KIOSK_PREV_DEFAULT_TARGET=graphical.target' "the boot target stays recorded"
conf_has 'KIOSK_PREV_DISPLAY_MANAGER=lightdm.service' "the desktop login stays recorded"
conf_has 'KIOSK_SK_USER_CREATED=1' "the Signal K user stays recorded"
no_temp_left "the stopped copy's temp file is removed"
printf '%s' "$conf" >"$state/mv-fails"
if run_helper enable --light >/dev/null 2>&1; then
    miss "enable exits 0 although the rename of the conf failed"
else
    ok "enable stops when the rename of the conf fails"
fi
rm -f "$state/mv-fails"
conf_has 'KIOSK_COLOR_SCHEME=dark' "the conf stays as it was when the rename fails"
no_temp_left "the failed rename's temp file is removed"
run_enable --light
conf_has 'KIOSK_COLOR_SCHEME=light' "the next enable writes the conf"
leftover=$(find "$root" -name '*.new')
if [[ -z "$leftover" ]]; then
    ok "no .new file is left once enable is done"
else
    miss "left behind: $(tr '\n' '|' <<<"$leftover")"
fi

echo "  disable after enables that stopped while they copied"
reset_box
run_helper enable >/dev/null 2>&1 || true
# Every file enable writes, in the reverse of enable's order: each enable stops
# before the file the one before it stopped at, so that file's .new stays.
written=(etc/modules-load.d/signalk-kiosk-i2c.conf
         etc/systemd/system/signalk-kiosk-screen.service
         usr/local/lib/signalk-kiosk/screen-watch
         etc/udev/rules.d/61-signalk-kiosk-cec.rules
         etc/systemd/system/signalk-kiosk.service
         etc/systemd/system/user-999.slice.d/50-signalk-kiosk.conf
         etc/pam.d/signalk-kiosk
         etc/signalk-kiosk.conf
         usr/local/lib/signalk-kiosk/browser
         etc/signalk-kiosk.token)
for f in "${written[@]}"; do
    printf '%s' "$root/$f" >"$state/install-fails"
    if run_helper enable >/dev/null 2>&1; then
        miss "enable exits 0 although the copy of /$f failed"
    fi
done
rm -f "$state/install-fails"
missing="" empty=""
for f in "${written[@]}"; do
    [[ -e "$root/$f.new" ]] || missing+=" /$f.new"
    [[ -s "$root/$f" ]] || empty+=" /$f"
done
if [[ -z "$missing" ]]; then
    ok "the stopped copies left their .new files"
else
    miss "no .new file after the stopped copy:$missing"
fi
if [[ -z "$empty" ]]; then
    ok "the stopped copies kept the files they were to replace"
else
    miss "missing or empty after the stopped copy:$empty"
fi
no_temp_left "the stopped copies' temp files are removed"
if out=$(run_helper disable 2>&1); then
    ok "disable exits 0"
else
    miss "disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
leftover=$(find "$root" -name '*.new')
if [[ -z "$leftover" ]]; then
    ok "disable removes the .new files"
else
    miss "left behind: $(tr '\n' '|' <<<"$leftover")"
fi
left=""
for d in /usr/local/lib/signalk-kiosk /etc/systemd/system/user-999.slice.d; do
    [[ ! -e "$root$d" ]] || left+=" $d"
done
if [[ -z "$left" ]]; then
    ok "disable removes the launcher's and the slice drop-in's directories"
else
    miss "directories left:$left"
fi

echo "  sign-in switched off after a stopped copy of the token"
reset_box
run_helper enable >/dev/null 2>&1 || true
printf '%s' "$tokfile" >"$state/install-fails"
if run_helper enable >/dev/null 2>&1; then
    miss "enable exits 0 although the copy of the token failed"
fi
rm -f "$state/install-fails"
if [[ -e "$tokfile.new" ]]; then
    ok "the stopped copy leaves token.new"
else
    miss "no token.new after the stopped copy"
fi
run_enable --no-autologin
if [[ ! -e "$tokfile" && ! -e "$tokfile.new" ]]; then
    ok "an enable without sign-in removes the token and its .new"
else
    miss "token files left: $(find "$root/etc" -maxdepth 1 -name 'signalk-kiosk.token*' | tr '\n' ' ')"
fi

echo "  a disable that stops while it rewrites the conf"
reset_box
run_helper enable >/dev/null 2>&1 || true
: >"$state/server-down"
printf '%s' "$conf" >"$state/install-fails"
if run_helper disable >/dev/null 2>&1; then
    miss "disable exits 0 although the copy of the conf failed"
else
    ok "disable stops when the copy of the conf fails"
fi
rm -f "$state/install-fails" "$state/server-down"
if [[ -e "$conf.new" ]]; then
    ok "the stopped rewrite leaves conf.new"
else
    miss "no conf.new after the stopped rewrite"
fi
conf_has 'KIOSK_SK_USER_CREATED=1' "the Signal K user stays recorded"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed' "the plugin install stays recorded"
no_temp_left "the stopped rewrite's temp file is removed"
rm -f "$state/user-calls"
if out=$(run_helper disable 2>&1); then
    ok "disable again exits 0"
else
    miss "second disable failed: $(tail -5 <<<"$out" | tr '\n' '|')"
fi
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE ]]; then
    ok "the second disable deletes the kiosk's Signal K user"
else
    miss "Signal K user calls: $(tr '\n' '|' <"$state/user-calls" 2>/dev/null)"
fi
if [[ ! -e "$conf" && ! -e "$conf.new" ]]; then
    ok "the second disable removes the conf and its .new"
else
    miss "conf files left: $(find "$root/etc" -maxdepth 1 -name 'signalk-kiosk.conf*' | tr '\n' ' ')"
fi

echo "  enable without a uid for the kiosk user"
reset_box
mkdir -p "$root/etc/systemd/system/user-998.slice.d"
printf '[Slice]\nCPUWeight=50\n' >"$root/etc/systemd/system/user-998.slice.d/50-signalk-kiosk.conf"
: >"$state/getent-fails"
out=$(run_helper enable 2>&1) || true
rm -f "$state/getent-fails"
out_has "no uid for signalk-kiosk" "warns that the kiosk runs without its lower CPU weight"
if [[ ! -e "$root/etc/systemd/system/user-998.slice.d" ]]; then
    ok "removes every uid's drop-in"
else
    miss "user-998.slice.d is still there"
fi

echo "  Raspberry Pi OS, a page on another host"
reset_box
: >"$state/pi-os"
run_enable --url https://example.test/x
call_made 'apt-get install -y --no-install-recommends cage jq fonts-noto-color-emoji i2c-tools chromium rpi-chromium-mods' \
    "Pi OS: installs rpi-chromium-mods alongside chromium"
out_has 'is not on this server' "another host: says the kiosk cannot sign in there"
conf_has 'KIOSK_URL=https://example.test/x'
conf_has 'KIOSK_SIGNIN=none'
if [[ -e "$state/requests" ]]; then
    miss "contacted the server: $(tr '\n' '|' <"$state/requests")"
else
    ok "no requests to the server or npm"
fi

echo "  signalk-autologin 1.0.0 installed by the owner, admin for every device"
reset_box
preinstall_dock
preinstall_autologin 1.0.0 '{"enabled":true,"configuration":{"adminUser":"skipper"}}'
run_enable
out_has 'already granting admin to every device' "says the plugin grants admin network-wide by its own setting"
if [[ -s "$state/config-posts" ]]; then
    miss "changed the owner's plugin settings: $(tr '\n' '|' <"$state/config-posts")"
else
    ok "leaves the owner's plugin settings alone"
fi
if [[ "$(cat "$state/loaded-version" 2>/dev/null)" == 1.1.0 ]] && grep -qx 'signalk restart' "$state/calls"; then
    ok "updates the plugin to a release with token sign-in and restarts the server"
else
    miss "loaded version after enable: $(cat "$state/loaded-version" 2>/dev/null)"
fi
conf_has 'KIOSK_SIGNIN=token' "signs in after the update"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=' "the owner's plugin: nothing recorded for disable to undo"
run_helper disable >/dev/null 2>&1 || true
if [[ -s "$state/config-posts" ]]; then
    miss "disable changed the owner's plugin: $(tr '\n' '|' <"$state/config-posts")"
else
    ok "disable leaves the owner's plugin on"
fi
no_unexpected_requests

echo "  signalk-autologin installed and switched off, App Dock missing"
reset_box
preinstall_autologin 1.1.0 '{"enabled":false,"configuration":{"adminUser":"skipper"}}'
mine='{"enabled":true,"configuration":{"apps":[{"enabled":true,"url":"/x/","label":"Mine"}]}}'
printf '%s\n' "$mine" >"$home/.signalk/plugin-config-data/signalk-app-dock.json"
run_enable
if [[ "$(cat "$state/dock-config-at-install" 2>/dev/null)" == "$mine" ]]; then
    ok "an existing App Dock configuration is not overwritten"
else
    miss "App Dock config when the install ran: $(cat "$state/dock-config-at-install" 2>/dev/null)"
fi
if tail -1 "$state/config-posts" 2>/dev/null \
        | jq -e '.enabled == true and .configuration == {"adminUser": "skipper", "networkWideAdmin": false}' >/dev/null 2>&1; then
    ok "switches it on for token sign-in only, keeping its other settings"
else
    miss "config posts: $(tr '\n' '|' <"$state/config-posts" 2>/dev/null)"
fi
conf_has 'KIOSK_AUTOLOGIN_CHANGED=enabled'
conf_has 'KIOSK_SIGNIN=token'
if [[ "$(restarts)" == 1 && -e "$state/dock-loaded" ]]; then
    ok "restarts once for App Dock, with the plugin already loaded"
else
    miss "restarts: $(restarts), App Dock loaded: $([[ -e "$state/dock-loaded" ]] && echo yes || echo no)"
fi
no_unexpected_requests

echo "  App Dock missing, --no-autologin"
reset_box
run_enable --no-autologin
if [[ -f "$dockpkg" && "$(restarts)" == 1 && -e "$state/dock-loaded" ]]; then
    ok "installs App Dock and restarts the server to serve it"
else
    miss "App Dock installed: $([[ -f "$dockpkg" ]] && echo yes || echo no), restarts: $(restarts), App Dock loaded: $([[ -e "$state/dock-loaded" ]] && echo yes || echo no)"
fi
if grep -q 'autologin' "$state/requests" 2>/dev/null; then
    miss "touched signalk-autologin: $(grep autologin "$state/requests" | tr '\n' '|')"
else
    ok "leaves signalk-autologin alone"
fi
conf_has 'KIOSK_SIGNIN=none'
no_unexpected_requests

echo "  an earlier install left a configuration for every device"
reset_box
preinstall_dock
mkdir -p "${cfgf%/*}"
echo '{"enabled":true,"configuration":{}}' >"$cfgf"
run_enable
if [[ "$(cat "$state/config-at-install" 2>/dev/null)" == '{"enabled":true,"configuration":{}}' ]]; then
    ok "the existing configuration file is not overwritten"
else
    miss "plugin config when the install ran: $(cat "$state/config-at-install" 2>/dev/null)"
fi
if jq -e '.enabled == true and .configuration.networkWideAdmin == false' "$cfgf" >/dev/null 2>&1; then
    ok "the plugin the kiosk installed is switched to token sign-in only"
else
    miss "plugin config after enable: $(cat "$cfgf" 2>/dev/null)"
fi
out_has 'switched it to token sign-in only' "says it switched the plugin"
conf_has 'KIOSK_AUTOLOGIN_CHANGED=installed'
no_unexpected_requests

echo "  a Signal K user signalk-kiosk of another type existed before the kiosk"
reset_box
preinstall_dock
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
echo '[{"userId":"admin","type":"admin"},{"userId":"signalk-kiosk","type":"readonly"}]' >"$state/users.json"
run_enable
out_has 'already exists, and the kiosk did not' "says it will not change a user it did not create"
if [[ -e "$state/user-calls" ]]; then
    miss "changed that user: $(tr '\n' '|' <"$state/user-calls")"
else
    ok "leaves that user's type alone"
fi
conf_has 'KIOSK_SIGNIN=none' "and sets the kiosk up without sign-in"
conf_has 'KIOSK_SK_USER_CREATED=' "that user is not recorded as the kiosk's"
no_unexpected_requests

echo "  a disable step that fails with the server up"
reset_box
preinstall_dock
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
run_helper enable >/dev/null 2>&1 || true
: >"$state/delete-fails"
out=$(run_helper disable 2>&1) || true
conf_has 'KIOSK_SK_USER_CREATED=1' "a deletion that fails stays recorded"
out_has 'left for now' "says what is left"
rm -f "$state/delete-fails" "$state/user-calls"
run_helper disable >/dev/null 2>&1 || true
if [[ "$(cat "$state/user-calls" 2>/dev/null)" == DELETE && ! -e "$conf" ]]; then
    ok "disable run again deletes the user and drops the record"
else
    miss "second disable: users $(tr '\n' '|' <"$state/user-calls" 2>/dev/null), record $(grep -v '^#' "$conf" 2>/dev/null | tr '\n' '|')"
fi
no_unexpected_requests

echo "  a found user of the right type, and a kiosk system user with its own home"
reset_box
preinstall_dock
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
echo '[{"userId":"admin","type":"admin"},{"userId":"signalk-kiosk","type":"admin"}]' >"$state/users.json"
: >"$state/user-exists"
echo /home/kiosk >"$state/kiosk-home"
run_enable
if [[ -e "$state/user-calls" ]]; then
    miss "changed the found user: $(tr '\n' '|' <"$state/user-calls")"
else
    ok "uses the found user of the matching type as it is"
fi
conf_has 'KIOSK_SIGNIN=token' "and signs in with it"
ownhome="$root/home/kiosk"
mkdir -p "$ownhome/chromium/Default/Network"
: >"$ownhome/chromium/Default/Network/Cookies"
: >"$ownhome/start.html"
: >"$state/calls"
run_enable --no-autologin
call_made 'systemctl stop signalk-kiosk.service' "sign-in off: stops the kiosk"
if [[ -e "$ownhome/chromium/Default/Network/Cookies" || -e "$ownhome/start.html" ]]; then
    miss "sign-in off left the session cookie or start page in the user's own home"
else
    ok "sign-in off clears the session cookie and start page in the user's own home"
fi
run_helper enable >/dev/null 2>&1 || true
: >"$ownhome/chromium/Default/Network/Cookies"
run_helper disable >/dev/null 2>&1 || true
if [[ -e "$ownhome/chromium/Default/Network/Cookies" ]]; then
    miss "disable left the session cookie of a user whose tokens stay valid"
else
    ok "disable clears the session cookie there too"
fi
no_unexpected_requests

echo "  App Dock installed but switched off"
reset_box
preinstall_dock
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
: >"$state/dock-disabled"
run_enable
out_has 'App Dock is switched off, so this page will not work' "says App Dock is switched off"
if grep -q '^POST .*signalk-app-dock' "$state/requests" 2>/dev/null; then
    miss "changed App Dock's settings: $(grep 'signalk-app-dock' "$state/requests" | tr '\n' '|')"
else
    ok "leaves App Dock switched off, as its owner set it"
fi
no_unexpected_requests

echo "  an earlier App Dock install left it switched off"
reset_box
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
off='{"enabled":false,"configuration":{"apps":[]}}'
printf '%s\n' "$off" >"$home/.signalk/plugin-config-data/signalk-app-dock.json"
run_enable
out_has 'App Dock is switched off, so this page will not work' "says the kept configuration has App Dock off"
if [[ "$(cat "$home/.signalk/plugin-config-data/signalk-app-dock.json")" == "$off" ]]; then
    ok "the kept configuration is not changed"
else
    miss "App Dock config after enable: $(cat "$home/.signalk/plugin-config-data/signalk-app-dock.json")"
fi
no_unexpected_requests

echo "  App Dock cannot be installed"
reset_box
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
: >"$state/dock-unavailable"
run_enable
out_has 'the kiosk shows Freeboard-SK instead' "says it falls back to Freeboard-SK"
conf_has 'KIOSK_URL=http://127.0.0.1:80/@signalk/freeboard-sk/' "the kiosk opens Freeboard-SK"
conf_has 'KIOSK_SIGNIN=token' "and still signs in"
no_unexpected_requests

echo "  fresh box with RPI Manager installed"
reset_box
mkdir -p "$home/.signalk/node_modules/signalk-universal-installer-rpi-mgmt"
run_enable
if jq -e '[.configuration.apps[] | {label, url}] == [
        {label: "Freeboard-SK", url: "/@signalk/freeboard-sk/"},
        {label: "RPI Manager", url: "/signalk-universal-installer-rpi-mgmt/"},
        {label: "Settings", url: "/admin/"}]' \
        "$state/dock-config-at-install" >/dev/null 2>&1; then
    ok "App Dock lists RPI Manager right before Settings"
else
    miss "App Dock config when the install ran: $(cat "$state/dock-config-at-install" 2>/dev/null)"
fi

echo "  App Dock installed but not loaded yet"
reset_box
mkdir -p "${dockpkg%/*}"
echo '{"name":"@signalk/app-dock","version":"1.1.0"}' >"$dockpkg"
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
run_enable
out_has 'App Dock is not loaded yet' "says App Dock needs a restart to load"
if jq -e '[.configuration.apps[].label] == ["Freeboard-SK", "Settings"]' "$state/dock-config-at-restart" >/dev/null 2>&1; then
    ok "App Dock's first start, at the restart, reads the kiosk's app list"
else
    miss "App Dock config at the restart: $(cat "$state/dock-config-at-restart" 2>/dev/null)"
fi
if [[ "$(restarts)" == 1 && -e "$state/dock-loaded" ]]; then
    ok "restarts once and waits until App Dock is served"
else
    miss "restarts: $(restarts), App Dock loaded: $([[ -e "$state/dock-loaded" ]] && echo yes || echo no)"
fi
no_unexpected_requests

echo "  the server has TLS enabled"
reset_box
: >"$state/tls"
if out=$(run_helper enable 2>&1); then
    miss "enable went ahead on a server with TLS enabled"
else
    ok "enable refuses"
fi
out_has 'has TLS enabled' "says the server has TLS enabled"
if [[ -e "$state/calls" ]]; then
    miss "changed something before refusing: $(tr '\n' '|' <"$state/calls")"
else
    ok "refuses before changing anything"
fi
for u in https://127.0.0.1:443/@signalk/app-dock/ https://localhost/@signalk/app-dock/ http://localhost/@signalk/app-dock/; do
    if out=$(run_helper enable --url "$u" 2>&1); then
        miss "enable went ahead with $u, this server's own address"
    else
        ok "refused: $u"
    fi
done
# A page on another host does not go through this server.
run_enable --url https://example.test/x
conf_has 'KIOSK_URL=https://example.test/x' "a page on another host is still set up"

echo "  the server refuses the admin token"
reset_box
preinstall_dock
preinstall_autologin 1.1.0 '{"enabled":true,"configuration":{"networkWideAdmin":false}}'
echo "a-rotated-token" >"$home/.signalk-doctor/signalk-token"
run_enable
out_has 'the server refused the admin token' "says the admin token was refused"
if [[ "$(restarts)" == 0 ]]; then
    ok "no server restart for a refused token"
else
    miss "restarted the server $(restarts) times for a refused token"
fi
conf_has 'KIOSK_SIGNIN=none' "falls back to the login page"
no_unexpected_requests

echo "  no admin token"
reset_box
rm -f "$home/.signalk-doctor/signalk-token"
run_enable
out_has 'App Dock is not installed, and without an admin token' "says why it cannot install App Dock"
conf_has 'KIOSK_URL=http://127.0.0.1:80/@signalk/freeboard-sk/' "no App Dock to be had: Freeboard-SK instead"
run_enable --url /@signalk/app-dock/
conf_has 'KIOSK_URL=http://127.0.0.1:80/@signalk/app-dock/' "an App Dock asked for with --url is kept"
out_has 'no admin token' "says why the kiosk cannot sign in"
conf_has 'KIOSK_SIGNIN=none' "falls back to the login page"
call_made 'systemctl enable signalk-kiosk.service' "the kiosk itself is still enabled"

# ── 5b. status capture ────────────────────────────────────────────────────
# On a connection failure curl prints its own 000 via -w and exits non-zero,
# so `$(curl … || echo 000)` yields 000000 (see check-curl-status-capture.sh).
echo "status capture"
if grep -n '|| echo 000)' "$TMPL"; then
    miss "a status capture appends to curl's own 000"
else
    ok "every status capture assigns 000 outside the substitution"
fi

# ── 6. uninstall while the kiosk is enabled ───────────────────────────────
echo "uninstall with the kiosk enabled"
ubin="$tmp/ubin"
uroot="$tmp/uroot"
mkdir -p "$ubin" "$uroot/etc/systemd/system" "$tmp/uhome"
: >"$uroot/etc/systemd/system/signalk-kiosk.service"
for c in systemctl podman; do
    printf '#!/bin/bash\necho "%s $*" >>"%s/ucalls"\n' "$c" "$tmp" >"$ubin/$c"
done
chmod +x "$ubin"/*
check_refusal() {
    local label="$1"
    shift
    : >"$tmp/ucalls"
    if out=$(HOME="$tmp/uhome" KIOSK_ROOT="$uroot" PATH="$ubin:$PATH" "$@" 2>&1); then
        miss "$label ran with the kiosk enabled"
    elif grep -qF "Run 'signalk kiosk disable --purge' first" <<<"$out" && [[ ! -s "$tmp/ucalls" ]]; then
        ok "$label refuses before stopping anything"
    else
        miss "$label: $(tr '\n' '|' <<<"$out") calls: $(tr '\n' '|' <"$tmp/ucalls")"
    fi
}
check_refusal "signalk uninstall" bash installer/linux/signalk.tmpl uninstall
check_refusal "scripts/uninstall.sh" bash scripts/uninstall.sh

if (( fail )); then
    echo "[FAIL] check-kiosk"
    exit 1
fi
echo "[PASS] check-kiosk"
