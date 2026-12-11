#
# Nightly maintenance shared by the NAS and the laptop:
#   03:30  nix-channel --update && nixos-rebuild switch
#   03:45  nix-collect-garbage --delete-older-than 30d
#   03:50  nix-store --optimise
#
# On by default on any machine with a NixNAS role turned on. Neither
# machine reboots here: the NAS reboots on its own timer (nas.nix), and
# the laptop only if you turn on nixnas.laptop.nightlyReboot.
#

{ config, lib, ... }:

let
  cfg = config.nixnas.maintenance;
in
{
  options.nixnas.maintenance = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = config.nixnas.nas.enable || config.nixnas.laptop.enable;
      defaultText = lib.literalExpression "config.nixnas.nas.enable || config.nixnas.laptop.enable";
      description = "Nightly channel upgrade, garbage collection and store optimisation.";
    };
    upgradeTime = lib.mkOption {
      type = lib.types.str;
      default = "03:30";
      description = "When to update the channel and rebuild (systemd.time syntax).";
    };
    gcTime = lib.mkOption {
      type = lib.types.str;
      default = "03:45";
      description = "When to collect Nix garbage.";
    };
    gcOptions = lib.mkOption {
      type = lib.types.str;
      default = "--delete-older-than 30d";
      description = "Arguments for nix-collect-garbage.";
    };
    optimiseTime = lib.mkOption {
      type = lib.types.str;
      default = "03:50";
      description = "When to deduplicate the Nix store.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.autoUpgrade = {
      enable = true;
      dates = cfg.upgradeTime;
      allowReboot = false;
    };

    nix.gc = {
      automatic = true;
      dates = cfg.gcTime;
      options = cfg.gcOptions;
    };

    nix.optimise = {
      automatic = true;
      dates = [ cfg.optimiseTime ];
    };
  };
}
