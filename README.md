# ugreen-leds-truenas

A userspace LED status daemon for the **UGREEN DXP8800 Plus** running **TrueNAS SCALE**.

Replaces the default white "rolling sequence" the front-panel LEDs do on non-UGOS
systems with sensible UGOS-style status indication:

| LED | Behaviour |
|-----|-----------|
| **Disk 1–8** | Solid green when healthy; brief dark blink on disk I/O; solid red on SMART failure; blinking red on a disk that ZFS has taken out of a degraded pool (solid red if the pool is faulted); off for an empty bay |
| **Power** | Solid white; turns red if any pool is not `ONLINE` or reports errors |
| **LAN** | Solid orange when a NIC link is up; brief dark blink on network traffic; red if all physical links are down |
| **All** | Off during a configurable overnight window (default 9:30 PM – 7:00 AM) |

Populated drive bays and physical NICs are **auto-detected** — no hard-coded disk
or interface lists.

## Why userspace instead of the kernel module

The upstream [miskcoo/ugreen_leds_controller](https://github.com/miskcoo/ugreen_leds_controller)
project offers a kernel module (`led-ugreen.ko`) that gives real-time per-I/O
blinking via `ledtrig-oneshot`. It works, but the module has to be **rebuilt
against every new TrueNAS kernel**, so it breaks on updates and needs ongoing
maintenance.

This daemon avoids that entirely. It only depends on:

- the `i2c-dev` kernel module (ships with the kernel — nothing to build), and
- the `ugreen_leds_cli` userspace binary (compiled once, lives on a data pool).

The trade-off: blinking is poll-based (default 0.3 s) rather than instantaneous.
In practice that reads as "solid green at rest, lively blink under load," which is
the goal. Nothing here touches the boot pool, so TrueNAS upgrades leave it alone.

## Requirements

- UGREEN DXP8800 Plus (or other DX/DXP model supported by `ugreen_leds_cli`)
- TrueNAS SCALE (tested on 25.10.x)
- A data pool to hold the binary + script (the boot pool is mounted `noexec`)
- Docker available on the box (used once to compile the CLI)

## Install

### 1. Get the CLI binary

Clone the upstream repo (it ships the CLI source under `cli/`) to a folder on a
**data pool** — not the boot SSD:

```bash
mkdir -p /mnt/YOURPOOL/LEDs
cd /mnt/YOURPOOL/LEDs
git clone https://github.com/miskcoo/ugreen_leds_controller .
```

Compile the CLI. TrueNAS has no compiler, so build it in a throwaway Debian
container (see `build-cli.sh` in this repo, or run directly):

```bash
sudo docker run --rm -v /mnt/YOURPOOL/LEDs/cli:/src -w /src debian:bookworm \
  bash -c "apt-get update -qq && apt-get install -y -qq build-essential libi2c-dev && make"
sudo chmod 755 /mnt/YOURPOOL/LEDs/cli/ugreen_leds_cli
```

Verify the hardware responds:

```bash
sudo modprobe i2c-dev
sudo /mnt/YOURPOOL/LEDs/cli/ugreen_leds_cli all -status
```

You should see `disk1`–`disk8`, `netdev`, and `power` listed.

### 2. Install the daemon

Drop `led-daemon.sh` into the same folder (alongside `cli/`):

```bash
cp led-daemon.sh /mnt/YOURPOOL/LEDs/led-daemon.sh
chmod 755 /mnt/YOURPOOL/LEDs/led-daemon.sh
```

The script finds the binary at `cli/ugreen_leds_cli` relative to its own location,
so keep that layout.

### 3. Test by hand

```bash
sudo /mnt/YOURPOOL/LEDs/led-daemon.sh &
sleep 3
# generate some pool I/O, watch the panel, then:
sudo pkill -f led-daemon.sh
```

### 4. Autostart on boot

In the TrueNAS UI: **System → Advanced → Init/Shutdown Scripts**, add two entries.

**Pre Init** — load the I2C driver early:

| Field | Value |
|-------|-------|
| Type | Command |
| Command | `modprobe i2c-dev` |
| When | Pre Init |

**Post Init** — launch the daemon:

| Field | Value |
|-------|-------|
| Type | Command |
| Command | `nohup bash /mnt/YOURPOOL/LEDs/led-daemon.sh >/dev/null 2>&1 &` |
| When | Post Init |

The `nohup … &` is required: Post Init waits for its command to return, and the
daemon runs forever, so it must be backgrounded or boot will hang.

Reboot and confirm:

```bash
pgrep -af led-daemon
```

## Configuration

All knobs are variables at the top of `led-daemon.sh`:

| Variable | Default | Meaning |
|----------|---------|---------|
| `OFF_START_MIN` | `21*60+30` (9:30 PM) | Start of the LEDs-off window (minutes since midnight) |
| `OFF_END_MIN` | `7*60` (7:00 AM) | End of the off window; wraps past midnight automatically |
| `BRIGHT_IDLE` / `BRIGHT_NET` / `BRIGHT_POWER` | `200` | Steady brightness (0–255) |
| `COLOR_POWER` | `255 255 255` | Power LED colour (white) |
| `COLOR_NET_UP` | `255 80 0` | LAN colour when up (orange) — raise green toward yellow, lower toward red |
| `COLOR_NET_DOWN` | `255 0 0` | LAN colour when all links down (red) |
| `BLINK_DARK` | `0.15` | Seconds the LED is held dark per activity blink |
| `ACTIVITY_THRESHOLD` | `2048` | Min disk sectors of I/O per poll to trigger a blink (512 B sectors; 2048 ≈ 1 MiB). Raise to ignore light chatter |
| `NET_THRESHOLD` | `1048576` | Min bytes of rx+tx per poll to blink the LAN LED (1 MiB) |
| `IO_POLL` | `0.3` | Counter poll interval (seconds) |
| `HEALTH_EVERY` | `60` | Slow-refresh cadence (pool health, SMART, link, schedule) in poll cycles |
| `BAYS` | `8` | Number of drive bays (LEDs `disk1`–`diskN`); set it to your model's count |

## Notes & gotchas

- **raidz pools blink in unison.** ZFS stripes every read/write across all vdev
  members, so disks in the same raidz vdev always light up together — that's
  correct, not a bug. Independent blinking only happens with mirrors or separate
  single-disk vdevs.
- **Disk-to-LED mapping** uses the HCTL host number: `X:0:0:0` → `disk(X+1)`.
  Check yours with `lsblk -S -o NAME,HCTL`. The "LAN" label on the panel is the
  `netdev` LED, separate from `disk1`–`disk8`. USB drives, and anything that is not
  at `X:0:0:0` or would land past `BAYS`, are ignored.
- **Only the disk at fault turns red.** The healthy disks of a degraded pool stay
  green, so the panel points at the one to replace. A disk that drops off the bus
  altogether leaves its bay dark, and the power LED turns red because its pool is
  degraded.
- **Lights follow a failure within one health refresh** (about 20 seconds with the
  defaults), not at the next morning switch-on.
- **Busy disks blink together.** Every LED with activity in a poll goes dark for the
  same `BLINK_DARK` moment, so a busy pool pulses in step.
- **Sleeping disks stay asleep.** SMART is read with `smartctl -n standby`; a disk in
  standby keeps its last known result.
- **Boot-pool `noexec`.** TrueNAS 24.10.1+ mounts the boot pool `noexec`; keeping
  the binary and script on a data pool avoids exit-code-137 failures.
- **If a TrueNAS upgrade breaks it**, first just re-run the daemon. If the binary
  itself stops working, recompile it with the one-liner in `build-cli.sh`.

## Credits

Built on top of [miskcoo/ugreen_leds_controller](https://github.com/miskcoo/ugreen_leds_controller),
which reverse-engineered the UGREEN LED I2C protocol and provides the `ugreen_leds_cli`
tool this daemon drives. DXP8800 Plus support references
[meyergru/ugreen_dxp8800_leds_controller](https://github.com/meyergru/ugreen_dxp8800_leds_controller).

## License

MIT — see [LICENSE](LICENSE).
