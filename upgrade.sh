#!/usr/bin/env bash
#
# upgrade.sh — bring an existing NixNAS install up to the current version
# of this repo, and optionally move it to a newer NixOS release.
#
# Both earlier versions of NixNAS are supported:
#
#   v1 (May 2026)        One encryption root, tank/encrypted, with
#                        gitea, backups and backups/laptop as children.
#                        The laptop unlocks the whole pool at 04:05.
#                        Shipped with system.stateVersion = "25.11".
#
#   v2 (September 2026)  Split encryption roots, tank/gitea-enc and
#                        tank/backups-enc (the current pool layout), but
#                        an older laptop module and old logind option names.
#                        Its gitea DOMAIN setting no longer evaluates on
#                        current NixOS 26.05, so nightly upgrades fail.
#
#   v3 (December 2026)   Same pool layout as v2. Config files carry a
#                        "nixnas-version: N" marker so this script can
#                        tell versions apart.
#
#   v4 (December 2026)   The NAS's nightly reboot waits for a running
#                        backup instead of cutting it off, and the
#                        laptop's gitea unlock waits for that reboot.
#
#   v5 (this version)    NixNAS is a NixOS module in /etc/nixos/nixnas,
#                        switched on with a couple of options. gitea is
#                        gone; its dataset (tank/gitea-enc) is kept, not
#                        deleted. See "Retiring gitea" in the README.
#
# Run from a checkout of this repo (the script uses the .nix files next
# to it as templates), as root, on each machine. NAS first, then the
# laptop, on the same day and outside the 02:00-04:10 nightly window (later if a
# backup is still running):
#
#   sudo ./upgrade.sh status
#       Report what version each part is at. Changes nothing.
#
#   sudo ./upgrade.sh nas [KEYFILE] [--release 26.11] [--dry-run]
#       On the NAS. KEYFILE (the laptop's ~/.config/nas-key) is only
#       needed when the pool is still in the v1 layout. Copy it over the
#       same way as for nas-setup.sh, and shred it afterwards:
#         scp ~/.config/nas-key upgrade.sh *.nix YOUR_USERNAME@YOUR_NAS_IP:/tmp/nixnas/
#
#   sudo ./upgrade.sh laptop [--release 26.11] [--dry-run]
#       On the laptop.
#
# What it does:
#   1. v1 pool only: turns tank/encrypted/gitea and tank/encrypted/backups
#      into their own encryption roots (same key, same passphrase) and
#      renames them to tank/gitea-enc and tank/backups-enc. These are
#      metadata operations: no data is copied, snapshots are kept.
#   2. Copies the nixnas/ module folder to /etc/nixos/nixnas (showing the
#      diff and asking first when one is already there; the old folder
#      is kept as nixnas.pre-upgrade-<date>).
#   3. Writes an updated config next to your current one (*.new) with
#      your values (username, NAS IP, host ID, time zone, SSH key and
#      stateVersion) carried over, shows the diff, and installs it only
#      if you say so. The old file is kept as *.pre-upgrade-<date>.
#   4. With --release, moves the 'nixos' channel forward one release at
#      a time up to the one you name, rebuilding at each step. If a
#      rebuild fails, the channel is put back and the script stops.
#      system.stateVersion is never changed.
#
# --dry-run prints every command that would change something instead
# of running it. It still writes the *.new config so you can read it.
#

set -euo pipefail
shopt -u patsub_replacement 2>/dev/null || true   # bash 5.2: '&' stays literal in ${x//a/b}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NIXOS_DIR="${NIXOS_DIR:-/etc/nixos}"
STAMP="$(date +%Y%m%d-%H%M%S)"
CURRENT_VERSION=5
MODULE_CHANGED=0
INSTALLED=0
TEMPLATE=""

DRY_RUN=0
RELEASE=""
KEYFILE=""
COMMAND=""

# ---------------------------------------------------------------- helpers

die()  { echo "Error: $*" >&2; exit 1; }
warn() { echo "Warning: $*" >&2; }
note() { echo; echo "==> $*"; }

run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '[dry-run]'; printf ' %q' "$@"; echo
  else
    "$@"
  fi
}

