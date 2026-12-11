#
# The NAS role: an encrypted ZFS mirror that the laptop backs up into.
#
#   - best-effort import of pool "tank" (a missing disk never stops boot)
#   - daily scrub at 02:00 and periodic TRIM
#   - daily/monthly snapshots of tank/backups-enc via sanoid
#   - a "backup" user the laptop rsyncs in as, plus key-only root SSH so
#     the laptop can pipe the encryption key to `zfs load-key`
#   - no suspend, ever
#   - a 04:00 reboot that waits while a backup is still running
#
# Turn it on with nixnas.nas.enable = true. The pool itself is created
# by nas-setup.sh, not here.
#

{ config, lib, pkgs, ... }:

let
  cfg = config.nixnas.nas;
  pool = "tank";
  backupsRoot = "${pool}/backups-enc";
in
{
  options.nixnas.nas = {
    enable = lib.mkEnableOption "the NixNAS storage server";

    laptopSshKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ssh-ed25519 AAAA... you@laptop" ];
      description = ''
        SSH public keys of the laptop (the line laptop-setup.sh prints).
        They are authorized for root (key-only, to unlock the backups
        dataset), for the backup user (rsync), and for adminUser.
      '';
    };

    adminUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "you";
      description = ''
        Your own account on the NAS, if you want the laptop's key to log
        in to it too. The account itself is defined in configuration.nix.
      '';
    };

    passwordAuthentication = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Allow SSH password logins for normal users (root is always
        key-only). nas-recover.sh needs this to authorize a brand-new
        laptop; with it off, recovery needs console access to the NAS.
      '';
    };

    scrubTime = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 02:00:00";
      description = "When to scrub the pool (systemd.time syntax).";
    };

    snapshots = {
      daily = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 30;
        description = "Daily snapshots of the backups to keep.";
      };
      monthly = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 6;
        description = "Monthly snapshots of the backups to keep.";
      };
    };

    nightlyReboot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Reboot every night. Applies kernel updates promptly and
          surfaces config bugs on a schedule you control. Afterwards the
          backups dataset is locked again.
        '';
      };
      time = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 04:00:00";
        description = "When to reboot (systemd.time syntax).";
      };
      maxWaitForBackup = lib.mkOption {
        type = lib.types.ints.positive;
        default = 180;
        description = ''
          Minutes to put the reboot off while a backup is still running
          (the backups dataset is unlocked). After that it reboots
          anyway, which also locks the dataset again.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.laptopSshKeys != [ ];
        message = "nixnas.nas.laptopSshKeys is empty: paste in the SSH public key that laptop-setup.sh printed.";
      }
    ];

    # ---- ZFS ----
    boot.supportedFilesystems.zfs = true;
    boot.zfs.forceImportRoot = false;

    # We intentionally do NOT use boot.zfs.extraPools. That option makes
    # the pool a hard boot dependency: fine in steady state, but it
    # makes the system unbootable before the pool has been created (the
    # very first boot of this config) and turns a missing disk into a
    # boot failure on a headless box.
    #
    # Instead: a best-effort import with a retry loop. (Earlier versions
    # waited on systemd-udev-settle.service, which modern systemd
    # removed; the retry loop gives the disks time to show up without it.)
    systemd.services."zfs-import-${pool}" = {
      description = "Import ZFS pool ${pool} (best effort)";
      wantedBy = [ "zfs-import.target" ];
      after = [ "systemd-modules-load.service" ];
      before = [ "zfs-mount.service" ];
      unitConfig = {
        DefaultDependencies = false;
        ConditionPathIsDirectory = "/proc/spl/kstat/zfs";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        for i in $(seq 1 12); do
          if ${config.boot.zfs.package}/bin/zpool list ${pool} &>/dev/null; then
            exit 0
          fi
          ${config.boot.zfs.package}/bin/zpool import -aN 2>/dev/null && exit 0
          sleep 5
        done
        echo "Pool '${pool}' not found after 60s; continuing without it."
        exit 0
      '';
    };

    # Daily scrub (a no-op if the pool isn't imported). Scrubs work on
    # locked datasets: they verify checksums of the ciphertext.
    services.zfs.autoScrub = {
      enable = true;
      interval = cfg.scrubTime;
      pools = [ pool ];
    };
    services.zfs.trim.enable = true;

    # ---- Snapshots ----
    # Snapshots are metadata operations and work on locked datasets, so
    # the backups keep their history even though they're sealed for all
    # but a few minutes a day. They only change once a night, so hourly
    # snapshots would be 23/24 empty.
    services.sanoid = {
      enable = true;
      templates.daily-only = {
        hourly = 0;
        daily = cfg.snapshots.daily;
        monthly = cfg.snapshots.monthly;
        autosnap = true;
        autoprune = true;
      };
      datasets.${backupsRoot} = {
        useTemplate = [ "daily-only" ];
        recursive = true; # include tank/backups-enc/laptop atomically
      };
    };

    # ---- SSH and accounts ----
    users.users = {
      # The laptop SSHs in as "backup" to push rsync backups. Its home is
      # the backups mountpoint, so backups land on the mirror.
      backup = {
        isNormalUser = true;
        home = "/${pool}/backups";
        createHome = false; # the ZFS dataset provides this
        openssh.authorizedKeys.keys = cfg.laptopSshKeys;
      };

      # Key-only root login lets the laptop run `zfs load-key` with the
      # key on stdin; sudo can't prompt for a password when stdin carries it.
      root.openssh.authorizedKeys.keys = cfg.laptopSshKeys;
    } // lib.optionalAttrs (cfg.adminUser != null) {
      ${cfg.adminUser}.openssh.authorizedKeys.keys = cfg.laptopSshKeys;
    };

    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = cfg.passwordAuthentication;
        PermitRootLogin = "prohibit-password";
      };
    };

    # ---- Never sleep ----
    # logind covers lid and idle; the disabled targets stop anything
    # else from calling systemctl suspend.
    services.logind.settings.Login = {
      HandleLidSwitch = lib.mkDefault "ignore";
      HandleLidSwitchExternalPower = lib.mkDefault "ignore";
      HandleLidSwitchDocked = lib.mkDefault "ignore";
    };
    systemd.targets = {
      sleep.enable = false;
      suspend.enable = false;
      hibernate.enable = false;
      hybrid-sleep.enable = false;
    };

    # ---- Nightly reboot ----
    # Never reboot in the middle of a backup. The laptop keeps
    # tank/backups-enc unlocked for exactly as long as its rsync runs, so
    # wait while it's unlocked, up to maxWaitForBackup minutes. By then
    # the laptop has most likely gone away mid-backup, and the reboot
    # locks the dataset again.
    systemd.timers.nightly-reboot = lib.mkIf cfg.nightlyReboot.enable {
      wantedBy = [ "timers.target" ];
      timerConfig.OnCalendar = cfg.nightlyReboot.time;
    };
    systemd.services.nightly-reboot = lib.mkIf cfg.nightlyReboot.enable {
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "infinity";
      };
      script = ''
        for i in $(seq 1 ${toString cfg.nightlyReboot.maxWaitForBackup}); do
          status="$(${config.boot.zfs.package}/bin/zfs get -H -o value keystatus ${backupsRoot} 2>/dev/null || true)"
          [ "$status" = "available" ] || break
          [ "$i" -eq 1 ] && echo "A backup is still running; waiting for it before rebooting."
          sleep 60
        done
        ${pkgs.systemd}/bin/systemctl reboot
      '';
    };
  };
}
