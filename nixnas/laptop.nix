#
# The laptop role: a nightly "bracketed" backup of your home directory
# to the NAS.
#
#   03:00  unlock tank/backups-enc on the NAS -> prune old snapshots if
#          the pool is over 85% full -> rsync -> lock it again
#
# Before turning it on, run laptop-setup.sh once as your user. It writes
# ~/.ssh/id_ed25519 and the encryption-key file ~/.config/nas-key.
#
# Turn it on with:
#   nixnas.laptop = { enable = true; user = "you"; nasAddress = "192.168.1.50"; };
#

{ config, lib, pkgs, ... }:

let
  cfg = config.nixnas.laptop;
  nas = cfg.nasAddress;
  backupsRoot = "tank/backups-enc";
  excludes = cfg.excludes ++ cfg.extraExcludes;
in
{
  options.nixnas.laptop = {
    enable = lib.mkEnableOption "nightly encrypted backups of this laptop to the NixNAS";

    user = lib.mkOption {
      type = lib.types.str;
      example = "you";
      description = "Your username. The backup runs as this user and copies their home directory.";
    };

    nasAddress = lib.mkOption {
      type = lib.types.str;
      example = "192.168.1.50";
      description = "The NAS's static LAN IP or hostname.";
    };

    home = lib.mkOption {
      type = lib.types.str;
      default = "/home/${cfg.user}";
      defaultText = lib.literalExpression ''"/home/''${config.nixnas.laptop.user}"'';
      description = "The directory to back up.";
    };

    keyFile = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.home}/.config/nas-key";
      defaultText = lib.literalExpression ''"''${config.nixnas.laptop.home}/.config/nas-key"'';
      description = "The encryption-key file written by laptop-setup.sh.";
    };

    sshKey = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.home}/.ssh/id_ed25519";
      defaultText = lib.literalExpression ''"''${config.nixnas.laptop.home}/.ssh/id_ed25519"'';
      description = "The SSH private key the NAS trusts.";
    };

    backupTime = lib.mkOption {
      type = lib.types.str;
      default = "*-*-* 03:00:00";
      description = "When to back up (systemd.time syntax). A missed run happens at next boot.";
    };

    pruneAbovePercent = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 85;
      description = ''
        Before each backup, delete the oldest backup snapshots while the
        pool is fuller than this, leaving room for the OS and new data.
      '';
    };

    excludes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        ".cache"
        ".local/share/Trash"
        ".local/share/docker"
        ".local/share/containers"
        ".steam"
        ".local/share/Steam"
        "node_modules"
        ".npm"
        ".cargo/registry"
        ".rustup"
        ".gradle/caches"
        ".m2/repository"
      ];
      description = "rsync --exclude patterns. Use extraExcludes to add to them.";
    };

    extraExcludes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "Videos/raw" ];
      description = "More rsync --exclude patterns, on top of excludes.";
    };

    nightlyReboot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Reboot the laptop every night too, once the backup has finished.
          Catches config bugs on a schedule you control and applies
          kernel updates promptly.
        '';
      };
      time = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 04:15:00";
        description = "When to reboot (systemd.time syntax).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.openssh.enable = lib.mkDefault true;

    # ---- Bracketed backup: unlock -> rsync -> lock ----
    systemd.services.nas-backup = {
      description = "rsync home directory to NAS (bracketed unlock)";
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
      };
      path = [ pkgs.rsync pkgs.openssh ];
      script = ''
        KEY_FILE=${lib.escapeShellArg cfg.keyFile}

        # Unlock and mount the backups encryption root. If any step fails,
        # abort loudly: rsync against an unmounted path would just error
        # against the empty stub directory (the backup user can't write
        # there), but there's no reason to even try.
        if ! ssh root@${nas} \
            'zfs load-key ${backupsRoot} 2>/dev/null; zfs mount ${backupsRoot}; zfs mount ${backupsRoot}/laptop; mountpoint -q /tank/backups/laptop' \
            < "$KEY_FILE"; then
          echo "Failed to unlock/mount backups dataset on NAS; aborting." >&2
          exit 1
        fi

        # ---- Space-based pruning ----
        # Keep the pool from filling up. While usage is above the limit,
        # delete the oldest backup snapshot (sorted by creation time,
        # across backups-enc and its children).
        USAGE=$(ssh root@${nas} "zpool list -H -o capacity tank" | tr -d '%')
        while [ "$USAGE" -gt ${toString cfg.pruneAbovePercent} ]; do
          OLDEST=$(ssh root@${nas} "zfs list -H -o name -t snapshot -s creation -r ${backupsRoot} | head -n 1")
          if [ -z "$OLDEST" ]; then
            echo "No more snapshots to prune, but pool is still $USAGE% full." >&2
            break
          fi
          echo "Pool is $USAGE% full. Pruning oldest snapshot: $OLDEST"
          ssh root@${nas} "zfs destroy '$OLDEST'" || break  # never skip the lock below
          USAGE=$(ssh root@${nas} "zpool list -H -o capacity tank" | tr -d '%')
        done

        rc=0
        # --partial-dir: if the run is cut off (laptop sleeps, network
        # drops), half-sent files are kept out of sight and resumed next
        # time instead of being sent again from scratch.
        rsync -aAXH --delete --partial-dir=.rsync-partial \
          ${lib.concatMapStringsSep " \\\n  " (e: "--exclude=${lib.escapeShellArg e}") excludes} \
          -e "ssh -i ${cfg.sshKey} -o StrictHostKeyChecking=accept-new" \
          ${lib.escapeShellArg "${cfg.home}/"} \
          backup@${nas}:/tank/backups/laptop/ || rc=$?

        # rsync exits with 23 if it couldn't read some files (e.g. root-owned
        # files in your home dir from Docker/VMs) and 24 if files vanished
        # during the sync. We treat these as successful partial backups.
        if [ "$rc" -eq 23 ] || [ "$rc" -eq 24 ]; then
          echo "rsync finished with warnings (code $rc), treating as success."
          rc=0
        fi

        # Lock again no matter what happened above.
        ssh root@${nas} \
          'zfs unmount ${backupsRoot}/laptop; zfs unmount ${backupsRoot}; zfs unload-key ${backupsRoot}'
        exit $rc
      '';
    };
    systemd.timers.nas-backup = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.backupTime;
        Persistent = true; # if missed (laptop asleep), run on next boot
      };
    };

    # ---- Lid behaviour ----
    # The backup runs while you're away, so the laptop must stay awake
    # when plugged in. Plug in before bed.
    services.logind.settings.Login = {
      HandleLidSwitch = lib.mkDefault "suspend"; # on battery: suspend
      HandleLidSwitchExternalPower = lib.mkDefault "lock"; # plugged in: lock only
      HandleLidSwitchDocked = lib.mkDefault "ignore"; # docked: stay on
    };

    # ---- Optional nightly reboot ----
    # Waits for a running backup, since a big one can run late.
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
        while ${pkgs.systemd}/bin/systemctl is-active --quiet nas-backup.service; do
          sleep 60
        done
        ${pkgs.systemd}/bin/systemctl reboot
      '';
    };
  };
}
