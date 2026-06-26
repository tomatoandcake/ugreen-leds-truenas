#!/bin/bash
#
# UGREEN DXP8800 Plus — LED status daemon for TrueNAS SCALE
# ---------------------------------------------------------
# Userspace daemon (no kernel module). Run via Post Init "Command".
#
#   - Healthy disk      : solid green
#   - Disk I/O activity  : brief dark blink (UGOS-style)
#   - Disk fault/SMART   : solid red (blinking if pool degraded/faulted)
#   - Power LED          : solid white (red if any pool not ONLINE)
#   - LAN (netdev) LED   : orange when up, dark blink on traffic, red if down
#   - Off window         : all LEDs off (default 9:30pm-7am)
#
# Auto-detects populated bays via HCTL mapping (X:0:0:0 -> diskX+1) and all
# physical NICs (device symlink present, non-wireless).
#
# Tested target: TrueNAS SCALE 25.10.x, DXP8800 Plus.

set -uo pipefail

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

ZPOOL=/usr/sbin/zpool
[[ -x "$ZPOOL" ]] || ZPOOL=/sbin/zpool

### ──────────────────────────── SETUP ────────────────────────────

modprobe i2c-dev 2>/dev/null || true

if [[ ! -x "$CLI" ]]; then
    echo "ERROR: CLI not found/executable at $CLI" >&2
    exit 1
fi

declare -A DISK_LED
declare -A DISK_STATFILE
declare -A LAST_IO

build_disk_map() {
    DISK_LED=()
    DISK_STATFILE=()
    while read -r name hctl; do
        [[ -z "$name" || -z "$hctl" ]] && continue
        host="${hctl%%:*}"
        [[ "$host" =~ ^[0-9]+$ ]] || continue
        led="disk$((host + 1))"
        DISK_LED["$name"]="$led"
        DISK_STATFILE["$name"]="/sys/block/${name}/stat"
        LAST_IO["$name"]=0
    done < <(lsblk -S -o NAME,HCTL | tail -n +2)
}

io_counter() {
    local f="$1"
    [[ -r "$f" ]] || { echo 0; return; }
    awk '{print $3 + $7}' "$f" 2>/dev/null || echo 0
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

disk_health() {
    local dev="$1"
    local smart
    smart=$(/usr/sbin/smartctl -H "/dev/$dev" 2>/dev/null \
            | grep -i "overall-health" | awk '{print $NF}')
    if [[ -n "$smart" && "${smart^^}" != "PASSED" && "${smart^^}" != "OK" ]]; then
        echo "fault"; return
    fi
    local state
    state=$($ZPOOL status -L 2>/dev/null \
            | awk -v d="$dev" '$1 ~ "^"d"[0-9]*$" {print $2; exit}')
    case "$state" in
        ONLINE|"") echo "ok" ;;
        DEGRADED)  echo "degraded" ;;
        *)         echo "fault" ;;
    esac
}

any_pool_unhealthy() {
    $ZPOOL status -x 2>/dev/null | grep -qv "all pools are healthy"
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

all_off() {
    "$CLI" all -off >/dev/null 2>&1
}

set_led() {
    local name="$1" color="$2" bright="$3"; shift 3
    "$CLI" "$name" -color $color -on -brightness "$bright" "$@" >/dev/null 2>&1
}

### ─────────────────────── HEALTH STATE CACHE ───────────────────────
declare -A DISK_BASECOLOR
declare -A DISK_BLINK
POWER_COLOR="$COLOR_POWER"
NET_LINK=1
LAST_NET=0

refresh_health() {
    build_disk_map
    build_nic_list
    for dev in "${!DISK_LED[@]}"; do
        case "$(disk_health "$dev")" in
            ok)       DISK_BASECOLOR[$dev]="0 255 0"; DISK_BLINK[$dev]=0 ;;
            degraded) DISK_BASECOLOR[$dev]="255 0 0"; DISK_BLINK[$dev]=1 ;;
            fault)    DISK_BASECOLOR[$dev]="255 0 0"; DISK_BLINK[$dev]=0 ;;
        esac
    done
    if any_pool_unhealthy; then POWER_COLOR="255 0 0"; else POWER_COLOR="$COLOR_POWER"; fi
    if net_link_up; then NET_LINK=1; else NET_LINK=0; fi
}

