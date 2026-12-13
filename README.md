# agy-brain-tmpfs

A Linux + `systemd` temporary mitigation tool that mounts Google Antigravity's `brain/` directory (Desktop and/or `agy` CLI) on a dynamic `tmpfs` RAM disk with periodic, pre-sleep, and pre-shutdown persistence back to SSD.

> **Why this exists:** Google Antigravity currently has a severe background task log write-amplification bug ([google-antigravity/antigravity-cli#1641](https://github.com/google-antigravity/antigravity-cli/issues/1641)), where active background tasks truncate and rewrite the entire `task-*.log` file from scratch once per second instead of appending. Moving `brain/` into `tmpfs` while excluding `**/.system_generated/tasks/` from disk sync eliminates that SSD wear until Google ships an official fix.

> **Platform & Risk Notice**
> * **Linux + `systemd` only** (not for macOS or Windows).
> * `tmpfs` lives in RAM: if your machine experiences an unexpected hard power-off or kernel crash, changes made since the last successful sync (default every **5 minutes**) will be lost. Your project workspace files and `conversations/*.db` stay on SSD and are not moved into RAM.
> * Once Google officially fixes `#1641`, run `sudo ./uninstall.sh` to restore your directories back to disk cleanly.

---

## Features

* **Supports both Desktop & CLI**: Automatically detects `~/.gemini/antigravity/brain` (Desktop) and `~/.gemini/antigravity-cli/brain` (CLI), or pick one via `--target desktop|cli|both`.
* **Safe RAM defaults + online resize**: Defaults to `8G` for Desktop and `4G` for CLI (`tmpfs` allocates RAM **on demand**, only consuming what is actually stored). Zero sizes (`0`, `0G`, etc.) are rejected so `tmpfs` never runs unbounded. Supports live zero-downtime resizing (`sudo agy-brain-tmpfs-sync resize 16G`).
* **Strict persistence & safety guards**:
  * **Strict load (`rc=0`)**: Initial restore from `brain.disk` to RAM must succeed with `rsync` exit code `0` and a verified sentinel write. Any lock, rsync, or sentinel failure aborts and blocks reverse sync from touching `brain.disk`.
  * **Nanosecond change detection**: Uses `rsync --modify-window=-1` so same-second equal-size edits are never skipped.
  * **Safe default (`SYNC_DELETE=0`)**: Automatic deletion propagation to `brain.disk` is disabled by default until you verify your recovery flow (note: while `SYNC_DELETE=0`, files deleted in RAM remain in `brain.disk` and will reappear after a reload/reboot).
  * **Strict shutdown & uninstall guards**: Shutdown (`ExecStop`) and `uninstall.sh` use `sync-strict` (`rc=0`). `uninstall.sh` aborts and preserves `tmpfs` on any pre-check or sync failure.
  * **Target-shrinkage & capacity pre-checks**: `install.sh` validates that requested `tmpfs` capacity fits existing non-task data (with headroom), refuses to silently drop an already-active target on reinstall, and rolls back automatically if a fresh install fails mid-way.
  * **Automatic `btrfs` CoW backup**: On `btrfs`, first-time install creates an instant zero-extra-space independent backup (`brain.pre-tmpfs-backup`).
  * **Auto-adapts to kernel & user**: Dynamically generates systemd units for your user/UID/GID and automatically enables `noswap` on Linux kernels ≥ 6.4.
* **Automatic sync triggers** (all exclude `**/.system_generated/tasks/`):
  * Every **5 minutes** (`AccuracySec=15s`)
  * Before **suspend / hibernate** (`/usr/lib/systemd/system-sleep/agy-brain-tmpfs-sleep`)
  * Before **shutdown / reboot** (`agy-brain-tmpfs.service` `ExecStop` via `sync-strict`)
* **Temporary switch back to SSD (`pause` / `resume`)**: Safely bind-mounts `brain.disk` onto `brain` for the current boot without uninstalling, with automatic rollback to `tmpfs` if `pause` fails mid-way and intermediate/mixed-state recovery in `resume`.

---

## Quick Start

### 1. Run isolated self-test (optional, no `sudo` needed)

Verifies task-log exclusion, same-second equal-size overwrites, failed-load protection, `SYNC_DELETE=0/1`, and strict sync guards in a temporary directory without touching `~/.gemini`:

```bash
./test-isolated.sh
```

### 2. Install & Enable

1. **Completely quit Antigravity / `agy` CLI** (`Ctrl+Q`, make sure no background `language_server` remains).
2. Run the installer:
   ```bash
   # Auto-detect Desktop and/or CLI (Desktop 8G, CLI 4G, sync every 5min)
   sudo ./install.sh

   # Or customize options:
   sudo ./install.sh --target desktop --size 8G --interval 5min
   sudo ./install.sh --target both --size 16G --cli-size 4G
   ```
3. Confirm `Mode: ACTIVE (tmpfs in RAM)` and `Sentinel: OK`, then reopen Antigravity.

---

## Daily Commands

```bash
# Check mount status, RAM usage, last load/sync times, and consecutive failures
agy-brain-tmpfs-sync status

# Trigger an immediate sync to SSD (e.g., right after quitting Antigravity)
agy-brain-tmpfs-sync sync

# Resize tmpfs online without quitting Antigravity (also persists across reboots)
sudo agy-brain-tmpfs-sync resize 16G           # defaults to first target (desktop)
sudo agy-brain-tmpfs-sync resize 8G cli        # resize CLI target specifically

# Temporarily switch back to SSD for the current boot (quit Antigravity first)
sudo agy-brain-tmpfs-sync pause

# Resume tmpfs from SSD (quit Antigravity first; reboots also resume automatically)
sudo agy-brain-tmpfs-sync resume

# Inspect sync service logs
journalctl -u agy-brain-tmpfs.service -u agy-brain-tmpfs-sync.service -n 50
```

> **Note:** Never run plain `umount` directly on `brain/` while active — underneath the mount point is an empty directory while your persistent files live in `brain.disk/`. Always use `pause` or `uninstall.sh`.

### Enabling deletion propagation (optional)

While `SYNC_DELETE=0` (the default), files you delete in RAM are **not** removed from `brain.disk` and will reappear on the next reload or reboot. Once you have verified reboot, sleep, and `pause`/`resume` on your machine, edit `/etc/default/agy-brain-tmpfs` to enable deletion propagation:

```bash
SYNC_DELETE=1
```

---

## Uninstall & Roll Back

When Google ships an official fix for `#1641` (or anytime you want to revert):

1. Completely quit Antigravity / `agy` CLI.
2. Run:
   ```bash
   sudo ./uninstall.sh
   ```

The script performs a strict final sync (`rc=0`), disables and removes all systemd units and hooks, unmounts `tmpfs`, and restores `brain.disk/` back to `brain/`.

---

## License

[MIT](LICENSE)
