#
# NixNAS module  (nixnas-version: 5; read by upgrade.sh, leave this line in)
#
# Each machine fetches this repo from GitHub on every rebuild and turns
# on the role it plays from its configuration.nix. Nothing is copied
# into /etc/nixos.
#
# On the NAS:
#
#   imports = [ ./hardware-configuration.nix (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ];
#   nixnas.nas = { enable = true; adminUser = "you"; laptopSshKeys = [ "ssh-ed25519 AAAA... you@laptop" ]; };
#
# On the laptop:
#
#   imports = [ ./hardware-configuration.nix (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ];
#   nixnas.laptop = { enable = true; user = "you"; nasAddress = "192.168.1.50"; };
#
# Everything else (ZFS import and scrubs, snapshots, the bracketed
# encrypted backup, nightly updates and the NAS reboot) lives in this
# folder. Every schedule and limit is an option with the old value as
# its default; see the option declarations in nas.nix, laptop.nix and
# maintenance.nix.
#
# Encryption model on the NAS (created by nas-setup.sh):
#   tank/backups-enc         -> /tank/backups         encryption root,
#   tank/backups-enc/laptop  -> /tank/backups/laptop  locked ~23.9h a day
#
# The laptop unlocks tank/backups-enc only for the length of its nightly
# rsync, then locks it again. Nothing on the NAS can unlock it alone.
#

{
  imports = [
    ./maintenance.nix
    ./nas.nix
    ./laptop.nix
  ];
}
