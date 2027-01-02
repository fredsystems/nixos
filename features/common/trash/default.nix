{
  pkgs,
  config,
  lib,
  ...
}:
let
  allUsers = config.shared.allUsers;
  repair = pkgs.writers.writePython3Bin "autotrash-repair" { } (
    builtins.readFile ./repair-trashinfo.py
  );

  # See prune-trash.sh: autotrash on its own only empties the home trash, so
  # anything deleted on another filesystem (~/GitHub is its own mount on
  # maranello) was never aged out at all.
  prune = pkgs.writeShellApplication {
    name = "prune-trash";
    runtimeInputs = [
      pkgs.autotrash
      pkgs.coreutils
      repair
    ];
    text = builtins.readFile ./prune-trash.sh;
  };
in
{
  config = {
    environment.systemPackages = [
      pkgs.autotrash
      pkgs.gtrash
    ];

    home-manager.users = lib.genAttrs allUsers (_: {
      systemd.user = {
        services = {
          autotrash = {
            Unit = {
              Description = "Empty Trash";
            };
            Service = {
              Type = "oneshot";
              # Repairs and purges every trash directory this user can
              # reach, one at a time: one unreadable .trashinfo (or a
              # missing info/ directory) makes autotrash abort without
              # deleting anything, and with --trash-mounts it would abort
              # the other filesystems' purges along with it.
              ExecStart = lib.getExe prune;
            };
          };
        };

        timers = {
          autotrash = {
            Unit.Description = "Empty Trash";
            Timer = {
              Unit = "autotrash.service";
              Persistent = true;
              OnCalendar = "06:00";
            };
            Install.WantedBy = [ "timers.target" ];
          };
        };
      };
    });
  };
}
