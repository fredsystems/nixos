{
  config,
  pkgs,
  lib,
  ...
}:
{
  config = {

    # Enable networking
    networking.networkmanager.enable = true;

    # FIXME(nixpkgs-375376-stc-network-freeze): WORKAROUND, not a fix.
    #
    # Reload NetworkManager on activation instead of restarting it, so a
    # `nixos-rebuild switch` never takes the network down.
    #
    # Why this is not cosmetic: switch-to-configuration stops NetworkManager
    # in its stop pass, and then -- if systemd's store path changed, which a
    # glibc/stdenv mass rebuild causes even at an identical systemd version --
    # asks PID 1 to `daemon-reexec`. On re-exec PID 1 re-runs its generators,
    # and systemd-fstab-generator calls chase()/stat() on every fstab entry.
    # Our NFSv3 mounts (modules/data/nas-mounts.nix, mounted `hard`) then
    # block forever because the network is gone. The generator sandbox times
    # out after 90s, safe_fork(FORK_WAIT) maps that to -EPROTO, generators are
    # mandatory, and PID 1 executes `Freezing execution.` -- alive but deaf.
    # Nothing can start or stop, and `reboot` (a D-Bus call to PID 1) hangs,
    # so the box needs SysRq or the power button. Observed on maranello
    # 2026-08-29 20:21 and repeatedly on Daytona.
    #
    # Upstream: https://github.com/NixOS/nixpkgs/issues/375376 (open). The
    # NixOS systemd maintainers' stated position there is that network
    # daemons should reload rather than restart on activation -- "taking down
    # networking for stc is *very bad*" -- which is exactly this setting.
    #
    # Tradeoff: the running NetworkManager stays on the OLD store path until
    # something restarts it, so a NetworkManager update (including a security
    # fix) is not live until `systemctl restart NetworkManager` or a reboot.
    # The post-switch stale-process report (`switch-preflight.sh --deferred`
    # locally, and after every colmena switch; scripts/lib/deploy-guard.sh)
    # lists it, by asking whether the binary each running process actually
    # has open is still part of /run/current-system's closure -- so it is a
    # visible, verified state rather than a silent one. (Not ExecStart vs
    # /proc/$MAINPID/exe: units whose ExecStart is a generated
    # unit-script-*-start wrapper never match their own binary and would
    # report as permanently stale -- wpa_supplicant.service is one.)
    #
    # Deliberately NOT applied to wpa_supplicant.service: it reports
    # CanReload=no, and the 2026-08-29 journal shows it was never stopped by
    # switch-to-configuration (its disconnect was NetworkManager tearing down
    # the supplicant interface during NM's own shutdown). Forcing a lifecycle
    # change there would be speculative. It no longer needs watching for the
    # freeze: the deploy guard now stages EVERY systemd store-path change with
    # `boot` (the re-exec is the precondition that cannot be ruled out), so
    # whether a network unit is in the stop/restart set no longer decides
    # anything.
    #
    # Revert: once #375376 is fixed such that a hung generator can no longer
    # freeze PID 1 (or NixOS reloads network daemons by default), delete this
    # and the FIXME. See .github/workflows/track-upstream-fixes.yaml.
    #
    # Gated on the merged option value, so fredvps -- which sets
    # `networkmanager.enable = lib.mkForce false` and uses systemd-networkd
    # (hosts/linux/fredvps/configuration.nix:255) -- does not get a stub
    # systemd.services.NetworkManager definition.
    #
    # The mkIf MUST wrap the whole `systemd.services` attrset rather than sit
    # at `systemd.services.NetworkManager.reloadIfChanged = mkIf ...`. In the
    # latter form the attribute NAME `NetworkManager` is still part of the
    # definition, so the submodule is instantiated even when the condition is
    # false, and fredvps gains a stub NetworkManager.service in its closure.
    # Verified: with the inner form, fredvps's config.systemd.units gained a
    # "NetworkManager.service" key that it does not have on main.
    systemd.services = lib.mkMerge [
      (lib.mkIf config.networking.networkmanager.enable {
        NetworkManager.reloadIfChanged = true;
      })

      # Clear a stale PID file before avahi-daemon starts.
      #
      # avahi refuses to start if /run/avahi-daemon/pid already exists, even
      # when the PID in it belongs to no live process. It does try to clean up
      # ("Process N died: No such process; trying to remove PID file") but that
      # attempt does not succeed, and the next line is always:
      #
      #   open(/run/avahi-daemon//pid): File exists
      #   Failed to create PID file: File exists
      #
      # systemd then retries, hits the start limit within a second, and the
      # unit stays dead until someone removes the file by hand. That is not
      # hypothetical: maranello's avahi died this way on the 2026-12-26 reboot
      # (daemon exited without unlinking its own PID file) and stayed down for
      # 13 hours, which took `maranello.local` off the air and made Prometheus
      # report the host as down while it was serving metrics the whole time.
      #
      # /run/avahi-daemon is NOT a systemd RuntimeDirectory here -- the unit
      # only lists it under ReadWritePaths -- so nothing wipes it between
      # starts. Making it a RuntimeDirectory would be the tidier fix, but the
      # socket unit's ListenStream lives in that same directory and would be
      # removed along with it.
      #
      # Safe unconditionally: `-` ignores a failed rm, and removing the file is
      # a no-op when it is absent. Under systemd the PID file guards nothing
      # anyway -- the unit cannot be started twice.
      (lib.mkIf config.services.avahi.enable {
        avahi-daemon.serviceConfig.ExecStartPre = [
          "-${pkgs.coreutils}/bin/rm -f /run/avahi-daemon/pid"
        ];
      })
    ];

    environment.systemPackages = with pkgs; [
      pass
      wget
      unzip
      file
      zip
      (lib.lowPrio toybox)
      inetutils
      nix-index
      lm_sensors
      dig
      nethogs
      inotify-tools
      usbutils
      hwdata
      airspy
      pciutils
      nixos-needsreboot
    ];

    services = {
      # mDNS/Bonjour, for `<host>.local` discovery on the LAN.
      #
      # Disabled on internet-facing nodes. It is a LAN discovery protocol
      # with nothing to discover on a VPS, and enabling it there means a
      # daemon bound to the public interface advertising the host's
      # existence, plus UDP 5353 open in the firewall.
      #
      # Not currently exploitable -- mDNS is link-local by design (TTL 1,
      # and responders ignore off-link unicast queries), and a query sent
      # to fredvps's public address from off-net got no reply. This is
      # removing surface that serves no purpose, not closing a live hole.
      #
      # Docker's bridge and libvirt's NAT bridge carry no mDNS peers, and
      # publishing them is actively harmful: avahi registers an address record
      # per interface, so `<host>.local` answered with 172.17.0.1 and
      # 192.168.122.1 alongside the real LAN addresses. A resolver that picks
      # one gets a connection that cannot work, which presents as the host
      # being down.
      #
      # Nothing here resolves anything THROUGH these interfaces, so ignoring
      # them costs nothing: no container mounts /run/avahi-daemon/socket,
      # containers have no nss-mdns of their own (a container resolving
      # `<host>.local` goes via Docker's embedded DNS at 127.0.0.11 to the
      # host's resolver, and corehub's AdGuard answers it from a rewrite --
      # avahi is not in that path), and anything that genuinely needs LAN mDNS
      # discovery must use host networking anyway, because mDNS is link-local
      # and does not cross Docker's NAT. Home Assistant, the one service here
      # that really needs mDNS, is a native service doing its own zeroconf.
      #
      # A denylist, not `allowInterfaces`. Both take exact names only -- no
      # globs (avahi-daemon.conf(5)) -- so neither can match the `veth*` and
      # `br-<hash>` interfaces that churn on every container restart (80
      # join/register events in 7 days on corehub). A whitelist could, but it
      # would have to name each host's real NIC, and if that name ever changed
      # avahi would publish NOTHING and the host would silently look down. The
      # denylist fails the safe way round: a renamed bridge means a useless
      # address record comes back, which is cosmetic. docker0 and virbr0 are
      # fixed names assigned by Docker and libvirt, not kernel-predictable NIC
      # names, so they do not drift in the first place.
      avahi = {
        enable = !config.deployment.internetFacing;
        nssmdns4 = true;
        settings = {
          # NOT `services.avahi.denyInterfaces`. That spelling still exists as
          # a mkRenamedOptionModule alias for this exact path, and using it
          # emits `evaluation warning: The option services.avahi.denyInterfaces
          # ... has been renamed`, which CI treats as a build failure.
          server.deny-interfaces = [
            "docker0"
            "virbr0"
          ];

          publish = {
            disable-publishing = false;
            publish-addresses = true;
            publish-workstation = true;
          };
        };
      };
      fwupd.enable = true;

      udev.packages = with pkgs; [
        airspy
      ];

      logind = {
        settings = {
          Login = {
            KillUserProcesses = true;
          };
        };
      };
    };

    security.polkit.enable = true;
    security.polkit.extraConfig = ''
      polkit.addRule(function(action, subject) {
        if (
          subject.isInGroup("users")
            && (
              action.id == "org.freedesktop.login1.reboot" ||
              action.id == "org.freedesktop.login1.reboot-multiple-sessions" ||
              action.id == "org.freedesktop.login1.power-off" ||
              action.id == "org.freedesktop.login1.power-off-multiple-sessions"
            )
          )
        {
          return polkit.Result.YES;
        }
      })
    '';
  };
}
