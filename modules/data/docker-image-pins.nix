{ lib, ... }:
{
  # Single source of truth for every container image this fleet runs,
  # across every registry -- not just ghcr.io/sdr-enthusiasts. Follows the
  # same "shared value used by multiple hosts" idiom as nas-mounts.nix /
  # sync-hosts.nix / wifi-networks.nix in this directory: the data lives
  # directly in an option's default, and host configs read
  # config.shared.dockerImages.<name> instead of inlining the
  # repo:tag@digest string.
  #
  # WHY CENTRALIZE EVEN SINGLE-HOST IMAGES
  #
  # Some images (acarshub, acarsRouter, xng) are genuinely shared verbatim
  # across hosts, and another repeats multiple times within one host's own
  # file (dumphfdl x3 in hfdlhub1) -- both are the same underlying risk: nothing stops the copies from drifting apart on a manual edit.
  # Splitting "shared images live here, single-host images stay inline"
  # was considered and rejected as more confusing than one consistent
  # rule, so every image is here, including ones only one host runs
  # today. A CI cost objection to that (any file under modules/ used to
  # force a full 10-host rebuild) no longer applies: the impacted-hosts
  # classifier (scripts/impacted-hosts.sh) now decides from a real
  # derivation diff, so a pin bump here only rebuilds the hosts that
  # actually import it, regardless of file location.
  #
  # RENOVATE
  #
  # The `customManagers` regex manager in .github/renovate.json5 matches
  # on the quoted `registry/repo:tag@sha256:digest` value itself, not on
  # the attribute name preceding it, so it updates entries here exactly
  # like it previously updated inline `image = "...";` strings. See that
  # file's comments before changing the shape of entries below.
  #
  # ONE BLANK LINE BETWEEN PINS
  #
  # Renovate opens one PR per image, often a dozen within a minute, each
  # changing one line of this file from the same base. Git's three-way
  # merge treats edits to ADJACENT lines as a conflict even when they touch
  # different attributes, so with pins on consecutive lines the merge queue
  # kept ejecting bumps whose neighbour had landed first. A single unchanged
  # line between any two pins (blank or comment) is enough for git to merge
  # them cleanly. Enforced by scripts/check-docker-pin-spacing.sh (pre-commit
  # hook + `checks.docker-pin-spacing`); do not collapse the spacing.
  #
  # `acars2posAlt` is pinned here even though adsbhub's container block that
  # would use it is currently commented out (alternate configuration) --
  # kept so Renovate still tracks it and the pin is ready if re-enabled.
  options.shared.dockerImages = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    default = {
      # Shared by every host that imports profiles/adsb-hub.nix or
      # modules/services/adsb-docker-units.nix directly (adsbhub), via
      # modules/services/mk-dozzle-agent.nix.
      # Release tags only -- NOT the rolling `v12-next-alpine` branch build
      # this briefly sat on; see the amir20/dozzle rule in
      # .github/renovate.json5 for how it got there and what now prevents it.
      dozzle = "amir20/dozzle:v11.6.7@sha256:2bfe2e4a8616969a5a6e640a9c56919b11ac10257537d05ce4d250fede45a4b9";

      # acarshub + vdlmhub hosts
      xng = "ghcr.io/sdr-enthusiasts/docker-xng:latest-build-48@sha256:f4a826554059f0a55df7a860bde923e07042fcf842e44e813a7b5b3c4e4e8396";

      # fredvps host
      fredSite = "ghcr.io/fredsystems/fred-site:latest-build-8@sha256:53659b897364c139dc504e6824ae999febdfe96616fbf306b8681a493510ed81";

      # fredvps: zabnatca.org. The WordPress tag sets PHP and Apache only:
      # WordPress core updates itself in the data volume (major auto-updates
      # are on), so the tag says nothing about the WordPress version running.
      zabnatcaWordpress = "wordpress:7.2.0@sha256:02ef7e6591ddaf2d34d17412c4b2119a49097a125739e59ff4cac4c7866e47e8";

      # Held on the 9.7 LTS line by a Renovate rule; see .github/renovate.json5.
      zabnatcaMysql = "mysql:9.7.4.1@sha256:5f4a2cb7e07ec00c119d129fea05b4f6013017ff1967eec9754c33dbb076be96";

      # fredvps: the static replacement for zabnatca.org, on a test subdomain.
      # Only `latest` is published, so Renovate follows its digest.
      zabnatcaSite = "ghcr.io/fredsystems/zabnatca-site:latest@sha256:318bbe8be920fcc4b78bb6f395146a2368a122cbaa648607e735634a89b6bc46";

      # fredvps: freminal.com. Only `latest` is published, so Renovate follows
      # its digest; every data sync from freminal produces a new image.
      freminalSite = "ghcr.io/fredsystems/freminal-website:latest@sha256:7fcdb7b43234cdbaab7ceaf3e90b34c92795b4a0cdfcb003fff52410a00c6c5c";

      sdreImageApi = "ghcr.io/sdr-enthusiasts/sdre-image-api:latest-build-8@sha256:cc479c2c4e0c66925c62be1ae1151acac27c7265776ef010a54423ceb1556d4a";

      tar1090 = "ghcr.io/sdr-enthusiasts/docker-tar1090:telegraf-build-1525@sha256:f36be2055a8c81e7635a6d3321aa8a7cd6db0352536bed85c43c6fbf13c0c7ce";

      # Shared verbatim: adsbhub + fredvps.
      acarsRouter = "ghcr.io/sdr-enthusiasts/acars_router:latest-build-607@sha256:f90f0f84c08a800f5f2f41ec735c0ec42afde8df39a068bc57f5517c8098136b";

      acarshub = "ghcr.io/sdr-enthusiasts/docker-acarshub:latest-build-1539@sha256:c7d9d49aee84e40eadab65e902650b703c9a0aa8aefae928711cc47c26497b0d";

      # hfdlhub1 host
      dumphfdl = "ghcr.io/sdr-enthusiasts/docker-dumphfdl:latest-build-220@sha256:4d30ab8f55e6cad2bbc1f40247f6242df08071665bb9df11eae3a75c636efcd2";

      # hfdlhub2 host
      hfdlobserver = "ghcr.io/sdr-enthusiasts/docker-hfdlobserver:latest-build-47@sha256:419f7eb17ec7b77ebf20771198832c2b0d98d748528bc149d94102cd95cb1ab9";

      # adsbhub host
      airspyAdsb = "ghcr.io/sdr-enthusiasts/airspy_adsb:latest-build-334@sha256:9833dc373442381e074a6dcdf91d04d7bd1b1c0a7f9c2ed993881c5ed549719b";

      adsbUltrafeeder = "ghcr.io/sdr-enthusiasts/docker-adsb-ultrafeeder:telegraf-build-1009@sha256:8cc79647ee7f1361a97235f018b3cbb2f789c2201473e7f2d5732ea503bd59ca";

      dump978 = "ghcr.io/sdr-enthusiasts/docker-dump978:telegraf-build-821@sha256:8cb4a0ebb1f871fe17da08ba4cb93d925d06aacfa986d3eb33f4d2320835a17f";

      adsbhub = "ghcr.io/sdr-enthusiasts/docker-adsbhub:latest-build-549@sha256:de239bb3dfc695b3c8dc71c70d656ea4944bd980dadb49f7791353517c5f32c3";

      flightradar24 = "ghcr.io/sdr-enthusiasts/docker-flightradar24:latest-build-878@sha256:876b92ef72061449d4935657f824a8964f15d0a78740233eefd010495ff24656";

      piaware = "ghcr.io/sdr-enthusiasts/docker-piaware:latest-build-685@sha256:4023d74efe9158f0a9cdaf443a2ecc363345084c669be20e9facf8f5ede9636a";

      planefinder = "ghcr.io/sdr-enthusiasts/docker-planefinder:latest-build-561@sha256:468b79540596b63547b42f735a136f3c7d8344196a7f6ae119981be103eeee67";

      planewatch = "ghcr.io/plane-watch/docker-plane-watch:v0.0.11@sha256:514dfc6ccf216b5b042b3573a818edec1191fbf148bbc3c722489d27b2ef0da6";

      radarvirtuel = "ghcr.io/sdr-enthusiasts/docker-radarvirtuel:latest-build-827@sha256:e4094bf0db6b69e6a6f184bb5dc7b5fef39e4484798b18ee7d43d07f31e752a5";

      airnavradar = "ghcr.io/sdr-enthusiasts/docker-airnavradar:latest-build-908@sha256:f94c703133fffe9a93f06b0659a202f615c56e7b956310f600b83e82dde925ef";

      openskyNetwork = "ghcr.io/sdr-enthusiasts/docker-opensky-network:latest-build-865@sha256:ad451ba24bc63ab6a1da2320eb6db040227e7c2d87fb8ada307b4326411d0a86";

      sdrmap = "ghcr.io/sdr-enthusiasts/docker-sdrmap:latest-build-123@sha256:31e0812e4ffa2a91e866f56d39483b11f8aac989ab59c94e753ee4c33696f226";

      acarshubV4 = "ghcr.io/sdr-enthusiasts/docker-acarshub:v4-latest-build-83@sha256:6ed56936fdc0eba3302449a437368a9e5e00fccb604ea12c8396b870ccccf636";

      acars2posAlt = "ghcr.io/rpatel3001/docker-acars2pos:latest-build-32@sha256:79eef9eaaa123f79a350e466452d577e71a6f11cedebad59ff91ebf97a6b6ea8"; # inactive (commented-out alternative)

      acars2pos = "ghcr.io/fredclausen/docker-acars2pos:latest-build-13@sha256:9c2b25ae19f649d66957f5f55d6e13e9e1d7a6cdffcaa020c774d5374a4dec48";

      degoog = "ghcr.io/degoog-org/degoog:1.3.0@sha256:1193ce6158f8ae6f83051af7cdd016dd2d2c4e26f82d8444b25e1ce7f4eb45a0";

      syncclipboard = "jericx/syncclipboard-server:v3.3.6@sha256:97c52b517a5513b15780c88ca736dbebbe26440555aaec2a5a840670a38fc290";
    };
    description = "Every container image this fleet runs, keyed by logical name. See the module header for why every image is here, not just the ones shared across hosts.";
  };
}
