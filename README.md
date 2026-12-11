# NixNAS

A declarative, encrypted NAS + automated nightly backup setup on NixOS.

Pair a NAS (ZFS mirror, snapshots, daily scrubs) with a laptop (nightly
rsync backups, auto-updates, screen-locked overnight). NixNAS is one
NixOS module that each machine fetches from this GitHub repo whenever
it rebuilds, switched on with two lines in its `configuration.nix`.
Nothing is copied into `/etc/nixos`, and the only state outside the
configs is a small encryption-key file on the laptop.

Already running an earlier version? See [Upgrading](#upgrading).

## What you get

- **Encrypted ZFS mirror** on the NAS, using a key derived from a
  passphrase you memorize. If the laptop dies, you can re-derive the
  key from memory and recover all data.
- **Sealed backups**: your laptop backups are cryptographically sealed
  for ~23.9 hours a day and only unlocked for the duration of the
  nightly sync. Nothing on the NAS can unlock them by itself.
- **Daily and monthly snapshots** of the backups via sanoid, with point-in-time
  browsing (`/tank/backups/laptop/.zfs/snapshot/<name>/`) and `zfs diff`
  for change tracking.
- **Daily ZFS scrub** at 02:00 to catch silent disk corruption early.
- **Nightly "bracketed" rsync backup** of the laptop's home directory
  at 03:00, with sensible excludes for caches, container layers, and
  Steam. If the pool is over 85% full, the oldest backup snapshots are
  pruned first.
- **Auto-update + garbage collect + optimise + reboot** at 03:30–04:00
  on both machines.
- **Packaged as a module**: the NAS's `configuration.nix` holds only
  ordinary machine setup plus two NixNAS lines. Schedules, snapshot
  counts and rsync excludes are options with sensible defaults (see
  [Options](#options)).
- **Extra datasets** for other services on the NAS, such as a mail
  backup, with one line each (see [Extra datasets](#extra-datasets)).
- **Recovery script** (`nas-recover.sh`) that walks you through
  unlocking the pool from a fresh machine if the laptop dies, with
  instructions for when the NAS dies too.
- **Upgrade script** (`upgrade.sh`) that moves an older install to the
  current layout and configs, and steps NixOS up to a newer release.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `nixnas/` | both | the NixNAS module, fetched from GitHub (see [Where the module comes from](#where-the-module-comes-from)) |
| `laptop-setup.sh` | laptop, once | SSH keypair + `~/.config/nas-key` from your passphrase |
| `nas-configuration.nix` | NAS | an example `/etc/nixos/configuration.nix` that switches the module on |
| `nas-setup.sh` | NAS, once | creates the encrypted pool and datasets |
| `laptop-configuration.nix` | laptop | two lines that switch the module on, imported from your laptop's `configuration.nix` |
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
- ZFS userland tools (`zfs`, `zpool`) available — the NixNAS module
  enables this on the NAS, but for recovery on a different machine you'll need a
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
   - `YOUR_USERNAME` — your normal user account (two places)
   - `LAPTOP_SSH_PUBKEY` — the pubkey printed by `laptop-setup.sh`
   - `system.stateVersion` — the NixOS release this NAS was **first**
     installed with. Never change it afterwards.

   The two lines that matter for NixNAS are these; the rest of the
   file is the usual machine setup (boot loader, host name, user):

   ```nix
   imports = [ ./hardware-configuration.nix (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ];
   nixnas.nas = { enable = true; adminUser = "you"; laptopSshKeys = [ "ssh-ed25519 AAAA... you@laptop" ]; };
   ```

   If you'd rather keep the `configuration.nix` that
   `nixos-generate-config` wrote, add those two lines and
   `networking.hostId` to it instead.

4. **Deploy the NAS config**: copy `nas-configuration.nix` to the NAS's
   `/etc/nixos/configuration.nix` and run `sudo nixos-rebuild switch`.
   The rebuild fetches NixNAS from GitHub, so the NAS needs internet
   access.

   ```sh
   scp nas-configuration.nix YOUR_USERNAME@YOUR_NAS_IP:/tmp/
   ssh -t YOUR_USERNAME@YOUR_NAS_IP \
     'sudo cp /tmp/nas-configuration.nix /etc/nixos/configuration.nix && sudo nixos-rebuild switch'
   ```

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

6. **Edit `laptop-configuration.nix`** to fill in your username and the
   NAS IP (see [Hostname resolution](#hostname-resolution)), copy it to
   the laptop's `/etc/nixos/`, and import it from your existing
   `/etc/nixos/configuration.nix`:

   ```nix
   imports = [ ./hardware-configuration.nix ./laptop-configuration.nix ];
   ```

   (Or put its two lines straight into `configuration.nix`:
   `(builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz")` in `imports`, and
   `nixnas.laptop = { enable = true; user = "you"; nasAddress = "192.168.1.50"; };`.)

   Then run `sudo nixos-rebuild switch`.

7. **Test the loop**:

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
| 04:00 | NAS reboots, unless a backup is still running, in which case it waits for it to finish (up to 3 hours). The laptop doesn't reboot unless you set `nixnas.laptop.nightlyReboot.enable = true`. |

The backup dataset stays sealed until the next 03:00 sync. Nothing
needs unlocking after a reboot, planned or not.

To check status the next morning:

```sh
systemctl list-timers --all | grep -E 'nas-backup|nightly-reboot'
journalctl -u nas-backup -n 20
ssh YOUR_USERNAME@YOUR_NAS_IP 'mount | grep -c /tank/backups'
```

The mount count should be 0 during the day (backups are sealed), or 2
while the 03:00 backup is running.

It's also worth checking now and then that the nightly upgrade still
works, because a failed rebuild leaves the machine on its old system
without telling anyone:

```sh
journalctl -u nixos-upgrade -n 20
```

## Where the module comes from

Both configs import NixNAS with

```nix
(builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz")
```

so every `nixos-rebuild` downloads the current `main` branch into the
Nix store and builds from that. There's no copy in `/etc/nixos` and no
extra channel to keep in sync. Nix reuses a download for up to an hour,
and the nightly 03:30 upgrade picks up whatever is on `main` by then.

Three things follow from that:

- **A rebuild needs GitHub.** If GitHub can't be reached (and the last
  download is over an hour old), the rebuild stops with an error and
  the machine keeps running its current system. The nightly upgrade
  just tries again the next night.
- **Whatever is on `main` reaches both machines**, as root, at their
  next rebuild. Merge to `main` only what you're ready to run.
- **You can pin it.** To stay on one version until you choose to move,
  point at a commit and give its hash. Nix then keeps that copy for
  good, and it works offline:

  ```nix
  (builtins.fetchTarball {
    url = "https://github.com/ChickenWhisperer/NixNAS/archive/<commit>.tar.gz";
    sha256 = "<hash>";  # nix-prefetch-url --unpack <that url>
  })
  ```

To try changes before pushing them, import a local checkout instead,
such as `/home/you/NixNAS`, and switch back afterwards.

## Options

Everything has a default that matches the schedule above, so only
`enable` and the few values marked *required* need setting. Set them
in `configuration.nix` (or `laptop-configuration.nix`).

| Option | Default | What it does |
|---|---|---|
| `nixnas.nas.enable` | `false` | turns the machine into the NAS |
| `nixnas.nas.laptopSshKeys` | *required* | the laptop's SSH public key(s) |
| `nixnas.nas.adminUser` | `null` | your NAS account; the laptop key is authorized for it too |
| `nixnas.nas.passwordAuthentication` | `true` | SSH password logins for normal users (needed by `nas-recover.sh`) |
| `nixnas.nas.scrubTime` | `"*-*-* 02:00:00"` | daily scrub |
| `nixnas.nas.snapshots.daily` / `.monthly` | `30` / `6` | backup snapshots to keep |
| `nixnas.nas.datasets.<name>` | `{ }` | an extra unencrypted dataset `tank/<name>` (see [Extra datasets](#extra-datasets)) |
| `nixnas.nas.datasets.<name>.mountpoint` | `"/tank/<name>"` | where a new dataset is mounted |
| `nixnas.nas.datasets.<name>.snapshots` | `true` | daily and monthly snapshots, same counts as the backups |
| `nixnas.nas.nightlyReboot.enable` | `true` | the 04:00 reboot |
| `nixnas.nas.nightlyReboot.time` | `"*-*-* 04:00:00"` | when to reboot |
| `nixnas.nas.nightlyReboot.maxWaitForBackup` | `180` | minutes the reboot waits for a running backup |
| `nixnas.laptop.enable` | `false` | turns on the nightly backup |
| `nixnas.laptop.user` | *required* | your username; its home directory is backed up |
| `nixnas.laptop.nasAddress` | *required* | the NAS's IP or hostname |
| `nixnas.laptop.backupTime` | `"*-*-* 03:00:00"` | when to back up |
| `nixnas.laptop.pruneAbovePercent` | `85` | prune old backup snapshots while the pool is fuller than this |
| `nixnas.laptop.extraExcludes` | `[ ]` | more rsync excludes, on top of the built-in list (`excludes`) |
| `nixnas.laptop.nightlyReboot.enable` | `false` | reboot the laptop at `nightlyReboot.time` (04:15), after the backup |
| `nixnas.laptop.home`, `.keyFile`, `.sshKey` | `/home/<user>/...` | paths, if yours differ |
| `nixnas.maintenance.enable` | `true` on either machine | nightly channel update, garbage collection, store optimise |
| `nixnas.maintenance.upgradeTime` / `.gcTime` / `.optimiseTime` | `"03:30"` / `"03:45"` / `"03:50"` | when they run |

For example, to skip a big folder and keep two weeks of daily snapshots:

```nix
nixnas.laptop.extraExcludes = [ "Videos/raw" ];   # on the laptop
nixnas.nas.snapshots.daily = 14;                 # on the NAS
```

### Extra datasets

Other services on the NAS can get their own space on the mirror. Each
entry under `nixnas.nas.datasets` becomes a dataset `tank/<name>`:

```nix
nixnas.nas.datasets.gmail = { };   # tank/gmail, mounted at /tank/gmail
nixnas.nas.datasets.media = { mountpoint = "/srv/media"; snapshots = false; };
```

- **Created for you:** after the pool is imported at boot, and on every
  `nixos-rebuild switch`, a missing dataset is created and mounted. If
  the pool didn't import (a missing disk), the step is skipped and the
  system boots as usual.
- **Existing datasets are left alone:** NixNAS only mounts them. It
  never changes their properties, so changing `mountpoint` later has no
  effect on a dataset that already exists; use
  `zfs set mountpoint=/new/path tank/<name>` yourself.
- **Not encrypted.** `tank/backups-enc` is locked except while the
  laptop backs up, so a service that writes at night couldn't use it.
  Anything you put in an extra dataset is readable by anyone with the
  disks. Keep that in mind for something like a mail archive.
- **Snapshots:** with `snapshots = true` (the default), sanoid keeps
  `nixnas.nas.snapshots.daily` daily and `.monthly` monthly snapshots,
  including any child datasets.
- **Removing an entry never deletes data.** The dataset stays on the
  pool, no longer snapshotted. To remove it for good, check what's in
  it and then run `sudo zfs destroy -r tank/<name>` yourself; that
  can't be undone.
- **Names:** a plain name, no slashes. `backups`, `backups-enc`,
  `gitea` and `gitea-enc` are taken, and a mountpoint can't be under
  `/tank/backups` or `/tank/gitea`.

The new dataset is owned by root. A service that writes as another
user should create its own folder inside it (for example with
`systemd.tmpfiles.rules`).

## Upgrading

`upgrade.sh` brings an existing install up to the current version.
It handles both earlier versions of this repo:

| Version | Pool layout | Notes |
|---|---|---|
| v1 (May 2026) | one encryption root, `tank/encrypted`, with `gitea`, `backups` and `backups/laptop` under it | shipped with `system.stateVersion = "25.11"` |
| v2 (September 2026) | split roots: `tank/gitea-enc`, `tank/backups-enc` | its gitea `DOMAIN` setting is rejected by current NixOS 26.05, so the nightly 03:30 upgrade fails on the NAS |
| v3 (December 2026) | same as v2 | configs carry a `nixnas-version: 3` line; the 04:00 NAS reboot can cut off a backup that runs longer than an hour |
| v4 (December 2026) | same as v2 | the NAS reboot waits for a running backup, and the gitea unlock waits for the reboot |
| v5 (current) | `tank/backups-enc`; `tank/gitea-enc` kept but unused | NixNAS is a module fetched from GitHub, switched on with a couple of options; gitea is removed (see [Retiring gitea](#retiring-gitea)) |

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
   them to `tank/gitea-enc` and `tank/backups-enc` (gitea's data is
   kept; see [Retiring gitea](#retiring-gitea)). They keep the same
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
   to the `.new` file before saying yes (as options where one fits,
   such as `nixnas.laptop.extraExcludes`). On the laptop, it refuses to
   install the new module while the NAS is still in the v1 layout. A
   config you wrote yourself that already sets `nixnas.nas` or
   `nixnas.laptop` is left alone.
3. **`--release 26.11`** (optional): moves the `nixos` channel forward
   one release at a time (a v1 install on 25.11 goes through 26.05
   first) and rebuilds at each step. If a rebuild fails, the channel is
   put back and the script stops. The NAS uses `nixos-rebuild boot`, so
   the new kernel and ZFS module arrive with the next reboot (the 04:00
   one is fine).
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

## Retiring gitea

NixNAS v5 no longer runs gitea. Upgrading removes the service, the
`gitea-admin` helper, port 3000, the gitea snapshots and the laptop's
04:05 unlock, but it **deletes nothing**: your repositories are still
in the encrypted `tank/gitea-enc` dataset. After the next NAS reboot
that dataset stays locked, and it keeps its last snapshots and the
space it uses until you remove it yourself.

When you're ready, from the laptop:

1. Unlock and mount it, and look around:

   ```sh
   ssh root@YOUR_NAS_IP 'zfs load-key tank/gitea-enc; zfs mount tank/gitea-enc' < ~/.config/nas-key
   ssh root@YOUR_NAS_IP 'ls /tank/gitea/repositories'
   ```

2. Copy out anything you want to keep. The simplest is to take the
   whole folder:

   ```sh
   rsync -a root@YOUR_NAS_IP:/tank/gitea/ ~/gitea-archive/
   ```

   The repositories (wikis included) are ordinary bare git repos under
   `repositories/<owner>/`, so you can `git clone` them straight from
   the copy. Files you stored with Git LFS are under `data/lfs/`, and
   issues and pull requests are in gitea's database under `data/`.

3. Once you're sure you have everything, destroy the dataset and its
   snapshots. This can't be undone:

   ```sh
   ssh root@YOUR_NAS_IP 'zfs destroy -r tank/gitea-enc'
   ```

If you skip step 3, nothing breaks; the dataset just sits there, locked.

## Recovery

If the laptop dies, the NAS keeps working and your backups stay
sealed. Run `nas-recover.sh` on a fresh NixOS machine on the same
network: it re-derives the key from your memorized passphrase,
unlocks the NAS, authorizes the new machine and pulls your home
directory back.

If both die, move the two data disks to any machine with ZFS support
and follow the instructions at the top of `nas-recover.sh`:

- Import the pool (with `-f`, since it remembers a different host)
- Re-derive the encryption key from your passphrase
- Unlock the backup encryption root (and `tank/gitea-enc` too, if you
  haven't retired it yet)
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

Then set `nixnas.laptop.nasAddress = "nas.local";` on the laptop, and
use `nas.local` in place of `YOUR_NAS_IP` in the commands here.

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
  This covers the laptop backups only: any
  [extra datasets](#extra-datasets) are not encrypted.
- **Threat: someone steals the laptop and only the laptop.** They have
  the key file. The NAS is still on your network and theirs is not, so
  they can't directly unlock anything. Full-disk encryption on the
  laptop closes this hole.
- **Threat: someone compromises the NAS OS while it's running.** In a
  standard setup, an attacker with root access can read all data on the
  mounted disks. Your laptop backups are sealed and inaccessible to
  the NAS OS for ~23.9 hours a day.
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
- **Different schedule:** set the time options (see [Options](#options)).
  They use [systemd.time(7)](https://www.freedesktop.org/software/systemd/man/latest/systemd.time.html)
  syntax.
- **Different excludes for backup:** add to `nixnas.laptop.extraExcludes`,
  or replace the built-in list with `nixnas.laptop.excludes`.
- **Anything the options don't cover:** set ordinary NixOS options in
  `configuration.nix`; they merge with the module's.

## License

See [LICENSE](LICENSE).

## Notes

This project includes code written by AI.
