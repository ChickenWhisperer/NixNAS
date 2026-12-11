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
#   - optional extra datasets (nixnas.nas.datasets) for other services
#
# Turn it on with nixnas.nas.enable = true. The pool itself is created
# by nas-setup.sh, not here.
#

{ config, lib, pkgs, ... }:

let
  cfg = config.nixnas.nas;
  pool = "tank";
  backupsRoot = "${pool}/backups-enc";
  zfs = "${config.boot.zfs.package}/bin/zfs";
  zpool = "${config.boot.zfs.package}/bin/zpool";

  # Names and paths the module already uses (or used: the old gitea
  # dataset may still be on the pool).
  reservedNames = [ "backups-enc" "backups" "gitea-enc" "gitea" ];
  reservedPaths = [ "/${pool}/backups" "/${pool}/gitea" ];
  under = dir: path: path == dir || lib.hasPrefix "${dir}/" path;

  mountpoints = lib.mapAttrsToList (_: d: d.mountpoint) cfg.datasets;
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

    datasets = lib.mkOption {
      default = { };
      example = lib.literalExpression ''
        {
          gmail = { };                                  # tank/gmail at /tank/gmail
          media = { mountpoint = "/srv/media"; snapshots = false; };
        }
      '';
      description = ''
        Extra ZFS datasets on the pool for other services to write to,
        such as a mail backup. Each entry <name> becomes tank/<name>.
        At boot (and on every switch), a missing dataset is created and
        mounted; an existing one is left as it is and only mounted.
        Removing an entry never destroys anything: the dataset stays on
        the pool until you destroy it by hand.

        These datasets are NOT encrypted: tank/backups-enc is locked
        except during the laptop's backup, so a service that writes at
        night couldn't use it.
      '';
      type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
        options = {
          mountpoint = lib.mkOption {
            type = lib.types.str;
            default = "/${pool}/${name}";
            defaultText = lib.literalExpression ''"/tank/<name>"'';
            description = "Where to mount the dataset when it is created.";
          };
          snapshots = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Take daily and monthly snapshots (the same counts as the
              backups, nixnas.nas.snapshots), including child datasets.
            '';
          };
        };
      }));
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
    ] ++ lib.concatLists (lib.mapAttrsToList (name: d: [
      {
        assertion = builtins.match "[A-Za-z0-9][A-Za-z0-9_.:-]*" name != null;
        message = "nixnas.nas.datasets.\"${name}\": use a plain name (letters, digits, _ . : -), no slashes.";
      }
      {
        assertion = !(builtins.elem name reservedNames);
        message = "nixnas.nas.datasets.\"${name}\": that name is used by NixNAS itself; pick another.";
      }
      {
        assertion = lib.hasPrefix "/" d.mountpoint && d.mountpoint != "/"
          && !(lib.any (r: under r d.mountpoint) reservedPaths);
        message = "nixnas.nas.datasets.\"${name}\".mountpoint = \"${d.mountpoint}\": use an absolute path outside /tank/backups and /tank/gitea.";
      }
    ]) cfg.datasets) ++ [
      {
        assertion = lib.length mountpoints == lib.length (lib.unique mountpoints);
        message = "nixnas.nas.datasets: two datasets have the same mountpoint.";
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
      datasets = {
        ${backupsRoot} = {
          useTemplate = [ "daily-only" ];
          recursive = true; # include tank/backups-enc/laptop atomically
        };
      } // lib.mapAttrs' (name: _: lib.nameValuePair "${pool}/${name}" {
        useTemplate = [ "daily-only" ];
        recursive = true;
      }) (lib.filterAttrs (_: d: d.snapshots) cfg.datasets);
    };

    # ---- Extra datasets ----
    # Create any missing nixnas.nas.datasets entry and make sure each one
    # is mounted. Runs after the pool import at boot, and again on a
    # switch whenever the list changes. Nothing here ever destroys or
    # changes an existing dataset.
    systemd.services.nixnas-datasets = lib.mkIf (cfg.datasets != { }) {
      description = "Create and mount NixNAS extra datasets";
      wantedBy = [ "multi-user.target" ];
      after = [ "zfs-import-${pool}.service" "zfs-mount.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        if ! ${zpool} list ${pool} >/dev/null 2>&1; then
          echo "Pool '${pool}' is not imported; skipping the extra datasets."
          exit 0
        fi

        failed=0
        ensure() {
          ds="$1" mp="$2"
          if ! ${zfs} list -H -o name "$ds" >/dev/null 2>&1; then
            echo "Creating $ds at $mp"
            ${zfs} create -o mountpoint="$mp" "$ds" || { echo "Could not create $ds"; failed=1; }
            return
          fi
          current="$(${zfs} get -H -o value mountpoint "$ds")"
          if [ "$current" != "$mp" ]; then
            echo "Note: $ds already exists with mountpoint $current, not $mp; leaving it as it is."
          fi
          if [ "$(${zfs} get -H -o value mounted "$ds")" != "yes" ] \
            && [ "$(${zfs} get -H -o value keystatus "$ds")" != "unavailable" ]; then
            ${zfs} mount "$ds" || { echo "Could not mount $ds"; failed=1; }
          fi
        }

        ${lib.concatStrings (lib.mapAttrsToList (name: d: ''
          ensure ${lib.escapeShellArg "${pool}/${name}"} ${lib.escapeShellArg d.mountpoint}
        '') cfg.datasets)}
        exit "$failed"
      '';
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
