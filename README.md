# NixNAS

A declarative, encrypted NAS + automated nightly backup setup on NixOS.

Pair a NAS (running gitea, ZFS mirror, snapshots, daily scrubs) with a
laptop (running rsync backups, auto-updates, screen-locked overnight).
Everything is configured in plain NixOS modules; the only state outside
the configs is a small encryption-key file on the laptop.

Already running an earlier version? See [Upgrading](#upgrading).

## What you get

- **Encrypted ZFS mirror** on the NAS, using a key derived from a
  passphrase you memorize. If the laptop dies, you can re-derive the
  key from memory and recover all data.
- **Split encryption roots**: gitea stays unlocked all day, but your
  laptop backups are cryptographically sealed for ~23.9 hours a day
  and only unlocked for the duration of the nightly sync.
- **Hourly/daily/monthly snapshots** via sanoid, with point-in-time
  browsing (`/tank/backups/laptop/.zfs/snapshot/<name>/`) and `zfs diff`
  for change tracking.
- **Daily ZFS scrub** at 02:00 to catch silent disk corruption early.
- **Nightly "bracketed" rsync backup** of the laptop's home directory
  at 03:00, with sensible excludes for caches, container layers, and
  Steam. If the pool is over 85% full, the oldest backup snapshots are
  pruned first.
- **Auto-update + garbage collect + optimise + reboot** at 03:30–04:00
  on both machines.
- **Automatic gitea unlock** from the laptop after the nightly NAS reboot, so your git
  server comes back up after the nightly NAS reboot without manual
  intervention. A manual `unlock-nas` helper command is also provided
  for unscheduled reboots.
- **Gitea** running on the NAS for hosting personal repos, with state
  on the encrypted ZFS pool.
- **Recovery script** (`nas-recover.sh`) that walks you through
  unlocking the pool from a fresh machine if the laptop dies, with
  instructions for when the NAS dies too.
- **Upgrade script** (`upgrade.sh`) that moves an older install to the
  current layout and configs, and steps NixOS up to a newer release.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `laptop-setup.sh` | laptop, once | SSH keypair + `~/.config/nas-key` from your passphrase |
| `nas-configuration.nix` | NAS | the NAS's whole `/etc/nixos/configuration.nix` |
| `nas-setup.sh` | NAS, once | creates the encrypted pool and datasets |
| `laptop-configuration.nix` | laptop | module imported from your laptop's `configuration.nix` |
| `nas-recover.sh` | any Linux machine | disaster recovery |
| `upgrade.sh` | both | upgrades an existing install (see [Upgrading](#upgrading)) |

## Hardware assumptions

- A NAS-style machine with at least three drives:
  - One small drive for NixOS itself
  - Two larger drives of the same size for the ZFS mirror
- A laptop running NixOS, on the same local network as the NAS.

Different topologies work too — a single 3.5" drive instead of a mirror,
all three drives in a RAIDZ, more child datasets — but you'll need to
adjust the configs. The included scripts assume the mirror layout.

## Software assumptions

- NixOS installed on both machines, using channels (not flakes).
- ZFS userland tools (`zfs`, `zpool`) available — `nas-configuration.nix`
  enables this, but for recovery on a different machine you'll need a
  NixOS live ISO with ZFS enabled, or another distro with `zfsutils-linux`.

## Setup order

1. **Install NixOS** on both machines normally. `nixos-generate-config`
   produces each machine's `hardware-configuration.nix`.

2. **On the laptop, run `laptop-setup.sh`.** It generates an SSH keypair
   and an encryption-key file derived from a passphrase you choose. The
   passphrase is never stored — write it down somewhere safe.

3. **Edit `nas-configuration.nix`** to fill in:
   - `YOUR_HOSTID` — generate with `head -c4 /dev/urandom | od -A none -t x4`
     (or keep the NAS's existing host ID if it has one)
   - `YOUR_TIMEZONE` — e.g. `America/New_York`
   - `YOUR_USERNAME` — your normal user account
   - `YOUR_NAS_IP` — the NAS's static LAN IP (see
     [Hostname resolution](#hostname-resolution))
   - `LAPTOP_SSH_PUBKEY` — the pubkey printed by `laptop-setup.sh`
     (paste it into all three places it appears)
   - `system.stateVersion` — the NixOS release this NAS was **first**
     installed with. Never change it afterwards.

4. **Deploy the NAS config**: copy `nas-configuration.nix` to the NAS's
   `/etc/nixos/configuration.nix` and run `sudo nixos-rebuild switch`.
   Gitea won't start yet — expected, the pool doesn't exist.

5. **Run `nas-setup.sh` on the NAS**, giving it the encryption key and
   the two disk paths. All of this happens from your laptop's terminal;
   the NAS doesn't need a screen or keyboard.

   List the disks on the NAS to find their by-id paths:

   ```sh
   ssh YOUR_USERNAME@YOUR_NAS_IP 'ls -l /dev/disk/by-id/' | grep -v part
   ```

   Copy the two paths for your data drives, then:

   ```sh
   scp ~/.config/nas-key nas-setup.sh YOUR_USERNAME@YOUR_NAS_IP:/tmp/
   ssh -t YOUR_USERNAME@YOUR_NAS_IP \
     'sudo bash /tmp/nas-setup.sh /tmp/nas-key \
       /dev/disk/by-id/ata-... /dev/disk/by-id/ata-...'
   ssh YOUR_USERNAME@YOUR_NAS_IP 'shred -u /tmp/nas-key /tmp/nas-setup.sh'
   ```

   If you leave out the disk paths, the script lists the disks and asks
   for them. Either way it asks you to type `YES` before erasing them.

6. **Restart gitea on the NAS**: `sudo systemctl restart gitea`. It
   should now be reachable at `http://YOUR_NAS_IP:3000`.

7. **Edit `laptop-configuration.nix`** to fill in your username and the
   NAS IP, copy it to the laptop's `/etc/nixos/`, and import it from
   your existing `/etc/nixos/configuration.nix`:

   ```nix
   imports = [ ./hardware-configuration.nix ./laptop-configuration.nix ];
   ```

   Then run `sudo nixos-rebuild switch`.

8. **Test the loop**:

   ```sh
   sudo systemctl start nas-backup
   journalctl -u nas-backup -f
   ```

   The first run is slow (full copy); later runs only transfer changes.

## Daily operation

| Time | What happens |
|---|---|
| 02:00 | NAS scrubs the pool. |
| 03:00 | Laptop unlocks the backup dataset, prunes old snapshots if the pool is over 85% full, rsyncs your home directory to the NAS, and re-locks the dataset. |
| 03:30 | Both machines pull channel updates and rebuild. |
| 03:45 | Both machines garbage-collect the Nix store. |
| 03:50 | Both machines optimise the Nix store. |
| 04:00 | NAS reboots, unless a backup is still running, in which case it waits for it to finish (up to 3 hours). (The laptop doesn't reboot by default; uncomment the block in `laptop-configuration.nix` if you want it to.) |
| 04:05 | Laptop waits for the NAS to come back from its reboot, then unlocks the gitea dataset and restarts gitea. The backup dataset stays sealed until the next 03:00 sync. |

If the NAS reboots unexpectedly during the day, run `unlock-nas` on
the laptop to bring gitea back up.

To check status the next morning:

```sh
systemctl list-timers --all | grep -E 'nas-backup|unlock-nas|nightly-reboot'
ssh YOUR_USERNAME@YOUR_NAS_IP 'systemctl is-active gitea && mount | grep -c /tank'
```

The mount count should be 1 during the day (just gitea, since backups
are sealed), or 3 while the 03:00 backup is running.

It's also worth checking now and then that the nightly upgrade still
works, because a failed rebuild leaves the machine on its old system
without telling anyone:

```sh
journalctl -u nixos-upgrade -n 20
```

## Upgrading

`upgrade.sh` brings an existing install up to the current version.
It handles both earlier versions of this repo:

| Version | Pool layout | Notes |
|---|---|---|
| v1 (May 2026) | one encryption root, `tank/encrypted`, with `gitea`, `backups` and `backups/laptop` under it | shipped with `system.stateVersion = "25.11"` |
| v2 (September 2026) | split roots: `tank/gitea-enc`, `tank/backups-enc` | its gitea `DOMAIN` setting is rejected by current NixOS 26.05, so the nightly 03:30 upgrade fails on the NAS |
| v3 (December 2026) | same as v2 | configs carry a `nixnas-version: 3` line; the 04:00 NAS reboot can cut off a backup that runs longer than an hour |
| v4 (current) | same as v2 | the NAS reboot waits for a running backup, and the gitea unlock waits for the reboot |

Run it from a copy of this repo, NAS first, then the laptop, on the
same day and outside the 02:00–04:10 window. Start with `status`, which
changes nothing:

```sh
sudo bash upgrade.sh status
```

**On the NAS** (copy the repo over first; the key file is only needed
when the pool is still in the v1 layout):

```sh
scp -r /path/to/NixNAS YOUR_USERNAME@YOUR_NAS_IP:/tmp/nixnas
scp ~/.config/nas-key YOUR_USERNAME@YOUR_NAS_IP:/tmp/nixnas/
ssh -t YOUR_USERNAME@YOUR_NAS_IP \
  'cd /tmp/nixnas && sudo bash upgrade.sh nas /tmp/nixnas/nas-key --release 26.11'
ssh YOUR_USERNAME@YOUR_NAS_IP 'shred -u /tmp/nixnas/nas-key'
```

**On the laptop**:

```sh
sudo bash upgrade.sh laptop --release 26.11
```

What it does:

1. **v1 pool only:** makes `tank/encrypted/gitea` and
   `tank/encrypted/backups` into their own encryption roots and renames
   them to `tank/gitea-enc` and `tank/backups-enc`. They keep the same
   key, so your passphrase doesn't change, and since these are renames,
   no data is copied and all snapshots are kept. It checks the key file
   against the pool before changing anything, and offers to destroy the
   now-empty `tank/encrypted` afterwards (default: keep it, locked). If
   it's interrupted, run it again; it picks up where it stopped.
2. **Configs:** writes the new config next to your current one
   (`configuration.nix.new` or `laptop-configuration.nix.new`) with your
   username, NAS IP, host ID, time zone, SSH key and `stateVersion`
   carried over, shows you the diff, and installs it only if you say
   yes. The old file is kept as `*.pre-upgrade-<date>`. Anything else
   you changed by hand shows up as removed lines in the diff; add it
   to the `.new` file before saying yes. On the laptop, it refuses to
   install the new module while the NAS is still in the v1 layout.
3. **`--release 26.11`** (optional): moves the `nixos` channel forward
   one release at a time (a v1 install on 25.11 goes through 26.05
   first) and rebuilds at each step. If a rebuild fails, the channel is
   put back and the script stops. The NAS uses `nixos-rebuild boot`, so
   the new kernel and ZFS module arrive with the next reboot (the 04:00
   one is fine; run `unlock-nas` afterwards if you reboot by hand).
   `system.stateVersion` is never changed.

Add `--dry-run` to see every command it would run without changing
anything.

Things to know when coming from v1:

- The NAS config now allows **password logins for normal users**
  (root stays key-only). `nas-recover.sh` needs this to authorize a
  new laptop. Set `PasswordAuthentication = false` if you'd rather
  need console access for recovery.
- Don't run `zpool upgrade` just because `zpool status` suggests it.
  Newer pool features can stop older rescue systems from importing the
  pool.

## Recovery

If the laptop dies, the NAS keeps working but won't auto-unlock after
future reboots. Run `nas-recover.sh` on a fresh NixOS machine on the
same network: it re-derives the key from your memorized passphrase,
unlocks the NAS, authorizes the new machine and pulls your home
directory back.

If both die, move the two data disks to any machine with ZFS support
and follow the instructions at the top of `nas-recover.sh`:

- Import the pool (with `-f`, since it remembers a different host)
- Re-derive the encryption key from your passphrase
- Unlock both the gitea and backup encryption roots
- Mount everything and copy your data off

Keep a copy of `nas-recover.sh` somewhere outside the laptop: a USB
stick in a drawer, an email to yourself, a printout. The script can't
help you if it's only on the dead machine.

## Hostname resolution

The default configuration uses raw IP addresses everywhere. The NAS
should have a static IP — either reserve one in your router's DHCP
settings, or configure a static address on the NAS itself.

If you'd prefer hostnames like `nas.local`, enable Avahi on both
machines:

```nix
services.avahi = {
  enable = true;
  nssmdns4 = true;
  publish = { enable = true; addresses = true; workstation = true; };
  openFirewall = true;
};
```

Then replace `YOUR_NAS_IP` with `nas.local` throughout.

## Security model

- **Encryption at rest.** The ZFS data is encrypted with AES-256-GCM.
  The key is sha256 of a passphrase you choose. The passphrase itself
  is never written to disk; only the derived 64-character hex sits in
  `~/.config/nas-key` on the laptop. This lets you recover the key
  from memory if the laptop is lost.
- **Threat: someone steals just the data disks.** They get nothing —
  the key isn't on those disks. To brute-force the encryption they'd
  need to guess your passphrase, hash each guess, and try it. Choose a
  strong passphrase (4–5 random words minimum); SHA-256 is fast, so
  short/common passphrases will not survive.
- **Threat: someone steals the laptop and only the laptop.** They have
  the key file. The NAS is still on your network and theirs is not, so
  they can't directly unlock anything. Full-disk encryption on the
  laptop closes this hole.
- **Threat: someone compromises the NAS OS while it's running.** In a
  standard setup, an attacker with root access can read all data on the
  mounted disks. With split encryption roots, your laptop backups are
  sealed and inaccessible to the NAS OS for ~23.9 hours a day.
- **Threat: someone steals everything in your house.** Game over.
  ZFS-mirror-plus-snapshots is excellent integrity and uptime
  protection but not a substitute for off-site backup. For anything
  truly irreplaceable, also push to an external cloud or off-site
  machine.
- **Assumption: trusted LAN during initial setup.** The unlock command
  travels from laptop to NAS over SSH, which encrypts everything in
  transit — so passive WiFi sniffing yields ciphertext, not your key.
  Once the laptop has connected to the NAS once, the NAS's SSH host key
  is pinned in `~/.ssh/known_hosts`, and any later active MITM attempt
  fails with a loud host-key mismatch warning.

  The vulnerable window is the first SSH connection. The configs use
  `StrictHostKeyChecking=accept-new`, which trusts whatever host key the
  NAS presents that first time. If an attacker is positioned on your
  LAN during initial setup (e.g. your WiFi password leaked before you
  started), they could impersonate the NAS, capture the encryption key,
  and decrypt the disks.

  Best practice: do the initial setup over a wired connection or a
  network you trust. After the host key is pinned, an attacker with LAN
  access alone can no longer intercept the key in transit.

## Customization notes

- **Single disk instead of mirror:** change `mirror "$DISK1" "$DISK2"`
  in `nas-setup.sh` to just `"$DISK1"`. You lose redundancy.
- **RAIDZ instead of mirror (3+ disks):** change to
  `raidz "$DISK1" "$DISK2" "$DISK3"`. You'll need to prompt for the
  third disk path.
- **Different schedule:** edit the `OnCalendar` and `dates` strings in
  the configs. They use [systemd.time(7)](https://www.freedesktop.org/software/systemd/man/latest/systemd.time.html)
  syntax.
- **Different excludes for backup:** edit the `--exclude` list in the
  rsync script inside `laptop-configuration.nix`.
- **No gitea:** comment out the `services.gitea` block, the
  `systemd.services.gitea` block, and the corresponding
  `services.sanoid.datasets` entry. The rest works.

## License

See [LICENSE](LICENSE).

## Notes

This project includes code written by AI.
