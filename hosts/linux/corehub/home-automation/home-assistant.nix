# Home Assistant. Plan 06, 6.5, 6.19 and 6.20.
#
# Everything that matters is declared here, by the owner's requirement:
# configuration.yaml from `config`, and the parts Home Assistant keeps in
# .storage (onboarding, integrations, areas, device and entity names) through
# modules/services/home-assistant-reconciler. Nothing is set by hand in the
# UI. See "Home Assistant's configuration is declarative" in
# agent-docs/plans/PLAN_06_HOME_ASSISTANT.md for what that covers and the one
# gap (mobile_app entries come from the phone).
#
# Bound to loopback and reached only through the `ha` vhost in
# ../configuration.nix, like Grafana.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  hass = config.services.home-assistant;
  url = "https://ha.int.fredsystems.org";
in
{
  imports = [ ../../../../modules/services/home-assistant-reconciler ];

  services = {
    home-assistant = {
      enable = true;

      extraComponents = [
        "default_config"
        # Onboarding starts a met entry; the reconciler prunes it.
        "met"
        "mqtt"
        "zwave_js"
      ];

      # From the same nixpkgs as Home Assistant itself (./unstable.nix).
      customComponents = [ hass.unstablePkgs.home-assistant-custom-components.frigate ];

      # Celsius for every temperature, thermostat included, with every other
      # unit left US customary (owner; agent-docs/plans/PLAN_12_HA_CELSIUS.md).
      # Home Assistant has only two fixed unit systems and no key to mix them,
      # so US_CUSTOMARY_SYSTEM's temperature is patched. Permanent, not
      # tracked upstream: the two systems are deliberate there. The
      # home-assistant-unit-system check (flake/dev/checks.nix) holds the
      # patched package to it.
      patches = [ ./patches/unit-system-celsius.patch ];

      config = {
        default_config = { };

        # The go2rtc server below.
        go2rtc.url = "http://${config.services.go2rtc.settings.api.listen}";

        homeassistant = {
          name = "Home";
          # The house's location is not published in this repository. The
          # values come from sops through secrets.yaml, written at the end of
          # this file.
          latitude = "!secret home_latitude";
          longitude = "!secret home_longitude";
          elevation = "!secret home_elevation";
          # The home zone's radius, in metres: presence (./house-mode.nix)
          # leaves and arrives at its edge. 200 rather than the default 100
          # gives iPhone location some slack (owner, 2026-11-27).
          radius = 200;
          unit_system = "us_customary";
          time_zone = config.time.timeZone;
          country = "US";
          currency = "USD";
          external_url = url;
          internal_url = url;
        };

        # 60 days rather than the default 10: the presence simulation
        # (./presence-simulation.nix) is modelled on the owner's own light
        # history, and re-tuning it needs more than one weekend of it.
        # About 190 MB per 10 days (2026-12-18). agent-docs/plans/PLAN_15_VACATION_MODE.md.
        recorder.purge_keep_days = 60;
      };
    };

    home-assistant-reconciler = {
      enable = true;

      # Loopback only, reached through the nginx vhost, which is trusted for
      # X-Forwarded-For. In .storage from Home Assistant 2026.11, so set
      # here rather than in configuration.yaml; see ./unstable.nix.
      http = {
        server_host = [ "127.0.0.1" ];
        server_port = config.services.home-assistant-reconciler.port;
        use_x_forwarded_for = true;
        trusted_proxies = [ "127.0.0.1/32" ];
      };

      owner = {
        name = "Fred";
        username = "fred";
        passwordFile = config.sops.secrets."home-assistant/owner_password".path;
      };

      secrets = {
        mqtt-password = config.sops.secrets."home-assistant/mqtt/homeassistant".path;
        frigate-password = config.sops.secrets."home-assistant/frigate_password".path;
        frigate-rtsp-url = config.sops.templates."frigate-rtsp-url-template".path;
      };

      integrations = {
        mqtt.steps.broker = {
          broker = "127.0.0.1";
          port = 1883;
          username = "homeassistant";
          password._secret = "mqtt-password";
          # A required section from Home Assistant 2026.11: plain TCP, no TLS
          # client certificate or CA, as before.
          other_settings = {
            set_client_cert = false;
            set_ca_cert = "off";
            transport = "tcp";
          };
        };

        zwave_js.steps.manual.url = "ws://127.0.0.1:${toString config.services.zwave-js.port}";

        # Plan 06, 6.11. Over the TLS name, as the login nvrhub's
        # frigate-users.nix keeps for it; Frigate's unauthenticated
        # 127.0.0.1:5000 listener is never published. Camera state and
        # switches arrive over MQTT, which Frigate publishes to the broker
        # above.
        frigate.steps.user = {
          url = "https://nvr.int.fredsystems.org";
          validate_ssl = true;
          username = "homeassistant";
          password._secret = "frigate-password";
        };

        # Live video comes from nvrhub's go2rtc restream of each camera's
        # substream (`<name>_sub`, ../../nvrhub/frigate.nix), which needs a
        # login from off-host. The HomeKit cameras stream the same source. The integration renders this per camera, with
        # `name` the Frigate camera name. The rest are the flow's defaults,
        # stated because the options form submits every field.
        frigate.optionsFlow.init = {
          rtsp_url_template._secret = "frigate-rtsp-url";
          enable_webrtc = false;
          notification_proxy_enable = true;
          media_browser_enable = true;
          notification_proxy_expire_after_seconds = 0;
        };
      };

      # Onboarding's own entries (met, radio_browser, shopping_list,
      # google_translate) and its default areas go; only what is declared here
      # stays. Entries configuration.yaml creates, like sun, are kept.
      pruneIntegrations = true;
      pruneAreas = true;

      # 6.20. Daily at 02:30, database included, a week kept, in
      # /var/lib/hass/backups. Unencrypted: the NAS that pulls them holds
      # every other backup in the clear too, and a restore then needs no key
      # beyond what is already in sops.
      backup = {
        automatic_backups_configured = true;
        create_backup = {
          agent_ids = [ "backup.local" ];
          include_database = true;
          password = null;
        };
        agents."backup.local".protected = false;
        retention = {
          copies = 7;
          days = null;
        };
        schedule = {
          recurrence = "daily";
          time = "02:30:00";
        };
      };
    };

    # Source side only: proves the backups are being made, not that the NAS
    # pulled them. See modules/monitoring/agent/backup-freshness.nix.
    backupFreshness.artifacts.home-assistant = {
      path = "${hass.configDir}/backups";
      pattern = "*.tar";
      # Daily, so a healthy age peaks just over 24 h.
      maxAgeSeconds = 108000;
      # Seven kept; more means retention stopped working.
      maxCount = 9;
      description = "Home Assistant backups";
    };
  };

  # Camera live view over WebRTC, through a go2rtc server for Home
  # Assistant. Home Assistant only runs its own go2rtc inside its Docker
  # image; anywhere else its go2rtc integration needs `go2rtc.url`
  # (homeassistant/components/go2rtc/__init__.py). It registers each
  # camera's stream (nvrhub's restream) with this server, and the browser or
  # app streams from it directly over WebRTC, not through nginx. The API and
  # RTSP stay on loopback; WebRTC is LAN-reachable on 8555/tcp.
  #
  # corehub runs no other go2rtc. nvrhub's is the camera restream, separate.
  services.go2rtc = {
    enable = true;
    package = hass.unstablePkgs.go2rtc;
    settings = {
      api.listen = "127.0.0.1:1984";
      rtsp.listen = "127.0.0.1:8554";
      webrtc.listen = ":8555/tcp";
    };
  };

  # FIXME(nixos-go2rtc-api-streams-readonly-config): WORKAROUND, not a fix.
  # Home Assistant adds each camera's stream through go2rtc's API, and go2rtc
  # saves an API change into the first -config file it was given. The NixOS
  # module gives it only the one in the Nix store, read-only, and holding
  # `streams: {}`, which go2rtc's YAML patcher cannot insert into either, so
  # every add failed with 400 ("yaml: line 7: did not find expected key"),
  # live view fell back from WebRTC, and Home Assistant logged each failed
  # request with the camera's RTSP URL, password included. A writable file
  # goes first to take those changes; the declared settings still come from
  # the store. Under /run, as the streams carry camera credentials: gone at
  # reboot, and Home Assistant adds them again. Delete this once the module
  # gives go2rtc a writable config of its own; tracked in
  # .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  systemd.services.go2rtc.serviceConfig = {
    RuntimeDirectory = "go2rtc";
    # The streams it writes there carry camera credentials: readable by
    # go2rtc only (the directory defaults to 0755 and go2rtc writes 0644).
    RuntimeDirectoryMode = "0700";
    UMask = "0077";
    ExecStart =
      let
        settings = (pkgs.formats.yaml { }).generate "go2rtc.yaml" config.services.go2rtc.settings;
      in
      lib.mkForce "${lib.getExe' config.services.go2rtc.package "go2rtc"} -config /run/go2rtc/streams.yaml -config ${settings}";
  };

  networking.firewall.allowedTCPPorts = [ 8555 ];

  sops = {
    # Home Assistant reads `!secret` values from secrets.yaml in its config
    # directory.
    templates."home-assistant-secrets.yaml" = {
      owner = "hass";
      path = "${hass.configDir}/secrets.yaml";
      restartUnits = [ "home-assistant.service" ];
      content = ''
        home_latitude: ${config.sops.placeholder."home-assistant/latitude"}
        home_longitude: ${config.sops.placeholder."home-assistant/longitude"}
        home_elevation: ${config.sops.placeholder."home-assistant/elevation"}
      '';
    };

    # A whole URL, because the reconciler substitutes a secret for a whole
    # value. Root-only; the reconciler reads it through LoadCredential=.
    templates."frigate-rtsp-url-template" = {
      content = "rtsp://homeassistant:${
        config.sops.placeholder."home-assistant/go2rtc_rtsp_password"
      }@nvr.int.fredsystems.org:8554/{{ name }}_sub";
      restartUnits = [ "home-assistant-reconciler.service" ];
    };

    # Home Assistant's own values, and the two it shares with Frigate on
    # nvrhub, which live in the NVR file both hosts decrypt.
    secrets = {
      "home-assistant/latitude".sopsFile =
        ../../../../modules/secrets/home-automation/home-assistant.yaml;
      "home-assistant/longitude".sopsFile =
        ../../../../modules/secrets/home-automation/home-assistant.yaml;
      "home-assistant/elevation".sopsFile =
        ../../../../modules/secrets/home-automation/home-assistant.yaml;
      "home-assistant/owner_password" = {
        sopsFile = ../../../../modules/secrets/home-automation/home-assistant.yaml;
        restartUnits = [ "home-assistant-reconciler.service" ];
      };
      "home-assistant/go2rtc_rtsp_password".sopsFile =
        ../../../../modules/secrets/home-automation/nvr.yaml;
      "home-assistant/frigate_password" = {
        sopsFile = ../../../../modules/secrets/home-automation/nvr.yaml;
        restartUnits = [ "home-assistant-reconciler.service" ];
      };
    };
  };
}
