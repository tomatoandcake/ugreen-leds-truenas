#!/bin/bash
#
# UGREEN DXP8800 Plus — LED status daemon for TrueNAS SCALE
# ---------------------------------------------------------
# Userspace daemon (no kernel module). Run via Post Init "Command".
#
#   - Healthy disk      : solid green
#   - Disk I/O activity  : brief dark blink (UGOS-style)
#   - Disk fault/SMART   : solid red (blinking if its pool is degraded)
#   - Empty bay          : off, also when a disk disappears while running
#   - Power LED          : solid white (red if any pool is unhealthy)
#   - LAN (netdev) LED   : orange when up, dark blink on traffic, red if down
#   - Off window         : all LEDs off (default 9:30pm-7am)
#
# Auto-detects populated bays via HCTL mapping (X:0:0:0 -> diskX+1) and all
# physical NICs (device symlink present, non-wireless).
#
# Tested target: TrueNAS SCALE 25.10.x, DXP8800 Plus.

set -uo pipefail

# The output of zpool and smartctl is read as text below, so keep it in English
# whatever the system locale is.
export LC_ALL=C

### ─────────────────────────── CONFIG ───────────────────────────

SCRIPTPATH="$(cd "$(dirname "$0")" && pwd)"

CLI="${SCRIPTPATH}/cli/ugreen_leds_cli"
[[ -x "$CLI" ]] || CLI="${SCRIPTPATH}/ugreen_leds_cli"

# LEDs OFF during this window, ON the rest of the day. Minutes since midnight.
# Default = off 9:30pm (1290) to 7:00am (420).
OFF_START_MIN=$((21*60 + 30))   # 9:30 PM
OFF_END_MIN=$(( 7*60 +  0))     # 7:00 AM

# Solid color levels when on.
BRIGHT_IDLE=200
BRIGHT_NET=200
BRIGHT_POWER=200

# Colors (R G B).
COLOR_POWER="255 255 255"   # power LED = white
COLOR_NET_UP="255 80 0"     # LAN up = orange
COLOR_NET_DOWN="255 0 0"    # LAN link down = red

# How long the LED is held dark during an activity blink (seconds).
BLINK_DARK=0.15

# Minimum sectors of disk I/O (since last poll) to count as "real" activity.
# Filters trivial ZFS background chatter. 512-byte sectors; 2048 ~= 1 MiB.
# Raise if idle disks still blink; lower for more sensitivity.
ACTIVITY_THRESHOLD=2048

# Minimum bytes of network traffic (rx+tx, since last poll) to blink the LAN
# LED. Filters idle background chatter. 1048576 = 1 MiB per poll.
NET_THRESHOLD=1048576

# How often to poll counters (seconds).
IO_POLL=0.3

# Slow refresh cadence (pool health, SMART, link state, schedule), in cycles.
HEALTH_EVERY=60

# Drive bays on this model (LEDs disk1..diskN). A device that would map to a
# higher number has no LED and is ignored.
BAYS=8

ZPOOL=/usr/sbin/zpool
[[ -x "$ZPOOL" ]] || ZPOOL=/sbin/zpool
SMARTCTL=/usr/sbin/smartctl

### ──────────────────────────── SETUP ────────────────────────────

modprobe i2c-dev 2>/dev/null || true

if [[ ! -x "$CLI" ]]; then
    echo "ERROR: CLI not found/executable at $CLI" >&2
    exit 1
fi

GREEN="0 255 0"
RED="255 0 0"

declare -A DISK_LED=()        # sda   -> disk1
declare -A DISK_STATFILE=()   # sda   -> /sys/block/sda/stat
declare -A LAST_IO=()         # sda   -> sectors read+written at the last poll
declare -A DISK_SMART=()      # sda   -> ok | fail (the last verdict SMART gave)
declare -A DISK_STATE=()      # sda   -> ok | fault | degraded
declare -A LED_BLINKING=()    # disk1 -> 1 while its red blink is running

all_off() {
    "$CLI" all -off >/dev/null 2>&1
    LED_BLINKING=()
}

