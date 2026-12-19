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
      xng = "ghcr.io/sdr-enthusiasts/docker-xng:latest-build-40@sha256:d105730fbfe43ce788c78786e27ac78cfd0bc93f63532e92a5ab076365d0c01d";

      # fredvps host
      fredSite = "ghcr.io/fredsystems/fred-site:latest-build-8@sha256:53659b897364c139dc504e6824ae999febdfe96616fbf306b8681a493510ed81";

      # fredvps: zabnatca.org. The WordPress tag sets PHP and Apache only:
      # WordPress core updates itself in the data volume (major auto-updates
      # are on), so the tag says nothing about the WordPress version running.
      zabnatcaWordpress = "wordpress:7.2.0@sha256:8d801e7fb2d029f6c8c98c64e342bd20aff3e35eb0f7a6bb9b7cb303d126bfa4";

      # Held on the 9.7 LTS line by a Renovate rule; see .github/renovate.json5.
      zabnatcaMysql = "mysql:9.7.4.1@sha256:2649e23cc0ddb47550b1d4159662390e43a2326a190ae40365479ef94bded9c0";

      # fredvps: the static replacement for zabnatca.org, on a test subdomain.
      # Only `latest` is published, so Renovate follows its digest.
      zabnatcaSite = "ghcr.io/fredsystems/zabnatca-site:latest@sha256:309e160dbca7580ca5110bd51fa4a5ce9c8d9352b9e2e13be59e74119ed03d14";

      # fredvps: freminal.com. Only `latest` is published, so Renovate follows
      # its digest; every data sync from freminal produces a new image.
      freminalSite = "ghcr.io/fredsystems/freminal-website:latest@sha256:bf1157f0d330133b7aec5b262755fcd935c75863ff8d6b64f5fe59a9e8b7b7d6";

      sdreImageApi = "ghcr.io/sdr-enthusiasts/sdre-image-api:latest-build-8@sha256:cc479c2c4e0c66925c62be1ae1151acac27c7265776ef010a54423ceb1556d4a";

      tar1090 = "ghcr.io/sdr-enthusiasts/docker-tar1090:telegraf-build-1521@sha256:8a84eaa635a6d1ba2a8579554a6ca492bd762f41f43f549347042dd69374a5e3";

      # Shared verbatim: adsbhub + fredvps.
      acarsRouter = "ghcr.io/sdr-enthusiasts/acars_router:latest-build-606@sha256:2b520acfa8026c6a745623619d5237acab9442515f8e25e4edd293bbaeb14734";

      acarshub = "ghcr.io/sdr-enthusiasts/docker-acarshub:latest-build-1536@sha256:555b36dd1b21154e55c3b658854f01d10b81c33058e6d6c94bd86b15fa06cb2f";

      # hfdlhub1 host
      dumphfdl = "ghcr.io/sdr-enthusiasts/docker-dumphfdl:latest-build-218@sha256:6e8b2131423a953aee7f52e65aca380960bcbc2d31322b5b345f912d4b30129b";

      # hfdlhub2 host
      hfdlobserver = "ghcr.io/sdr-enthusiasts/docker-hfdlobserver:latest-build-46@sha256:21c6bcf7c4cf6deeb9df7e94b3adc8d3876a358a82c5c0918a4b7292214d113a";

      # adsbhub host
      airspyAdsb = "ghcr.io/sdr-enthusiasts/airspy_adsb:latest-build-333@sha256:1e53a58abbe072b6c6c3d6ad4b6a195926fb20818445bc0f67905adda2674085";

      adsbUltrafeeder = "ghcr.io/sdr-enthusiasts/docker-adsb-ultrafeeder:telegraf-build-1005@sha256:7bec0be58b0fbdad2f54dce44186803164258d402f5693137aa66ab9951d6ff7";

      dump978 = "ghcr.io/sdr-enthusiasts/docker-dump978:telegraf-build-820@sha256:99e8bc5f4b1258b7383cc4e06d5513519a6527439eda7c966445edde1d7a5abb";

      adsbhub = "ghcr.io/sdr-enthusiasts/docker-adsbhub:latest-build-548@sha256:f00c3e9c58ba16ef1667ea3e7699c0443b2619699c9d1eab8b1d8c643d044b28";

      flightradar24 = "ghcr.io/sdr-enthusiasts/docker-flightradar24:latest-build-877@sha256:ea7740a73b80f8c0732e273b845d9263dad1edb796beb919b8b7c6ee486255c6";

      piaware = "ghcr.io/sdr-enthusiasts/docker-piaware:latest-build-684@sha256:3d14a1b29c262738f2483969cefcdb7316949a49be5f2baa11ac96af1ce75c83";

      planefinder = "ghcr.io/sdr-enthusiasts/docker-planefinder:latest-build-560@sha256:dcc296c7c588c3c2bd1ab214f0bd4ad35a0a514f0c4531cdbf279a9ae94cf212";

      planewatch = "ghcr.io/plane-watch/docker-plane-watch:v0.0.11@sha256:514dfc6ccf216b5b042b3573a818edec1191fbf148bbc3c722489d27b2ef0da6";

      radarvirtuel = "ghcr.io/sdr-enthusiasts/docker-radarvirtuel:latest-build-826@sha256:f881cb8712b2b410a2f9dd651059ec07f49a10c608b9398ba6c106a5b3bfb9e4";

      airnavradar = "ghcr.io/sdr-enthusiasts/docker-airnavradar:latest-build-907@sha256:771f9fbd6a4434e1ab5905ad22ac75b800b78edc208cc7320d1026e6163dbb03";

      openskyNetwork = "ghcr.io/sdr-enthusiasts/docker-opensky-network:latest-build-863@sha256:560f3b5eebd86cea56c0a411951b92a8ad4ed6cc89cf4b6e53b3df58f557358d";

      sdrmap = "ghcr.io/sdr-enthusiasts/docker-sdrmap:latest-build-122@sha256:469d256001c88a66ba28513365fb76a284a5b64ed1635530b8e84aeb1a39e26b";

      acarshubV4 = "ghcr.io/sdr-enthusiasts/docker-acarshub:v4-latest-build-81@sha256:3fb93fb4f0f122b7f22c5f125bf531b8b88c2655f07f3747b13fd9845067f5e8";

      acars2posAlt = "ghcr.io/rpatel3001/docker-acars2pos:latest-build-32@sha256:79eef9eaaa123f79a350e466452d577e71a6f11cedebad59ff91ebf97a6b6ea8"; # inactive (commented-out alternative)

      acars2pos = "ghcr.io/fredclausen/docker-acars2pos:latest-build-11@sha256:7740e030b72012e2b3a16f74847a341eb4281932adbe03a64b761ace588dfb42";

      degoog = "ghcr.io/degoog-org/degoog:1.3.0@sha256:1193ce6158f8ae6f83051af7cdd016dd2d2c4e26f82d8444b25e1ce7f4eb45a0";

      syncclipboard = "jericx/syncclipboard-server:v3.3.5@sha256:7d7a94958c3f351aa46f4470f3cfa4350617fcc6c162c80bc70ad36299ecf12c";
    };
    description = "Every container image this fleet runs, keyed by logical name. See the module header for why every image is here, not just the ones shared across hosts.";
  };
}
