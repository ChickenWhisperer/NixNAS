#
# laptop-configuration.nix  (nixnas-version: 5; read by upgrade.sh, leave this line in)
#
# Switches on the NixNAS laptop role. The module itself is fetched from
# GitHub on every rebuild. Copy this file to /etc/nixos/, fill in
# YOUR_USERNAME and YOUR_NAS_IP, and import it from your existing
# /etc/nixos/configuration.nix:
#
#   imports = [ ./hardware-configuration.nix ./laptop-configuration.nix ];
#
# (Or skip this file and put the two lines below straight into
# configuration.nix.) Run laptop-setup.sh once before the first backup.
#
# Every option and its default (backup time, excludes, pruning, an
# optional nightly reboot) is in nixnas/laptop.nix and
# nixnas/maintenance.nix. For example, to skip a folder:
#   nixnas.laptop.extraExcludes = [ "Videos/raw" ];
#

{
  imports = [ (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ];
  nixnas.laptop = { enable = true; user = "YOUR_USERNAME"; nasAddress = "YOUR_NAS_IP"; };
}
