# Declared Z-Wave lock user codes, applied through zwave-js-server: the codes
# that open each deadbolt, as one list rather than as whatever was typed into
# each keypad. See ./lock_codes.py for exactly what is changed.
#
# The codes themselves are NOT in this declaration, and must not be. Nix store
# paths are world-readable, so the store file holds node IDs and settings only
# and the codes come from `codesFile`, read at run time -- a sops secret, with
# `restartUnits` so changing it re-applies.
#
# Runs at boot, whenever zwave-js restarts (PartOf), and whenever either the
# declaration or the secret changes.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.zwave-js-lock-codes;

  apply = pkgs.writers.writePython3Bin "zwave-js-lock-codes" {
    libraries = [ pkgs.python3Packages.websockets ];
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./lock_codes.py);

  declaration = pkgs.writeText "zwave-js-lock-codes.json" (
    builtins.toJSON {
      inherit (cfg)
        url
        timeout
        nodes
        prune
        ;
    }
  );
in
{
  options.services.zwave-js-lock-codes = {
    enable = lib.mkEnableOption "declared Z-Wave lock user codes";

    url = lib.mkOption {
      type = lib.types.str;
      default = "ws://127.0.0.1:${toString config.services.zwave-js.port}";
      defaultText = lib.literalExpression ''"ws://127.0.0.1:''${toString config.services.zwave-js.port}"'';
      description = "zwave-js-server's websocket.";
    };

    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds to wait for zwave-js-server's driver to be ready.";
    };

    nodes = lib.mkOption {
      type = lib.types.listOf lib.types.ints.positive;
      default = [ ];
      example = [
        102
        109
      ];
      description = ''
        The locks' node IDs. Every one of them is given the same codes: that
        is the point of declaring them centrally, so that a code removed from
        the list is gone from every door.
      '';
    };

    codesFile = lib.mkOption {
      # externalPath, not path: a Nix *path value* survives the assertion
      # below, because toString reports where it came from, and is then
      # copied into the store world-readable by the interpolation in
      # ExecStart. externalPath (absolute, inStore = false) rejects a path
      # value outright while still taking the runtime string sops hands over.
      type = lib.types.nullOr lib.types.externalPath;
      default = null;
      example = lib.literalExpression ''config.sops.secrets."home-automation/lock-codes".path'';
      description = ''
        A JSON file of `{"<slot>": {"name": "<who>", "code": "<digits>"}}`,
        read at run time and never copied into the Nix store. Each slot is
        enabled with that code on every declared lock.

        A code must be digits only, as a JSON string -- a number would lose a
        leading zero -- and within the length the lock's own metadata
        reports. Two slots may not share a code.
      '';
    };

    prune = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Clear any slot a lock holds that the declaration does not name, so
        the list is the whole truth about who can open the door.

        Off by default because it is the one setting here that can take away
        access: turned on before every code in use is in `codesFile`, it
        removes the ones that are missing. Empty slots are never written, so
        turning it on costs nothing once the list is complete.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.codesFile != null;
        message = "services.zwave-js-lock-codes: codesFile must be set.";
      }
      {
        assertion = cfg.nodes != [ ];
        message = "services.zwave-js-lock-codes: no lock node IDs are declared.";
      }
      # Defence in depth behind externalPath: that rejects a path value, this
      # rejects a *string* that already names a store path, such as one the
      # caller built with "${./codes.json}". Either way the codes would be
      # published to every user on the host and every machine the closure is
      # pushed to. Only a path produced at run time -- a sops secret under
      # /run/secrets -- keeps them off disk in the clear.
      {
        assertion = !(lib.hasPrefix builtins.storeDir (toString cfg.codesFile));
        message = ''
          services.zwave-js-lock-codes: codesFile is in the Nix store
          (${toString cfg.codesFile}), which is world-readable. Point it at a
          secret created at activation, such as
          config.sops.secrets."...".path.
        '';
      }
      {
        assertion = lib.length (lib.unique cfg.nodes) == lib.length cfg.nodes;
        message = "services.zwave-js-lock-codes: a node ID is listed twice.";
      }
    ];

    systemd.services.zwave-js-lock-codes = {
      description = "Apply declared Z-Wave lock user codes";
      requires = [ "zwave-js.service" ];
      after = [ "zwave-js.service" ];
      partOf = [ "zwave-js.service" ];
      wantedBy = [
        "zwave-js.service"
        "multi-user.target"
      ];
      # The declaration's store path is in ExecStart, so a changed node list
      # or setting changes the unit and a switch restarts it. The secret's
      # path does not change when its contents do, so the secret's own
      # restartUnits is what re-applies a changed code.
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${apply}/bin/zwave-js-lock-codes ${declaration} ${cfg.codesFile}";
        Restart = "on-failure";
        RestartSec = "60s";
        # Not DynamicUser, unlike zwave-js-associations: the codes are a sops
        # secret owned by a fixed user, and a dynamic UID cannot be given
        # read access to it.
        User = "zwave-js-lock-codes";
        Group = "zwave-js-lock-codes";
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        # The codes are in this process's memory, so: no core dump to leave
        # them on disk, and no view of other processes.
        #
        # Deliberately NOT MemoryDenyWriteExecute or PrivateUsers, which
        # would be the obvious next two. ctypes and libffi allocate
        # write-then-execute trampolines, so W^X breaks Python the moment
        # anything in the import graph reaches for them, and that failure
        # appears only at run time on the host. The rest of this set is what
        # ../zwave-js-associations already runs with.
        LimitCORE = 0;
        ProtectProc = "invisible";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
        ];
      };
    };

    users.users.zwave-js-lock-codes = {
      isSystemUser = true;
      group = "zwave-js-lock-codes";
      description = "Applies declared Z-Wave lock user codes";
    };
    users.groups.zwave-js-lock-codes = { };
  };
}
