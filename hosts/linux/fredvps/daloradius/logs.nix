{ lib, pkgs, ... }:
# Files for daloRADIUS's log pages, which read a plain file and know nothing
# of the journal. FreeRADIUS logs to the journal (radiusd -l stdout), and the
# journal is what Loki ships, so it stays there; this copies it out.
#
#   radius.log    FreeRADIUS's own output, the RADIUS log page. With auth = yes
#                 (../radius/raddb.patch) that includes one "Login OK" /
#                 "Login incorrect" line per request, with the device.
#   services.log  The RADIUS stack's units, the System log page. Deliberately
#                 not the whole host's log: operators of daloRADIUS need not see
#                 sshd, fail2ban or the other sites.
#
# The Boot log page is left pointing at nothing (./settings-overrides.php).
#
# Each copy is a journalctl follower that resumes from a saved cursor, so a
# restart neither repeats nor drops lines (one killed outright repeats lines
# since its last clean stop). The files are radius:daloradius 0640: the logins
# in them are not for every local user.
let
  logDir = "/var/log/radius";

  exports = {
    radius = {
      file = "radius.log";
      # The process's own lines, without systemd's start/stop messages, which
      # the page's Auth/Info/Error filters would not know.
      matches = [ "_SYSTEMD_UNIT=freeradius.service" ];
      # FreeRADIUS stamps its own lines, as its radius.log would have them.
      output = "cat";
    };
    services = {
      file = "services.log";
      matches = lib.concatMap (unit: [
        "-u"
        unit
      ]) units;
      output = "short-iso";
    };
  };

  units = [
    "freeradius.service"
    "radius-schema.service"
    "mysql.service"
    "daloradius-config.service"
    "daloradius-migrate.service"
    "phpfpm-daloradius.service"
  ];

  mkExporter = name: e: {
    description = "Copy the journal to ${logDir}/${e.file} for daloRADIUS";
    wantedBy = [ "multi-user.target" ];
    after = [
      "systemd-journald.service"
      "systemd-tmpfiles-setup.service"
      "freeradius.service"
    ];
    path = [
      pkgs.coreutils
      pkgs.systemd
    ];
    serviceConfig = {
      User = "radius";
      Group = "daloradius";
      SupplementaryGroups = [ "systemd-journal" ];
      # Not LogsDirectory = "radius", though it is FreeRADIUS's: systemd
      # re-owns such a directory, recursively, whenever a starting unit's
      # user or group differs from its owner's, and this unit's group does.
      # FreeRADIUS starting would then hand these files back to radius:radius.
      StateDirectory = "radius-log-export";
      UMask = "0027";
      Restart = "always";
      RestartSec = 5;
    };
    script = ''
      log=${logDir}/${e.file}
      cursor=/var/lib/radius-log-export/${name}.cursor
      touch "$log"
      chgrp daloradius "$log"
      chmod 0640 "$log"
      args=(--follow --no-pager --output=${e.output} --cursor-file="$cursor")
      # First run: everything the journal still holds.
      [ -s "$cursor" ] || args+=(--lines=all)
      exec journalctl "''${args[@]}" ${lib.escapeShellArgs e.matches} >>"$log"
    '';
  };
in
{
  systemd = {
    services = lib.mapAttrs' (
      name: e: lib.nameValuePair "radius-log-export-${name}" (mkExporter name e)
    ) exports;

    # FreeRADIUS's LogsDirectory, with the ownership it gives it, so it is
    # there on a first boot whichever starts first and is never re-owned.
    tmpfiles.settings."10-radius-logs".${logDir}.d = {
      user = "radius";
      group = "radius";
      mode = "0755";
    };
  };

  # daloRADIUS reads the whole file on every view. copytruncate: the followers
  # keep their file open.
  services.logrotate.settings.daloradius-logs = {
    files = map (e: "${logDir}/${e.file}") (lib.attrValues exports);
    frequency = "weekly";
    rotate = 4;
    maxsize = "10M";
    copytruncate = true;
    compress = true;
    missingok = true;
    notifempty = true;
    su = "radius daloradius";
  };
}
