#!/usr/bin/env bash
#
# nas-setup.sh — run once on the NAS, as root.
#
# Run AFTER the NAS configuration (nixnas.nas.enable = true) has been
# deployed: it creates the 'backup' user this script chowns to.
#
# Usage:
#
#   sudo ./nas-setup.sh KEYFILE DISK1 DISK2
#       Fully non-interactive except the final YES confirmation.
#
#   sudo ./nas-setup.sh KEYFILE
#       Prompts for the two disk paths.
#
# Recommended workflow from the laptop (all copy-paste happens in your
# laptop's terminal; the NAS needs no console or GUI):
#
#   ssh YOUR_USERNAME@YOUR_NAS_IP 'ls -l /dev/disk/by-id/' | grep -v part
#   scp ~/.config/nas-key nas-setup.sh YOUR_USERNAME@YOUR_NAS_IP:/tmp/
#   ssh YOUR_USERNAME@YOUR_NAS_IP \
#     'sudo bash /tmp/nas-setup.sh /tmp/nas-key \
#       /dev/disk/by-id/ata-... /dev/disk/by-id/ata-...'
#   ssh YOUR_USERNAME@YOUR_NAS_IP 'shred -u /tmp/nas-key /tmp/nas-setup.sh'
#
# Creates:
#
#   tank                        (mirror, mountpoint=none)
#   tank/backups-enc            encryption root -> /tank/backups
#   tank/backups-enc/laptop     child            -> /tank/backups/laptop
#
# backups-enc is unlocked only during the laptop's 03:00 sync. Its key
# is sha256 of your passphrase, so recovery needs only the passphrase.
#

set -euo pipefail

if [ "$EUID" -ne 0 ]; then
  echo "Must run as root." >&2
  exit 1
fi

if zpool list tank &>/dev/null; then
  echo "Pool 'tank' already exists. Aborting." >&2
  exit 1
fi

# ---- Args ----
KEYFILE="${1:-}"
DISK1="${2:-}"
DISK2="${3:-}"

if [ -z "$KEYFILE" ] || [ ! -f "$KEYFILE" ]; then
  echo "Usage: $0 KEYFILE [DISK1 DISK2]" >&2
  echo "KEYFILE is the 64-char hex file produced by laptop-setup.sh" >&2
  exit 1
fi
KEYFILE="$(realpath "$KEYFILE")"

# Validate key contents (strip whitespace for the check only; the file
# itself is used as-is by ZFS, so it must already be clean).
KEYCHECK="$(tr -d '[:space:]' < "$KEYFILE")"
if [ "${#KEYCHECK}" -ne 64 ]; then
  echo "Key file should contain exactly 64 hex characters, found ${#KEYCHECK}." >&2
  echo "Regenerate with laptop-setup.sh (it writes the file without a newline)." >&2
  unset KEYCHECK
  exit 1
fi
unset KEYCHECK

# ---- Pick disks ----
if [ -z "$DISK1" ] || [ -z "$DISK2" ]; then
  echo
  echo "Available disks (use the by-id path so the pool survives controller"
  echo "reshuffles or moving disks to another machine):"
  echo
  ls -l /dev/disk/by-id/ 2>/dev/null \
    | grep -E 'ata-|nvme-|scsi-' \
    | grep -v -- '-part' \
    || echo "(none found — is /dev/disk/by-id/ populated?)"
  echo
  [ -z "$DISK1" ] && read -rp "First data disk  (full path): " DISK1
  [ -z "$DISK2" ] && read -rp "Second data disk (full path): " DISK2
fi

[ -e "$DISK1" ] || { echo "Not found: $DISK1" >&2; exit 1; }
[ -e "$DISK2" ] || { echo "Not found: $DISK2" >&2; exit 1; }

echo
echo "About to ERASE and create a ZFS mirror on:"
echo "  $DISK1"
echo "  $DISK2"
echo
read -rp "Type 'YES' to continue: " CONFIRM
if [ "$CONFIRM" != "YES" ]; then
  echo "Aborted."
  exit 1
fi

# ---- Pool ----
zpool create -f \
  -o ashift=12 \
  -O compression=zstd \
  -O atime=off \
  -O xattr=sa \
  -O acltype=posixacl \
  -m none \
  tank mirror "$DISK1" "$DISK2"

# ---- Encryption root: backups ----
# Explicit mountpoints everywhere: the dataset name and the filesystem
# path should correspond visibly (a hard-won lesson).
zfs create \
  -o encryption=aes-256-gcm \
  -o keyformat=hex \
  -o keylocation="file://$KEYFILE" \
  -o mountpoint=/tank/backups \
  tank/backups-enc

zfs create \
  -o mountpoint=/tank/backups/laptop \
  tank/backups-enc/laptop

# ---- Switch the key source to prompt (stdin) ----
# From now on, the key is piped over SSH from the laptop; nothing on the
# NAS can unlock the pool by itself.
zfs set keylocation=prompt tank/backups-enc

# ---- Permissions ----
if id backup &>/dev/null; then
  chown backup:users /tank/backups/laptop
else
  echo
  echo "Note: 'backup' user doesn't exist yet. After applying the NixOS"
  echo "config that creates it, run:"
  echo "  chown backup:users /tank/backups/laptop"
fi

echo
echo "Done. Pool layout:"
zfs list -o name,encryption,keystatus,mountpoint,used,available

cat <<'EOF'

The backups dataset is unlocked right now. The laptop's first backup
(or the next reboot) locks it again; after that, the laptop unlocks it
only for the length of its 03:00 backup.

Finally, shred the key file you copied here:
  shred -u /tmp/nas-key

EOF
