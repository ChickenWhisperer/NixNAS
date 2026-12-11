#
# nas-configuration.nix  (nixnas-version: 5; read by upgrade.sh, leave this line in)
#
# A complete /etc/nixos/configuration.nix for the NAS. Everything NixNAS
# does lives in the NixNAS repo on GitHub, which this file fetches on
# every rebuild (nothing to copy or keep up to date by hand). It only
# switches NixNAS on, in the two lines marked "NixNAS"; the rest is
# ordinary per-machine NixOS setup.
#
# Before deploying, fill in:
#   - YOUR_HOSTID       head -c4 /dev/urandom | od -A none -t x4
#                       (or the NAS's old host ID if it has one)
#   - YOUR_TIMEZONE     e.g. America/New_York
#   - YOUR_USERNAME     your admin account (two places)
#   - LAPTOP_SSH_PUBKEY the ssh-ed25519 line from laptop-setup.sh
#   - system.stateVersion  the NixOS release you FIRST installed with;
#                          never change it afterwards
#
# Every NixNAS option and its default is in nixnas/nas.nix and
# nixnas/maintenance.nix (schedules, snapshot counts, the reboot, ...).
#

{ config, lib, pkgs, ... }:

{
  imports = [ ./hardware-configuration.nix (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") ]; # NixNAS
  nixnas.nas = { enable = true; adminUser = "YOUR_USERNAME"; laptopSshKeys = [ "LAPTOP_SSH_PUBKEY" ]; }; # NixNAS

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  networking.hostName = "nas";
  networking.hostId = "YOUR_HOSTID"; # ZFS needs a fixed host ID
  networking.networkmanager.enable = true;
  time.timeZone = "YOUR_TIMEZONE";

  users.users.YOUR_USERNAME = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
  };

  # Set to the NixOS release you FIRST installed this machine with.
  # Do not change it on upgrades.
  system.stateVersion = "26.05";
}
