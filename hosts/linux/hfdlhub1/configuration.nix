{
  config,
  lib,
  ...
}:
let
  inherit (import ../../../modules/services/mk-container-secret.nix)
    mkContainerSecret
    ;

in
{
  imports = [
    ./hardware-configuration.nix
    ../../../profiles/adsb-hub.nix
    ../../../modules/hardware/usbfs.nix
  ];

  networking.hostName = "hfdlhub1";

  # This host has USB SDR hardware attached; raise the global usbfs
  # transfer-buffer ceiling above the 16 MB kernel default.
  hardware-profile.usbfs.enable = true;

  sops.secrets =
    lib.mapAttrs (_: secret: secret // { sopsFile = ../../../modules/secrets/sdr/hfdlhub1.yaml; })
      {
        "docker/hfdlhub1/dumphfdl1.env" = mkContainerSecret "dumphfdl-1";
        "docker/hfdlhub1/dumphfdl2.env" = mkContainerSecret "dumphfdl-2";
        "docker/hfdlhub1/dumphfdl3.env" = mkContainerSecret "dumphfdl-3";
      };

  services = {
    adsb.containers = [

      ###############################################################
      # DOZZLE AGENT
      ###############################################################
      (import ../../../modules/services/mk-dozzle-agent.nix {
        image = config.shared.dockerImages.dozzle;
      })

      ###############################################################
      # DUMPHFDL-1
      ###############################################################
      (config.services.adsb.mkSdrContainer {
        name = "dumphfdl-1";
        image = config.shared.dockerImages.dumphfdl;

        tty = true;
        restart = "always";

        environmentFiles = [
          config.sops.secrets."docker/hfdlhub1/dumphfdl1.env".path
        ];

        tmpfs = [
          "/var/log"
          "/tmp"
        ];

        volumes = [
          "/dev:/dev"
          "/opt/adsb/data/dumphfdl1-data:/opt/dumphfdl"
          "/opt/adsb/data/dumphfdl1-scanner:/opt/scanner"
        ];

      })

      ###############################################################
      # DUMPHFDL-2
      ###############################################################
      (config.services.adsb.mkSdrContainer {
        name = "dumphfdl-2";
        image = config.shared.dockerImages.dumphfdl;

        tty = true;
        restart = "always";

        # Serialise startup against the sibling decoders: all three share
        # the sdrplay_apiService and three RSP1a devices, and starting in
        # parallel races for them. Previously written as Compose's
        # `depends_on`, which this module never read.
        dependsOn = [ "dumphfdl-1" ];

        environmentFiles = [
          config.sops.secrets."docker/hfdlhub1/dumphfdl2.env".path
        ];

        tmpfs = [
          "/var/log"
          "/tmp"
        ];

        volumes = [
          "/dev:/dev"
          "/opt/adsb/data/dumphfdl2-data:/opt/dumphfdl"
          "/opt/adsb/data/dumphfdl2-scanner:/opt/scanner"
        ];
      })

      ###############################################################
      # DUMPHFDL-3
      ###############################################################
      (config.services.adsb.mkSdrContainer {
        name = "dumphfdl-3";
        image = config.shared.dockerImages.dumphfdl;

        tty = true;
        restart = "always";

        dependsOn = [
          "dumphfdl-1"
          "dumphfdl-2"
        ];

        environmentFiles = [
          config.sops.secrets."docker/hfdlhub1/dumphfdl3.env".path
        ];

        tmpfs = [
          "/var/log"
          "/tmp"
        ];

        volumes = [
          "/dev:/dev"
          "/opt/adsb/data/dumphfdl3-data:/opt/dumphfdl"
          "/opt/adsb/data/dumphfdl3-scanner:/opt/scanner"
        ];
      })
    ];
  };
}