confirm() {
  if [ "$DRY_RUN" = 1 ]; then echo "$1 [dry-run: assuming yes]"; return 0; fi
  local reply
  read -rp "$1 [y/N] " reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

confirm_yes() {
  if [ "$DRY_RUN" = 1 ]; then echo "[dry-run: assuming YES]"; return 0; fi
  local reply
  read -rp "Type 'YES' to continue: " reply
  [ "$reply" = "YES" ]
}

usage() {
  sed -n '/^# Run from a checkout/,/^# What it does/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
  exit 1
}

need_root() { [ "$EUID" -eq 0 ] || die "Run as root (sudo $0 $COMMAND ...)."; }

nightly_window_check() {
  local h; h=$((10#$(date +%H)))
  if [ "$h" -ge 2 ] && [ "$h" -lt 5 ]; then
    warn "It's $(date +%H:%M). The nightly scrub/backup/upgrade/reboot jobs run between 02:00 and 04:10."
    confirm "Carry on anyway?" || exit 1
  fi
}

# Print the first capture group of an extended regex, first match only.
extract() { sed -n -E "s/$2/\\1/p" "$1" | head -n1; }

# ---------------------------------------------------------------- ZFS helpers

ds_exists() { zfs list -H -o name "$1" &>/dev/null; }
zget()      { zfs get -H -o value "$1" "$2"; }

# v1 | split | partial | none
# "split" is the current layout: tank/backups-enc as its own encryption
# root (with or without the retired tank/gitea-enc next to it).
pool_layout() {
  zpool list tank &>/dev/null || { echo none; return; }
  local old=0 new=0
  ds_exists tank/encrypted/gitea   && old=1
  ds_exists tank/encrypted/backups && old=1
  ds_exists tank/gitea-enc         && new=1
  ds_exists tank/backups-enc       && new=1
  if   [ "$old" = 1 ] && [ "$new" = 1 ]; then echo partial
  elif [ "$old" = 1 ]; then echo v1
  elif ds_exists tank/backups-enc; then echo split
  else echo none
  fi
}

# ---------------------------------------------------------------- config helpers

# v1 ... v5 | module | unknown
# "module" is a config you wrote yourself that switches on the NixNAS
# module (nixnas.nas or nixnas.laptop) without the template's marker
# line. Such a config is left alone; only the module folder is updated.
config_version() {
  local f="$1" marker
  marker="$(extract "$f" '.*nixnas-version:[[:space:]]*([0-9]+).*')"
  if [ -n "$marker" ]; then echo "v$marker"; return; fi
  if grep -qE 'nixnas\.(nas|laptop)' "$f"; then echo module; return; fi
  # v2 files mention tank/encrypted in a comment, so test v2 first.
  if grep -q 'tank/gitea-enc\|tank/backups-enc' "$f"; then echo v2; return; fi
  if grep -q 'tank/encrypted' "$f"; then echo v1; return; fi
  echo unknown
}

config_is_current() { [ "$1" = "v$CURRENT_VERSION" ] || [ "$1" = module ]; }

module_version() { # dir
  local f="$1/default.nix"
  [ -f "$f" ] || { echo none; return; }
  echo "v$(extract "$f" '.*nixnas-version:[[:space:]]*([0-9]+).*')"
}

check_value() { # name value
  [ -n "$2" ] || die "Couldn't find $1 in your current config. Merge the new template by hand."
  case "$2" in
    YOUR_*|LAPTOP_SSH_PUBKEY) die "$1 in your current config is still the placeholder '$2'." ;;
  esac
}

render_nas_config() { # current-config -> stdout
  local f="$1" hostid tz user pubkey sv t
  hostid="$(extract "$f" '^[[:space:]]*networking\.hostId[[:space:]]*=[[:space:]]*"([^"]+)".*')"
  tz="$(extract "$f" '^[[:space:]]*time\.timeZone[[:space:]]*=[[:space:]]*"([^"]+)".*')"
  user="$(sed -n -E 's/^[[:space:]]*users\.users\.([A-Za-z_][A-Za-z0-9_-]*)[[:space:]]*=[[:space:]]*\{.*/\1/p' "$f" \
          | grep -vx -e backup -e root | head -n1 || true)"
  pubkey="$(extract "$f" '.*"((ssh-|ecdsa-|sk-)[^"]+)".*')"
  sv="$(extract "$f" '^[[:space:]]*system\.stateVersion[[:space:]]*=[[:space:]]*"([^"]+)".*')"

  check_value "networking.hostId" "$hostid"
  check_value "time.timeZone" "$tz"
  check_value "your admin user (users.users.<name>)" "$user"
  check_value "the laptop's SSH public key" "$pubkey"
  check_value "system.stateVersion" "$sv"

  t="$(cat "$SCRIPT_DIR/nas-configuration.nix")"
  t="${t//YOUR_HOSTID/$hostid}"
  t="${t//YOUR_TIMEZONE/$tz}"
  t="${t//YOUR_USERNAME/$user}"
  t="${t//LAPTOP_SSH_PUBKEY/$pubkey}"
  printf '%s\n' "$t" | sed -E "s/^([[:space:]]*system\.stateVersion[[:space:]]*=[[:space:]]*\")[^\"]*(\".*)$/\1${sv}\2/"
}

laptop_config_values() { # current-config -> "user ip"
  local f="$1" user ip
  # v4 and older: User = "..." and root@IP; v5: user = "..." and nasAddress = "...".
  user="$(extract "$f" '.*[^A-Za-z]User[[:space:]]*=[[:space:]]*"([^"]+)".*')"
  [ -n "$user" ] || user="$(extract "$f" '.*[^A-Za-z]user[[:space:]]*=[[:space:]]*"([^"]+)".*')"
  ip="$(extract "$f" ".*root@([A-Za-z0-9._:-]+).*")"
  [ -n "$ip" ] || ip="$(extract "$f" '.*nasAddress[[:space:]]*=[[:space:]]*"([^"]+)".*')"
  check_value "your username" "$user"
  check_value "the NAS address" "$ip"
  echo "$user $ip"
}

render_laptop_config() { # user ip -> stdout
  local t
  t="$(cat "$SCRIPT_DIR/laptop-configuration.nix")"
  t="${t//YOUR_USERNAME/$1}"
  t="${t//YOUR_NAS_IP/$2}"
  printf '%s\n' "$t"
}

# Copy this repo's nixnas/ folder to $NIXOS_DIR/nixnas, showing the diff
# and asking first. Sets MODULE_CHANGED=1 when it copied something.
# Returns 1 if you said no.
install_module() {
  local src="$SCRIPT_DIR/nixnas" dst="$NIXOS_DIR/nixnas"
  [ -f "$src/default.nix" ] || die "$src not found. Run this from a full copy of the NixNAS repo."
  if [ -d "$dst" ] && diff -qr "$dst" "$src" >/dev/null 2>&1; then
    note "The NixNAS module in $dst is up to date."
    return 0
  fi
  if [ -d "$dst" ]; then
    note "Proposed changes to the NixNAS module in $dst"
    diff -ru "$dst" "$src" || true
    echo
    echo "Lines starting with '-' are in your current module but not the new one."
    echo "Keep your own changes in configuration.nix (as options), not in $dst."
  else
    note "Installing the NixNAS module to $dst"
  fi
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] would copy $src to $dst"
    MODULE_CHANGED=1
    return 0
  fi
  if confirm "Install the module now? (a folder already there is kept as $dst.pre-upgrade-$STAMP)"; then
    if [ -e "$dst" ]; then mv "$dst" "$dst.pre-upgrade-$STAMP"; fi
    cp -r "$src" "$dst"
    echo "Installed $dst."
    MODULE_CHANGED=1
    return 0
  fi
  echo "Left $dst unchanged."
  return 1
}

# Show the diff, then install on request. Returns 1 if not installed.
install_config() { # target new-file
  local target="$1" new="$2"
  note "Proposed changes to $target"
  diff -u "$target" "$new" || true
  cat <<EOF

Lines starting with '-' are in your current file but not in the new one.
If any of them are your own additions (extra rsync excludes, Avahi,
extra packages, ...), add them to $new before installing.
EOF
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] would back up $target to $target.pre-upgrade-$STAMP and install $new"
    return 0
  fi
  if confirm "Install it now? (the current file is kept as $target.pre-upgrade-$STAMP)"; then
    cp -p "$target" "$target.pre-upgrade-$STAMP"
    cp "$new" "$target"
    echo "Installed. Backup: $target.pre-upgrade-$STAMP"
    return 0
  fi
  echo "Left $target unchanged. The new version is at $new."
  return 1
}

# ---------------------------------------------------------------- NixOS release upgrade

rel_num()      { local y="${1%.*}" m="${1#*.}"; echo $((10#$y * 100 + 10#$m)); }
next_release() {
  local y="${1%.*}" m="${1#*.}"
  if [ "$m" = "05" ]; then echo "$y.11"; else printf '%02d.05\n' $((10#$y + 1)); fi
}
channel_url()     { nix-channel --list | awk '$1 == "nixos" { print $2 }'; }
release_of_url()  { sed -n -E 's#.*/nixos-([0-9]{2}\.(05|11))(-small)?/?$#\1#p' <<<"$1"; }

upgrade_release() { # target-release rebuild-mode(boot|switch)
  local target="$1" mode="$2" url cur base suffix="" prev prev_url step
  [[ "$target" =~ ^[0-9]{2}\.(05|11)$ ]] || die "--release takes a NixOS release such as 26.11."

  url="$(channel_url)"
  [ -n "$url" ] || die "No 'nixos' channel (see nix-channel --list). Flake-based systems aren't handled by this script."
  cur="$(release_of_url "$url")"
  [ -n "$cur" ] || die "Can't read a release number from the channel $url (unstable?). Change it by hand."

  if [ "$(rel_num "$target")" -le "$(rel_num "$cur")" ]; then
    note "Already on NixOS $cur; no release upgrade needed."
    return 0
  fi

  [[ "$url" == *-small* ]] && suffix="-small"
  base="${url%/nixos-*}"
  prev="$cur"; prev_url="$url"; step="$cur"

  while [ "$(rel_num "$step")" -lt "$(rel_num "$target")" ]; do
    step="$(next_release "$step")"
    note "NixOS $prev -> $step (nixos-rebuild $mode)"
    run nix-channel --add "$base/nixos-$step$suffix" nixos
    if ! run nix-channel --update nixos || ! run nixos-rebuild "$mode"; then
      echo >&2
      echo "The rebuild for $step failed. Putting the channel back to $prev_url." >&2
      run nix-channel --add "$prev_url" nixos
      run nix-channel --update nixos || true
      die "Stopped at NixOS $prev. The release notes for $step list renamed and removed options; fix the error above and re-run."
    fi
    prev="$step"; prev_url="$base/nixos-$step$suffix"
  done

  note "Now on the NixOS $target channel. system.stateVersion was left alone on purpose."
}

# ---------------------------------------------------------------- NAS: v1 -> split roots

migrate_one() { # old new
  local old="$1" new="$2"
  ds_exists "$old" || return 0
  ds_exists "$new" && die "Both $old and $new exist. Not guessing which one is right; sort it out by hand."
  if [ "$DRY_RUN" = 1 ] || [ "$(zget encryptionroot "$old")" != "$old" ]; then
    # Same wrapping key as before, so the same passphrase unlocks it.
    run zfs change-key -o keyformat=hex -o keylocation="file://$KEYFILE" "$old"
  fi
  run zfs rename "$old" "$new"
}

migrate_v1_pool() {
  [ -n "$KEYFILE" ] || die "The pool is in the v1 layout and needs the key file to migrate:
  sudo $0 nas /tmp/nixnas/nas-key"
  [ -f "$KEYFILE" ] || die "Key file not found: $KEYFILE"
  KEYFILE="$(realpath "$KEYFILE")"
  if [ "$(wc -c < "$KEYFILE")" -ne 64 ] || ! grep -qxE '[0-9a-fA-F]{64}' "$KEYFILE"; then
    die "$KEYFILE should hold exactly 64 hex characters and no newline (as written by laptop-setup.sh)."
  fi

  if [ "$(pool_layout)" = "partial" ]; then
    note "Pool layout: half-migrated (an earlier run was interrupted); finishing the v1 migration"
  else
    note "Pool layout: v1 (single encryption root tank/encrypted)"
  fi
  cat <<'EOF'

This turns
  tank/encrypted/backups          -> tank/backups-enc          (/tank/backups)
  tank/encrypted/backups/laptop   -> tank/backups-enc/laptop   (/tank/backups/laptop)
  tank/encrypted/gitea            -> tank/gitea-enc            (/tank/gitea, if you have it)
into encryption roots that use the same key as now, so your
passphrase doesn't change. Nothing is copied or deleted, and snapshots
are kept. gitea is stopped and stays stopped: this version no longer
runs it, but its data is kept in tank/gitea-enc (see "Retiring gitea"
in the README). Afterwards the backups root is locked again.
EOF
  confirm_yes || die "Aborted. Nothing was changed."

  run systemctl stop gitea.service || true
  run systemctl stop sanoid.timer sanoid.service || true

  # Unmount everything under the old root, deepest first.
  local ds root
  if ds_exists tank/encrypted; then
    while read -r ds; do
      if [ "$(zget mounted "$ds")" = "yes" ]; then run zfs unmount "$ds"; fi
    done < <(zfs list -H -o name -r -t filesystem tank/encrypted | sort -r)
  fi

  # Prove the key file is the right one BEFORE re-wrapping anything with
  # it. If the wrong key were used for change-key, the datasets would
  # end up locked with a passphrase you don't know.
  # (A run that was interrupted part-way can leave new-style roots too.)
  for root in tank/encrypted tank/encrypted/gitea tank/encrypted/backups tank/gitea-enc tank/backups-enc; do
    ds_exists "$root" || continue
    [ "$(zget encryptionroot "$root")" = "$root" ] || continue
    if [ "$(zget keystatus "$root")" = "available" ]; then
      run zfs unload-key "$root"
      run zfs load-key -L "file://$KEYFILE" "$root" \
        || die "That key file doesn't unlock $root (wrong passphrase?). Datasets were only unmounted; run unlock-nas on the laptop to get back to where you were."
    else
      zfs load-key -n -L "file://$KEYFILE" "$root" >/dev/null \
        || die "That key file doesn't unlock $root (wrong passphrase?). Nothing was changed."
      run zfs load-key -L "file://$KEYFILE" "$root"
    fi
  done

  migrate_one tank/encrypted/gitea   tank/gitea-enc
  migrate_one tank/encrypted/backups tank/backups-enc

  # Explicit mountpoints, and keys back to "prompt" so nothing on the NAS
  # can unlock the pool by itself.
  run zfs set mountpoint=/tank/backups        tank/backups-enc
  run zfs set mountpoint=/tank/backups/laptop tank/backups-enc/laptop
  run zfs set keylocation=prompt tank/backups-enc
  if [ "$DRY_RUN" = 1 ] || ds_exists tank/gitea-enc; then
    run zfs set mountpoint=/tank/gitea tank/gitea-enc
    run zfs set keylocation=prompt tank/gitea-enc
  fi

  # The old root should now be empty.
  if [ "$DRY_RUN" = 1 ]; then
    echo "[dry-run] would then offer to destroy the empty tank/encrypted"
  elif ds_exists tank/encrypted; then
    local extra
    extra="$(zfs list -H -o name -r -t filesystem,volume tank/encrypted | tail -n +2)"
    if [ -n "$extra" ]; then
      warn "tank/encrypted still holds datasets that aren't part of NixNAS:"
      echo "$extra" >&2
      warn "Leaving tank/encrypted in place. Move those by hand."
    else
      echo
      echo "tank/encrypted is now empty except for its own top-level files ($(zget referenced tank/encrypted) referenced)."
      echo "Anything you stored directly in /tank (outside gitea and backups) would be in there."
      echo "Your gitea data is NOT in there; it's in tank/gitea-enc now."
      if confirm "Destroy tank/encrypted and its snapshots?"; then
        run zfs destroy -r tank/encrypted
      else
        run zfs set canmount=noauto tank/encrypted
        if [ "$(zget keystatus tank/encrypted)" = "available" ]; then run zfs unload-key tank/encrypted; fi
        echo "Kept tank/encrypted (locked, not mounted at boot). Inspect it later with:"
        echo "  zfs load-key tank/encrypted < KEYFILE && zfs mount tank/encrypted"
      fi
    fi
  fi

  # Seal the backups root again.
  if [ "$DRY_RUN" = 1 ] || [ "$(zget mounted tank/backups-enc/laptop)" = "yes" ]; then
    run zfs unmount tank/backups-enc/laptop
  fi
  if [ "$DRY_RUN" = 1 ] || [ "$(zget mounted tank/backups-enc)" = "yes" ]; then
    run zfs unmount tank/backups-enc
  fi
  if [ "$DRY_RUN" = 1 ] || [ "$(zget keystatus tank/backups-enc)" = "available" ]; then
    run zfs unload-key tank/backups-enc
  fi

  run systemctl start sanoid.timer || true

  note "Pool migrated."
  [ "$DRY_RUN" = 1 ] || zfs list -o name,encryptionroot,keystatus,mountpoint,used -r tank
}

# ---------------------------------------------------------------- commands

cmd_status() {
  local layout f v url
  note "NixNAS status (this repo is version v$CURRENT_VERSION)"

  if command -v zpool >/dev/null && command -v zfs >/dev/null; then
    layout="$(pool_layout)"
    case "$layout" in
      v1)      echo "Pool:            v1 layout (tank/encrypted) - run: sudo $0 nas KEYFILE" ;;
      partial) echo "Pool:            half-migrated (a previous upgrade was interrupted) - run: sudo $0 nas KEYFILE" ;;
      split)   echo "Pool:            current layout (tank/backups-enc)" ;;
      none)    echo "Pool:            no NixNAS pool here" ;;
    esac
    if [ "$layout" = split ] && ds_exists tank/gitea-enc; then
      echo "Old gitea data:  still in tank/gitea-enc (see \"Retiring gitea\" in the README)"
    fi
  fi

  f="$NIXOS_DIR/configuration.nix"
  if [ -f "$f" ] && grep -qE 'nixnas\.nas|services\.gitea|tank/backups-enc|tank/encrypted' "$f"; then
    v="$(config_version "$f")"
    echo "NAS config:      $v$(config_is_current "$v" || echo " - run: sudo $0 nas")"
  fi

  f="$(find_laptop_config || true)"
  if [ -n "$f" ]; then
    v="$(config_version "$f")"
    echo "Laptop config:   $v ($f)$(config_is_current "$v" || echo " - run: sudo $0 laptop")"
  fi

  if [ -d "$NIXOS_DIR/nixnas" ]; then
    v="$(module_version "$NIXOS_DIR/nixnas")"
    echo "NixNAS module:   $v ($NIXOS_DIR/nixnas)$( [ "$v" = "v$CURRENT_VERSION" ] || echo " - run: sudo $0 nas (or laptop)")"
  fi

  if command -v nix-channel >/dev/null; then
    url="$(channel_url || true)"
    echo "NixOS channel:   ${url:-none}"
  fi
  if command -v nixos-version >/dev/null; then
    echo "Running NixOS:   $(nixos-version)"
  fi
}

find_laptop_config() {
  local f
  if [ -f "$NIXOS_DIR/laptop-configuration.nix" ]; then echo "$NIXOS_DIR/laptop-configuration.nix"; return 0; fi
  for f in "$NIXOS_DIR"/*.nix; do
    [ -f "$f" ] || continue
    if grep -qE 'systemd\.services\.nas-backup|nixnas\.laptop' "$f"; then echo "$f"; return 0; fi
  done
  return 1
}

# Install the module and, when the config is older, a new config; then
# rebuild. Sets INSTALLED=1 when the machine ends up on this version.
update_machine() { # config-file render-function [render args...]
  local f="$1" v; shift
  INSTALLED=0
  v="$(config_version "$f")"

  if ! install_module; then
    warn "Not changing $f: the new config needs the module."
    return 0
  fi

  if config_is_current "$v"; then
    note "$(basename "$f") is already current ($v)."
    INSTALLED=1
  else
    note "$(basename "$f") is $v; generating v$CURRENT_VERSION from $TEMPLATE"
    "$@" > "$f.new"
    install_config "$f" "$f.new" && INSTALLED=1
  fi

  if [ "$INSTALLED" = 1 ] && { [ "$MODULE_CHANGED" = 1 ] || ! config_is_current "$v"; }; then
    run nixos-rebuild switch
  elif [ "$INSTALLED" = 0 ] && [ "$MODULE_CHANGED" = 1 ]; then
    echo "The module is in place, but nothing imports it until you install $f.new."
  fi
}

cmd_nas() {
  need_root
  command -v zfs >/dev/null || die "zfs not found. Run this on the NAS."
  nightly_window_check

  case "$(pool_layout)" in
    v1|partial) migrate_v1_pool ;;
    split)      note "Pool already uses the current layout. Nothing to migrate." ;;
    none)       die "No pool 'tank' with NixNAS datasets is imported here. Is this the NAS? (zpool import tank)" ;;
  esac

  local f="$NIXOS_DIR/configuration.nix"
  [ -f "$f" ] || die "$f not found."
  TEMPLATE="$SCRIPT_DIR/nas-configuration.nix"
  update_machine "$f" render_nas_config "$f"

  if [ -n "$RELEASE" ]; then
    if [ "$INSTALLED" = 1 ]; then
      # 'boot', not 'switch': a new release brings a new kernel and ZFS
      # module, and running new ZFS tools against the old module is asking
      # for trouble. The 04:00 nightly reboot (or a manual one) applies it.
      upgrade_release "$RELEASE" boot
      echo "Reboot the NAS when convenient, or let the 04:00 reboot do it."
    else
      warn "Skipping the release upgrade: install the new config first."
    fi
  fi

  cat <<END

Done on the NAS. Next:
  - On the laptop, soon: sudo ./upgrade.sh laptop
    (until then the old laptop config still unlocks the gitea dataset
    each morning; that's harmless, and nothing is deleted).
  - Don't run 'zpool upgrade' just because zpool status suggests it:
    newer pool features can stop older rescue systems from importing
    the pool (see nas-recover.sh).
END
  if [ "$DRY_RUN" = 1 ] || ds_exists tank/gitea-enc; then
    cat <<'END'
  - gitea no longer runs, but its data is still in tank/gitea-enc.
    Nothing was deleted. "Retiring gitea" in the README says how to
    copy anything out and remove the dataset when you're ready.
END
  fi
  if [ -n "$KEYFILE" ]; then
    echo "  - Remove the copied key file: shred -u $KEYFILE"
  fi
}

cmd_laptop() {
  need_root
  nightly_window_check

  local f v vals user="" ip=""
  f="$(find_laptop_config)" || die "No NixNAS laptop config found in $NIXOS_DIR (looked for laptop-configuration.nix)."
  v="$(config_version "$f")"

  if ! config_is_current "$v"; then
    vals="$(laptop_config_values "$f")"
    user="${vals% *}"; ip="${vals#* }"

    # The module backs up into tank/backups-enc. If the NAS is still in
    # the v1 layout, the nightly backup would fail.
    if runuser -u "$user" -- ssh -o BatchMode=yes -o ConnectTimeout=10 "root@$ip" true 2>/dev/null; then
      if ! runuser -u "$user" -- ssh -o BatchMode=yes "root@$ip" \
           'zfs list -H -o name tank/backups-enc' >/dev/null 2>&1; then
        die "The NAS at $ip still uses the old pool layout. Run 'sudo ./upgrade.sh nas KEYFILE' on the NAS first."
      fi
    else
      warn "Can't reach root@$ip as $user to check the NAS pool layout."
      warn "Only continue if the NAS has already been upgraded."
      confirm "Continue?" || exit 1
    fi
  fi

  TEMPLATE="$SCRIPT_DIR/laptop-configuration.nix"
  update_machine "$f" render_laptop_config "$user" "$ip"

  if [ -n "$RELEASE" ]; then
    if [ "$INSTALLED" = 1 ]; then
      upgrade_release "$RELEASE" switch
    else
      warn "Skipping the release upgrade: install the new config first."
    fi
  fi

  cat <<'END'

Done on the laptop. Check the loop:
  systemctl list-timers | grep nas-backup
  sudo systemctl start nas-backup && journalctl -u nas-backup -n 30
END
}

# ---------------------------------------------------------------- main

[ $# -ge 1 ] || usage
COMMAND="$1"; shift

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)   DRY_RUN=1 ;;
    --release)   [ $# -ge 2 ] || die "--release needs a value, e.g. --release 26.11"; RELEASE="$2"; shift ;;
    --release=*) RELEASE="${1#--release=}" ;;
    -h|--help)   usage ;;
    -*)          die "Unknown option: $1" ;;
    *)
      if [ "$COMMAND" = "nas" ] && [ -z "$KEYFILE" ]; then KEYFILE="$1"
      else die "Unexpected argument: $1"; fi ;;
  esac
  shift
done

if [ -n "$RELEASE" ] && ! [[ "$RELEASE" =~ ^[0-9]{2}\.(05|11)$ ]]; then
  die "--release takes a NixOS release such as 26.11."
fi

case "$COMMAND" in
  status) cmd_status ;;
  nas)    cmd_nas ;;
  laptop) cmd_laptop ;;
  *)      usage ;;
esac
