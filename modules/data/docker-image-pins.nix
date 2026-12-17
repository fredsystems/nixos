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
      dozzle = "amir20/dozzle:v11.6.3@sha256:c72706ef053551396484a067536a9784a1815e80f061c7e57aecdb366932a712";

      # acarshub + vdlmhub hosts
      xng = "ghcr.io/sdr-enthusiasts/docker-xng:latest-build-37@sha256:c058fa5ee4cb2a4cea7b50d863a22f5a24a52a512fb94cc3fa926ecfee0c0c72";

      # fredvps host
      fredSite = "ghcr.io/fredsystems/fred-site:latest-build-8@sha256:53659b897364c139dc504e6824ae999febdfe96616fbf306b8681a493510ed81";

      # fredvps: zabnatca.org. The WordPress tag sets PHP and Apache only:
      # WordPress core updates itself in the data volume (major auto-updates
      # are on), so the tag says nothing about the WordPress version running.
      zabnatcaWordpress = "wordpress:7.2.0@sha256:d04d53f6375c64973f5f1980f7700c466cc469818f52363dafd90671b6906ad6";

      # Held on the 9.7 LTS line by a Renovate rule; see .github/renovate.json5.
      zabnatcaMysql = "mysql:9.7.4.1@sha256:2649e23cc0ddb47550b1d4159662390e43a2326a190ae40365479ef94bded9c0";

      # fredvps: the static replacement for zabnatca.org, on a test subdomain.
      # Only `latest` is published, so Renovate follows its digest.
      zabnatcaSite = "ghcr.io/fredsystems/zabnatca-site:latest@sha256:309e160dbca7580ca5110bd51fa4a5ce9c8d9352b9e2e13be59e74119ed03d14";

      # fredvps: freminal.com. Only `latest` is published, so Renovate follows
      # its digest; every data sync from freminal produces a new image.
      freminalSite = "ghcr.io/fredsystems/freminal-website:latest@sha256:8d064929ce1d9ba81d52979baaa5404af221703d3cfda0f014fdaaa5a3357254";

      sdreImageApi = "ghcr.io/sdr-enthusiasts/sdre-image-api:latest-build-8@sha256:cc479c2c4e0c66925c62be1ae1151acac27c7265776ef010a54423ceb1556d4a";

      tar1090 = "ghcr.io/sdr-enthusiasts/docker-tar1090:telegraf-build-1520@sha256:42a57f7fdb9e0a665aa8991fd6490484537829c6111fd0d459f9cdb870b3e602";

      # Shared verbatim: adsbhub + fredvps.
      acarsRouter = "ghcr.io/sdr-enthusiasts/acars_router:latest-build-604@sha256:13f2f985cfd1329cecc28c05d21edee792035bd87229575b27bd42b86e825fc9";

      acarshub = "ghcr.io/sdr-enthusiasts/docker-acarshub:latest-build-1535@sha256:8e09a7ab061d2beeeb4cc8fd36acb8d524085dd23f65306244599a5bd52b2b28";

      # hfdlhub1 host
      dumphfdl = "ghcr.io/sdr-enthusiasts/docker-dumphfdl:latest-build-216@sha256:20b68f8eca03925774fb06d8d7a6a3e559c4186031211bc1accee7b8c296550d";

      # hfdlhub2 host
      hfdlobserver = "ghcr.io/sdr-enthusiasts/docker-hfdlobserver:latest-build-44@sha256:c5a7d441697a0959e13a4767ecaafdbf22e7f2c8f710c7454c35469a09d41236";

      # adsbhub host
      airspyAdsb = "ghcr.io/sdr-enthusiasts/airspy_adsb:latest-build-331@sha256:7f94a4c1ab46ae763779d37430b0ce1ab7eeaa8e00a6c969e8505ba7d1a0376b";

      adsbUltrafeeder = "ghcr.io/sdr-enthusiasts/docker-adsb-ultrafeeder:telegraf-build-1004@sha256:474687e949f696460ba6cf02f5a1179ad082ea051743839ed1435bf2d1c6ec85";

      dump978 = "ghcr.io/sdr-enthusiasts/docker-dump978:telegraf-build-817@sha256:a8c3b95eba0f9a203ed6a2bd734c185be2b12b4574e3bd9e55dc48d1cc0fa9b3";

      adsbhub = "ghcr.io/sdr-enthusiasts/docker-adsbhub:latest-build-546@sha256:2a12260c9288755bbdcdd7398466dc95b7cd22400fdaa580fd534aaa7b0c08fb";

      flightradar24 = "ghcr.io/sdr-enthusiasts/docker-flightradar24:latest-build-875@sha256:3a3a69d9c638cbf92b1c6bb48c3a520eb1107bdd1a454ae07196695a3d63885a";

      piaware = "ghcr.io/sdr-enthusiasts/docker-piaware:latest-build-683@sha256:2b5f9228a2b9a6a947319950023bb3cacc2e25144a28491ae1609e9dc8711bad";

      planefinder = "ghcr.io/sdr-enthusiasts/docker-planefinder:latest-build-558@sha256:20f48bac1de5d3599fe67d9a035173ad23c8eb88d051f6e9f2551fbcae0699c2";

      planewatch = "ghcr.io/plane-watch/docker-plane-watch:v0.0.11@sha256:514dfc6ccf216b5b042b3573a818edec1191fbf148bbc3c722489d27b2ef0da6";

      radarvirtuel = "ghcr.io/sdr-enthusiasts/docker-radarvirtuel:latest-build-825@sha256:0f581f16a3873fde79a3e6dafa20939efc0b2e12d465092f2ba0afd458892647";

      airnavradar = "ghcr.io/sdr-enthusiasts/docker-airnavradar:latest-build-906@sha256:d8a298495277a176f70b178ce2ff749203ac24a8e07c0e5760ee71aa39fe5a29";

      openskyNetwork = "ghcr.io/sdr-enthusiasts/docker-opensky-network:latest-build-861@sha256:0314cd4d73d394ae9d54335b77a753fc088cb33dc01c3de529bdfb64c2288523";

      sdrmap = "ghcr.io/sdr-enthusiasts/docker-sdrmap:latest-build-121@sha256:6a2a06d84d217bf316f5f08c865058ff275a5b15b24371cdc57cb3fccc90e31f";

      acarshubV4 = "ghcr.io/sdr-enthusiasts/docker-acarshub:v4-latest-build-81@sha256:3fb93fb4f0f122b7f22c5f125bf531b8b88c2655f07f3747b13fd9845067f5e8";

      acars2posAlt = "ghcr.io/rpatel3001/docker-acars2pos:latest-build-32@sha256:79eef9eaaa123f79a350e466452d577e71a6f11cedebad59ff91ebf97a6b6ea8"; # inactive (commented-out alternative)

      acars2pos = "ghcr.io/fredclausen/docker-acars2pos:latest-build-10@sha256:88f0576e859a53f600e03d718d1cb31717a299ca8265c56c363d0ec5725a50a0";

      degoog = "ghcr.io/degoog-org/degoog:0.26.0@sha256:69e28fe2dc8008981b0ea8b9270f6b5b482d107b8a3dfa71d8acdac37f4b77c0";

      syncclipboard = "jericx/syncclipboard-server:v3.3.5@sha256:7d7a94958c3f351aa46f4470f3cfa4350617fcc6c162c80bc70ad36299ecf12c";
    };
    description = "Every container image this fleet runs, keyed by logical name. See the module header for why every image is here, not just the ones shared across hosts.";
  };
}