# set_leds "R G B" BRIGHTNESS LED...   one solid colour on one or more LEDs
set_leds() {
    local color="$1" bright="$2"; shift 2
    "$CLI" "$@" -color $color -on -brightness "$bright" >/dev/null 2>&1
}

# Sectors read + written by one disk so far, left in IO_NOW. Fails when the
# counter cannot be read (disk just pulled), so the caller can skip the disk.
# Done by the shell itself: no awk, whose number formatting differs between
# versions once the counters pass 2^31.
read_io() {
    local rs="" ws=""
    IO_NOW=0
    { read -r _ _ rs _ _ _ ws _ < "$1"; } 2>/dev/null || return 1
    [[ "$rs" =~ ^[0-9]+$ && "$ws" =~ ^[0-9]+$ ]] || return 1
    IO_NOW=$(( rs + ws ))
}

# Which disk sits in which bay. This runs on every health refresh, so it leaves
# the disks it already knows alone: only a new disk gets an activity baseline
# (resetting them all made every disk blink once per refresh), and a bay whose
# disk has gone gets its LED switched off.
build_disk_map() {
    local listing name hctl tran host led
    local -A found=() used=()
    local -a gone=()

    # If lsblk itself fails, keep the map rather than treating every bay as empty.
    listing=$(lsblk -S -n -o NAME,HCTL,TRAN 2>/dev/null) || return

    while read -r name hctl tran; do
        [[ -n "$name" && -n "$hctl" ]] || continue
        [[ "$tran" == "usb" ]] && continue                # external drive, not a bay
        [[ "$hctl" =~ ^([0-9]+):0:0:0$ ]] || continue      # a bay is X:0:0:0
        host=$(( 10#${BASH_REMATCH[1]} ))
        (( host < BAYS )) || continue                     # no LED for it
        led="disk$((host + 1))"
        [[ -z "${used[$led]:-}" ]] || continue            # one disk per LED
        used[$led]=1
        found[$name]="$led"
    done <<< "$listing"

    for name in "${!DISK_LED[@]}"; do
        led="${DISK_LED[$name]}"
        [[ -n "${used[$led]:-}" ]] || gone+=("$led")
        if [[ "${found[$name]:-}" != "$led" ]]; then
            unset "DISK_LED[$name]" "DISK_STATFILE[$name]" "LAST_IO[$name]" \
                  "DISK_SMART[$name]" "DISK_STATE[$name]"
        fi
    done
    if (( ${#gone[@]} )); then
        "$CLI" "${gone[@]}" -off >/dev/null 2>&1
        for led in "${gone[@]}"; do unset "LED_BLINKING[$led]"; done
    fi

    for name in "${!found[@]}"; do
        [[ -z "${DISK_LED[$name]:-}" ]] || continue
        DISK_LED[$name]="${found[$name]}"
        DISK_STATFILE[$name]="/sys/block/${name}/stat"
        if read_io "${DISK_STATFILE[$name]}"; then LAST_IO[$name]=$IO_NOW; fi
    done
}

# ---- network helpers ----
# List physical NICs: has a device symlink, not wireless, not virtual.
PHYS_NICS=()
build_nic_list() {
    PHYS_NICS=()
    local dev
    for dev in /sys/class/net/*; do
        [[ -e "$dev/device" ]] || continue     # skip lo, docker0, bridges, vlans
        [[ -d "$dev/wireless" ]] && continue    # skip wifi
        PHYS_NICS+=( "$(basename "$dev")" )
    done
}

# Total rx+tx bytes summed across all physical NICs.
net_counter() {
    local total=0 n rx tx
    for n in "${PHYS_NICS[@]}"; do
        rx=$(cat "/sys/class/net/$n/statistics/rx_bytes" 2>/dev/null || echo 0)
        tx=$(cat "/sys/class/net/$n/statistics/tx_bytes" 2>/dev/null || echo 0)
        total=$(( total + rx + tx ))
    done
    echo "$total"
}

# Is any physical NIC carrier-up?
net_link_up() {
    local n carrier
    for n in "${PHYS_NICS[@]}"; do
        carrier=$(cat "/sys/class/net/$n/carrier" 2>/dev/null || echo 0)
        [[ "$carrier" == "1" ]] && return 0
    done
    return 1
}

# ---- disk health ----
# SMART verdict for one disk, kept in DISK_SMART. "-n standby" leaves a sleeping
# disk asleep; such a disk keeps the verdict it had, as does one smartctl says
# nothing about.
check_smart() {
    local dev="$1" line word=""
    local -a words=()
    while IFS= read -r line; do
        if [[ "${line,,}" == *overall-health* ]]; then
            read -r -a words <<< "$line"
            (( ${#words[@]} )) && word="${words[-1]}"
            break
        fi
    done < <("$SMARTCTL" -n standby -H "/dev/$dev" 2>/dev/null)
    [[ -n "$word" ]] || return 0
    if [[ "${word^^}" == "PASSED" || "${word^^}" == "OK" ]]; then
        DISK_SMART[$dev]=ok
    else
        DISK_SMART[$dev]=fail
    fi
}

ZPOOL_STATUS=""   # text of the last "zpool status -L" that worked

# What ZFS says about one disk in that text: "<disk state> <pool state>", or
# nothing if the disk is in no pool.
zfs_view() {
    awk -v d="$1" '
        $1 == "pool:"  { pool = "" }
        $1 == "state:" { pool = $2 }
        $1 ~ ("^" d "[0-9]*$") { print $2, pool; exit }
    ' <<< "$ZPOOL_STATUS"
}

# ok        green
# fault     solid red: SMART reports a failure, or ZFS has dropped the disk and
#           the pool is faulted
# degraded  blinking red: ZFS no longer has the disk ONLINE and its pool is
#           running DEGRADED. Only the disk at fault shows this; the healthy
#           members of the same pool stay green, so the panel points at the one
#           to replace.
update_disk_state() {
    local dev="$1" leaf="" pool=""
    check_smart "$dev"
    read -r leaf pool <<< "$(zfs_view "$dev")"
    case "$leaf" in
        ""|ONLINE|AVAIL|INUSE)      # in no pool, healthy member, or hot spare
            if [[ "${DISK_SMART[$dev]:-ok}" == "fail" ]]; then
                DISK_STATE[$dev]=fault
            else
                DISK_STATE[$dev]=ok
            fi ;;
        *)
            if [[ "$pool" == "DEGRADED" ]]; then
                DISK_STATE[$dev]=degraded
            else
                DISK_STATE[$dev]=fault
            fi ;;
    esac
}

# Power LED colour from pool health: red when a pool is not ONLINE or reports
# errors. If zpool gives no answer the colour stays as it was, instead of
# showing "healthy".
update_power_color() {
    local report
    report=$("$ZPOOL" status -x 2>/dev/null) || return 0
    case "$report" in
        ""|"all pools are healthy"|"no pools available") POWER_COLOR="$COLOR_POWER" ;;
        *) POWER_COLOR="$RED" ;;
    esac
}

leds_should_be_on() {
    local now h m
    h=$(date +%-H); m=$(date +%-M)
    now=$((h*60 + m))
    if (( OFF_START_MIN <= OFF_END_MIN )); then
        (( now < OFF_START_MIN || now >= OFF_END_MIN ))
    else
        (( now < OFF_START_MIN && now >= OFF_END_MIN ))
    fi
}

### ─────────────────────── HEALTH STATE CACHE ───────────────────────
POWER_COLOR="$COLOR_POWER"
NET_LINK=1
LAST_NET=""

refresh_health() {
    local dev report
    build_disk_map
    build_nic_list
    # Keep the last good report when zpool does not answer, so a hiccup cannot
    # turn a red LED green.
    if report=$("$ZPOOL" status -L 2>/dev/null); then ZPOOL_STATUS="$report"; fi
    for dev in "${!DISK_LED[@]}"; do
        update_disk_state "$dev"
    done
    update_power_color
    if net_link_up; then NET_LINK=1; else NET_LINK=0; LAST_NET=""; fi
}

paint_netdev() {
    if (( NET_LINK )); then
        set_leds "$COLOR_NET_UP" "$BRIGHT_NET" netdev
    else
        set_leds "$COLOR_NET_DOWN" "$BRIGHT_NET" netdev
    fi
}

# Put every LED in the state it should have. Runs after each health refresh, so
# a disk that fails during the day turns red then, not at the next morning.
# Solid colours are simply sent again (nothing to see, and it repairs an LED
# whose last command failed); a red blink that is already running is left alone
# so its rhythm is not restarted every refresh.
paint_leds() {
    local dev led
    local -a ok=() bad=() blink=()

    set_leds "$POWER_COLOR" "$BRIGHT_POWER" power
    paint_netdev

    for dev in "${!DISK_LED[@]}"; do
        led="${DISK_LED[$dev]}"
        case "${DISK_STATE[$dev]:-ok}" in
            ok)       ok+=("$led");  unset "LED_BLINKING[$led]" ;;
            fault)    bad+=("$led"); unset "LED_BLINKING[$led]" ;;
            degraded) [[ -n "${LED_BLINKING[$led]:-}" ]] || blink+=("$led") ;;
        esac
    done

    if (( ${#ok[@]} ));  then set_leds "$GREEN" "$BRIGHT_IDLE" "${ok[@]}"; fi
    if (( ${#bad[@]} )); then set_leds "$RED" "$BRIGHT_IDLE" "${bad[@]}"; fi
    if (( ${#blink[@]} )); then
        if "$CLI" "${blink[@]}" -color $RED -blink 400 600 -brightness "$BRIGHT_IDLE" >/dev/null 2>&1; then
            for led in "${blink[@]}"; do LED_BLINKING[$led]=1; done
        fi
    fi
}

### ──────────────────────────── MAIN LOOP ────────────────────────────

cleanup() { all_off; exit 0; }
trap cleanup INT TERM

OFF_ACTIVE=1      # dark until the first pass through the loop paints the LEDs
cycle=0

all_off           # a known starting point: empty bays stay dark

while true; do
    if ! leds_should_be_on; then
        if (( OFF_ACTIVE == 0 )); then all_off; OFF_ACTIVE=1; fi
        sleep 30
        continue
    fi

    if (( OFF_ACTIVE == 1 )); then
        # Coming on (start-up or morning): refresh and paint right away, and
        # drop the old activity baselines so the night's I/O is not a blink.
        OFF_ACTIVE=0
        cycle=0
        LAST_IO=()
        LAST_NET=""
    fi

    if (( cycle % HEALTH_EVERY == 0 )); then
        refresh_health
        paint_leds
    fi

    # ---- activity: every busy LED goes dark together, for BLINK_DARK ----
    busy=()
    net_busy=0

    if (( NET_LINK )); then
        net_now=$(net_counter)
        if [[ -n "$LAST_NET" ]]; then
            net_delta=$(( net_now - LAST_NET ))
            (( net_delta < 0 )) && net_delta=$(( -net_delta ))
            (( net_delta >= NET_THRESHOLD )) && net_busy=1
        fi
        LAST_NET=$net_now
    fi

    for dev in "${!DISK_LED[@]}"; do
        read_io "${DISK_STATFILE[$dev]}" || continue
        prev="${LAST_IO[$dev]:-}"
        LAST_IO[$dev]=$IO_NOW
        [[ -n "$prev" ]] || continue                        # first reading: baseline only
        [[ "${DISK_STATE[$dev]:-ok}" == "ok" ]] || continue  # a red LED does not blink
        delta=$(( IO_NOW - prev ))
        (( delta < 0 )) && delta=$(( -delta ))
        (( delta >= ACTIVITY_THRESHOLD )) && busy+=("${DISK_LED[$dev]}")
    done

    if (( ${#busy[@]} || net_busy )); then
        dark=()
        if (( ${#busy[@]} )); then dark+=("${busy[@]}"); fi
        if (( net_busy )); then dark+=(netdev); fi
        "$CLI" "${dark[@]}" -off >/dev/null 2>&1
        sleep "$BLINK_DARK"
        if (( ${#busy[@]} )); then set_leds "$GREEN" "$BRIGHT_IDLE" "${busy[@]}"; fi
        if (( net_busy )); then set_leds "$COLOR_NET_UP" "$BRIGHT_NET" netdev; fi
    fi

    cycle=$((cycle + 1))
    sleep "$IO_POLL"
done