paint_netdev() {
    if (( NET_LINK )); then
        set_led netdev "$COLOR_NET_UP" "$BRIGHT_NET"
    else
        set_led netdev "$COLOR_NET_DOWN" "$BRIGHT_NET"
    fi
}

### ──────────────────────────── MAIN LOOP ────────────────────────────

cleanup() { all_off; exit 0; }
trap cleanup INT TERM

OFF_ACTIVE=0
refresh_health
LAST_NET=$(net_counter)
cycle=0

paint_static() {
    set_led power "$POWER_COLOR" "$BRIGHT_POWER"
    paint_netdev
    for dev in "${!DISK_LED[@]}"; do
        local led="${DISK_LED[$dev]}"
        if (( ${DISK_BLINK[$dev]:-0} )); then
            "$CLI" "$led" -color ${DISK_BASECOLOR[$dev]} -blink 400 600 -brightness "$BRIGHT_IDLE" >/dev/null 2>&1
        else
            set_led "$led" "${DISK_BASECOLOR[$dev]}" "$BRIGHT_IDLE"
        fi
        LAST_IO[$dev]=$(io_counter "${DISK_STATFILE[$dev]}")
    done
    LAST_NET=$(net_counter)
}

if leds_should_be_on; then paint_static; else all_off; OFF_ACTIVE=1; fi

while true; do
    if ! leds_should_be_on; then
        if (( OFF_ACTIVE == 0 )); then all_off; OFF_ACTIVE=1; fi
        sleep 30
        continue
    else
        if (( OFF_ACTIVE == 1 )); then OFF_ACTIVE=0; refresh_health; paint_static; fi
    fi

    if (( cycle % HEALTH_EVERY == 0 )); then
        refresh_health
        set_led power "$POWER_COLOR" "$BRIGHT_POWER"
    fi

    # ---- LAN activity blink ----
    if (( NET_LINK )); then
        net_now=$(net_counter)
        net_delta=$(( net_now - LAST_NET ))
        (( net_delta < 0 )) && net_delta=$(( -net_delta ))
        if (( net_delta >= NET_THRESHOLD )); then
            "$CLI" netdev -off >/dev/null 2>&1
            sleep "$BLINK_DARK"
            set_led netdev "$COLOR_NET_UP" "$BRIGHT_NET"
        else
            set_led netdev "$COLOR_NET_UP" "$BRIGHT_NET"
        fi
        LAST_NET=$net_now
    else
        set_led netdev "$COLOR_NET_DOWN" "$BRIGHT_NET"
    fi

    # ---- per-disk activity blink (healthy disks only) ----
    for dev in "${!DISK_LED[@]}"; do
        led="${DISK_LED[$dev]}"
        base="${DISK_BASECOLOR[$dev]:-0 255 0}"
        if [[ "$base" != "0 255 0" ]]; then continue; fi

        now=$(io_counter "${DISK_STATFILE[$dev]}")
        prev=${LAST_IO[$dev]:-0}
        delta=$(( now - prev ))
        (( delta < 0 )) && delta=$(( -delta ))
        if (( delta >= ACTIVITY_THRESHOLD )); then
            "$CLI" "$led" -off >/dev/null 2>&1
            sleep "$BLINK_DARK"
            set_led "$led" "0 255 0" "$BRIGHT_IDLE"
        else
            set_led "$led" "0 255 0" "$BRIGHT_IDLE"
        fi
        LAST_IO[$dev]=$now
    done

    cycle=$((cycle + 1))
    sleep "$IO_POLL"
done
