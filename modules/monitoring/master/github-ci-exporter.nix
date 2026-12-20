# modules/monitoring/master/github-ci-exporter.nix
#
# GitHub CI visibility: open issues, open pull requests, and Actions state
# for every repository owned by sdr-enthusiasts, fredsystems, fredclausen, or
# airframesio.
#
# WHY
#
# The fleet's own CI was the one system with no monitoring. Scheduled
# workflows in particular fail silently: nothing runs on a cadence to notice
# that a weekly `update-flakes` has been broken for two months, and GitHub
# auto-disables cron triggers in a repository with no activity for 60 days,
# which stops CI without any notification at all. Both conditions were present
# in the fleet when this was first run.
#
# EXPOSURE
#
# Bound to 127.0.0.1. The exporter holds a GitHub token, so it is not
# reachable off-host; Prometheus scrapes it over loopback. No `openFirewall`,
# and deliberately no nginx vhost of its own -- unlike Karma there is no UI
# here a human needs to click.
#
# One exception, and it is narrow: hosts/linux/corehub/configuration.nix
# publishes `/repos.json` through the landing page's vhost with an
# *exact-match* nginx location, for that page's repository jump box. That
# document is a list of repository names and descriptions, all of them public.
# `/metrics` is not reachable through it -- an exact-match location proxies
# one path and nothing else -- and the token never leaves this host either
# way. Widening that to a prefix match, or giving the exporter a vhost of its
# own, would publish the full CI picture to anything on the LAN and is the
# thing to not do.
#
# TOKEN
#
# `github_pat_public_ro` is a classic PAT scoped to `public_repo` only. That
# is the narrowest classic scope covering issues, pull requests, and Actions
# across all three owners with one credential. It is separate from
# `github_pat` (used for nix.conf access-tokens on every host) so that
# rotating one does not disturb the other.
#
# `public_repo` does grant write on public repositories -- classic scopes have
# no read-only variant. Only a per-owner fine-grained token would be truly
# read-only, and that would require one token per owner. The exporter itself
# issues no writes.
#
# The scope also decides what is monitored: private repositories are invisible
# to it, so the personal account contributes only its public repositories.
# Widening to `repo` would grant write on every private repository in all
# three owners, which is not worth CI visibility on scratch work.
#
# The secret is delivered via systemd `LoadCredential` rather than a sops
# owner/mode, because the unit runs `DynamicUser = true` and so has no stable
# uid to chown to. Same reasoning as the Alertmanager credentials in
# prometheus.nix.
#
# The `LoadCredential` wiring itself lives in the exporter's own NixOS module
# (imported below), not here: this file only supplies `tokenFile`, which that
# module turns into `LoadCredential=token:<path>` and a `GHCI_TOKEN_FILE`
# pointing at `/run/credentials/github-ci-exporter.service/token`. Nothing
# needs to be added here, and the root-owned sops path is read by systemd
# before the service drops privileges.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
{
  imports = [ inputs.github-ci-exporter.nixosModules.default ];

  sops.secrets =
    lib.mapAttrs (_: secret: secret // { sopsFile = ../../secrets/github/ci-exporter.yaml; })
      {
        github_pat_public_ro = {
          restartUnits = [ "github-ci-exporter.service" ];
        };
        # Dispatch tokens for the workflow scheduler below: one fine-grained PAT
        # per owner, because a fine-grained token is scoped to a single owner and
        # is the only kind that can be limited to Actions write without granting
        # `repo`. Each: resource owner = the org, all repositories (zabnatca-site
        # is private), Actions read/write, Contents read, Pull requests read,
        # Metadata read. Kept apart from `github_pat_public_ro` so the collector's
        # credential stays read-only and rotating one never touches the other.
        github_dispatch_fredsystems = {
          restartUnits = [ "github-ci-exporter.service" ];
        };
        github_dispatch_sdr_enthusiasts = {
          restartUnits = [ "github-ci-exporter.service" ];
        };
      };

  services.github-ci-exporter = {
    enable = true;
    package = inputs.github-ci-exporter.packages.${pkgs.stdenv.hostPlatform.system}.github-ci-exporter;

    # Owners, not strictly organisations: `fredclausen` is a personal account.
    # The exporter resolves both through GraphQL's `RepositoryOwner`
    # interface, so a user and an org are interchangeable here. The option
    # keeps the name `orgs` because it is also the `org` metric label, which
    # every dashboard panel and alert rule selects on.
    #
    # Only the *public* repositories of the personal account are visible,
    # because `github_pat_public_ro` is scoped to `public_repo` (see below).
    # That is deliberate: monitoring the private ones would mean a token with
    # write access to them, which is a bad trade for CI visibility on
    # scratch repositories.
    #
    # `airframesio` was added for the corehub landing page's repository jump
    # box, which is served from this exporter's `/repos.json` (see the
    # `= /repos.json` location in hosts/linux/corehub/configuration.nix). There
    # is no index-only owner list: `orgs` drives both discovery and
    # monitoring, so adding an owner here to make its repositories findable
    # also puts its CI under the alert rules in
    # alert-rules/github-alerts.yaml. That was accepted deliberately rather
    # than worked around -- airframesio's CI is worth watching on its own
    # merits. Expect an initial burst of GitHubCIFailingDefaultBranch and
    # GitHubScheduledWorkflowStale for anything already red or dormant there;
    # curate it with `denylist`/`ignorePulls` rather than by removing the
    # owner, which would also empty it out of the jump box.
    orgs = [
      "sdr-enthusiasts"
      "fredsystems"
      "fredclausen"
      "airframesio"
    ];

    listen = "127.0.0.1:9418";

    # A full sweep costs ~5 of the 5000/hour core budget once the ETag cache
    # is warm, so the interval is set by how quickly a broken build should
    # appear rather than by rate limits. Five minutes is well inside the 15m
    # `for:` clause on GitHubCIFailingDefaultBranch.
    interval = "5m";

    # Flake input tracking (agent-docs/plans/PLAN_03_FLAKE_INPUT_TRACKING.md):
    # per-input upstream heads, update PRs, outdated-since and impact for
    # this repo's flake.lock, plus NixOS channel status from
    # prometheus.nixos.org. Runs on its own hourly flakeInterval (the module
    # default), so the public APIs see one lookup an hour, not one every
    # 5-minute cycle.
    flakeRepos = [ "fredsystems/nixos" ];

    # Archived repositories and repositories with no workflow files are
    # dropped automatically; the denylist is only for anything that survives
    # those filters and still is not worth watching.
    denylist = [
      "airframesio/acars-decoder-typescript"
      "airframesio/coverage"
      "airframesio/flightboard"
      "airframesio/xng"
      "airframesio/data"
      "airframesio/data-archiver"
      "airframesio/acars-decoder"
      "airframesio/airwaves-flasher"
      "airframesio/airwaves-os"
      "airframesio/install.airframes.sh"
      "airframesio/assets"
    ];

    # Individual pull requests that are stuck and are not ours to unstick.
    #
    # docker-vesselalert#32 is open against a repository we do not own. It
    # conflicts with the base branch, the maintainer has shown no interest in
    # it, and it is not ours to close or convert to a draft -- the two actions
    # that would otherwise clear the alert. Left alone it fires
    # GitHubPullRequestChecksFailing indefinitely, which is the shape of alert
    # that teaches the operator to ignore the whole class.
    #
    # This suppresses only the per-PR series, so the repository's CI and every
    # other pull request on it stay monitored. Using `denylist` instead would
    # blind the exporter to all of it.
    #
    # The list lives in a JSON file so scripts/check-ignore-pulls.sh can read
    # it without evaluating a host. check-ignore-pulls.yaml runs that daily
    # and opens a pull request removing any entry whose pull request has
    # merged, closed or cannot be found, so an entry does not linger forever.
    ignorePulls = lib.importJSON ./github-ci-ignore-pulls.json;

    tokenFile = config.sops.secrets.github_pat_public_ro.path;

    # WORKFLOW SCHEDULER
    #
    # GitHub's `schedule:` trigger is best-effort and routinely hours late or
    # silent -- on 2026-12-02 daily jobs ran 16-22h late and flake-input-watch
    # (hourly) went 12h without a run. The exporter fires these workflows
    # itself through workflow_dispatch instead. See the exporter README's
    # "Workflow scheduler" for catch-up, retry, and spreading behaviour.
    #
    # CADENCE
    #
    # Flake updates are weekly: pre-commit-checks on Friday, everything else
    # on Sunday 05:00 UTC. The one monthly job is nixos' manual input set
    # (nixpkgs-kernel), held back because a server kernel bump means a
    # planned reboot.
    #
    # ORDERING
    #
    # `after` waits for the upstream run to finish AND its update-* PRs to
    # merge, so a downstream flake update locks the upstream's new commit in
    # the same cycle rather than a week later. Jobs due in the same tick are
    # ordered within it:
    #
    #   pre-commit-checks -> everything (every repo's `precommit` input)
    #   npm-chck          -> fred-dev-tools, fred-site, zabnatca-site,
    #                        docker-acarshub, sdre-image-api
    #   nixos update-flakes -> track-upstream-fixes
    #
    # RENOVATE
    #
    # Renovate runs in every repository except nixos during 00:00-00:59 UTC on
    # the 1st. With weekly updates the sweep always finds locks at most a week
    # old. common-github-workflows matters most: 103 workflow references
    # across sdr-enthusiasts pin `sdre.yml@<sha> # main`, and Renovate bumps
    # that pin to whatever main is when it runs.
    #
    # No code-scanning or check_*_version workflows: those stay on GitHub's
    # own schedule.
    #
    # SCHEDULE BLOCKS
    #
    # A workflow listed here must not also have a `schedule:` trigger: no job
    # sets adopt_scheduled_runs, so GitHub's own run would be a second run of
    # the same occurrence rather than standing in for the dispatch. None of
    # the workflows below has one; GitHubScheduleStillPresent fires on any
    # that does.
    #
    # Setting mode = "dry-run" stops all dispatching without losing state; the
    # workflows then run only when dispatched by hand until it is set back.
    scheduler =
      let
        updateFlakes =
          name: repos: cron: extra:
          {
            inherit name repos cron;
            workflow = "update-flakes.yaml";
          }
          // extra;
        nixosJob = name: workflow: cron: {
          inherit name workflow cron;
          repos = [ "fredsystems/nixos" ];
        };
        freminalJob = name: workflow: cron: {
          inherit name workflow cron;
          repos = [ "fredsystems/freminal" ];
        };
        acarshubJob = name: workflow: cron: {
          inherit name workflow cron;
          repos = [ "sdr-enthusiasts/docker-acarshub" ];
        };
        # The weekly fleet-wide flake run.
        sunday = "0 5 * * 0";
      in
      {
        mode = "live";
        tokenFiles = {
          fredsystems = config.sops.secrets.github_dispatch_fredsystems.path;
          sdr-enthusiasts = config.sops.secrets.github_dispatch_sdr_enthusiasts.path;
        };

        jobs = [
          # --- Flake updates: the roots -------------------------------------

          # Friday, ahead of Sunday's fleet-wide run.
          (updateFlakes "pre-commit-checks-weekly" [ "fredsystems/pre-commit-checks" ] "0 6 * * 5" { })
          (updateFlakes "npm-chck" [ "fredsystems/npm-chck" ] sunday {
            after = [ "pre-commit-checks-weekly" ];
          })
          (updateFlakes "common-github-workflows" [ "sdr-enthusiasts/common-github-workflows" ] sunday {
            after = [ "pre-commit-checks-weekly" ];
          })

          # --- Flake updates: Sunday ----------------------------------------

          # Every fredsystems repository with update-flakes.yaml that no other
          # job names explicitly (nixos, zabbid, fred-dev-tools,
          # pre-commit-checks and npm-chck all do), so a new *public* flake
          # repository joins the weekly run without an edit here.
          #
          # Private repositories must be listed explicitly. `owner/*` expands
          # from the collector's repository discovery, which runs on
          # github_pat_public_ro and so never sees a private repository; an
          # explicit entry is validated with the dispatch token, which does.
          # zabnatca-site and oxide1090 are the private flake repositories today.
          (updateFlakes "fredsystems-weekly"
            [
              "fredsystems/*"
              "fredsystems/zabnatca-site"
              "fredsystems/oxide1090"
            ]
            sunday
            {
              after = [
                "pre-commit-checks-weekly"
                "npm-chck"
              ];
            }
          )
          (updateFlakes "docker-acarshub" [ "sdr-enthusiasts/docker-acarshub" ] sunday {
            after = [
              "pre-commit-checks-weekly"
              "npm-chck"
            ];
          })
          # Every other sdr-enthusiasts repository with update-flakes.yaml.
          # After npm-chck too, for sdre-image-api's `npm-chck` input.
          (updateFlakes "sdr-enthusiasts-weekly" [ "sdr-enthusiasts/*" ] sunday {
            after = [
              "pre-commit-checks-weekly"
              "npm-chck"
            ];
          })

          # --- Flake updates: twice daily -----------------------------------

          (updateFlakes "zabbid" [ "fredsystems/zabbid" ] "0 */12 * * *" {
            after = [ "pre-commit-checks-weekly" ];
          })
          (updateFlakes "fred-dev-tools" [ "fredsystems/fred-dev-tools" ] "0 */12 * * *" {
            after = [
              "pre-commit-checks-weekly"
              "npm-chck"
            ];
          })

          # nixos branches on its inputs, not on which cron fired: `auto` is
          # the weekly auto-merge set, `manual` the reviewed monthly set
          # (nixpkgs-kernel). Manual inputs are not Renovate-related, so the
          # 1st stays.
          (updateFlakes "nixos-update-flakes-auto" [ "fredsystems/nixos" ] sunday {
            inputs.target = "auto";
            after = [ "pre-commit-checks-weekly" ];
          })
          (updateFlakes "nixos-update-flakes-manual" [ "fredsystems/nixos" ] "0 6 1 * *" {
            inputs.target = "manual";
          })

          # --- nixos: everything else on a timer ----------------------------

          # After the weekly flake update has merged, not merely an hour
          # after it started, so a release that just landed is reflected.
          (
            (nixosJob "nixos-track-upstream-fixes" "track-upstream-fixes.yaml" "0 6 * * 0")
            // {
              after = [ "nixos-update-flakes-auto" ];
            }
          )
          # Same reason: the Ventoy track follows nixpkgs' ventoy.
          (
            (nixosJob "nixos-track-ventoy-stick" "track-ventoy-stick.yaml" "0 6 * * 0")
            // {
              after = [ "nixos-update-flakes-auto" ];
            }
          )
          (nixosJob "nixos-flake-input-watch" "flake-input-watch.yaml" "17 * * * *")
          (nixosJob "nixos-fleet-manifest" "fleet-manifest.yaml" "17 */6 * * *")
          (nixosJob "nixos-cache-flake-inputs" "cache-flake-inputs.yaml" "45 4 * * *")
          (nixosJob "nixos-cve-scan" "cve-scan.yaml" "0 7 * * 1")
          # Opens a PR dropping `ignorePulls` entries that are no longer open.
          (nixosJob "nixos-check-ignore-pulls" "check-ignore-pulls.yaml" "10 5 * * *")
          (nixosJob "nixos-update-apple-fonts" "update-apple-fonts.yaml" "15 5 * * 1")
          # Weekly: daloRADIUS releases a few times a year, and its PRs are
          # reviewed by hand (migrations), so a daily check buys nothing.
          (nixosJob "nixos-update-daloradius" "update-daloradius.yaml" "25 5 * * 1")
          (nixosJob "nixos-update-g5a" "update-g5a.yaml" "35 4 * * *")
          (nixosJob "nixos-update-ha-components" "update-ha-components.yaml" "50 4 * * *")
          (nixosJob "nixos-update-multiviewer" "update-multiviewer.yaml" "50 4 * * *")
          (nixosJob "nixos-update-syncclipboard" "update-syncclipboard.yaml" "40 4 * * *")
          (nixosJob "nixos-update-tmog" "update-tmog.yaml" "55 4 * * *")

          # --- freminal -----------------------------------------------------

          # The only freminal job on a self-hosted runner (fredhub, shared
          # with nixos' CI, at the lowest CPU and I/O priority). `window =
          # "nightly"` makes the workflow finish by 08:00 UTC, scaling down
          # or skipping a late dispatch, which keeps its memory (up to
          # 40 GiB) out of the afternoon CI peak. Measured load on fredhub is
          # in the workflow's SCHEDULING comment. A manual dispatch defaults
          # to `none` and is not limited.
          (
            (freminalJob "freminal-fuzz-nightly" "fuzz-nightly.yml" "0 1 * * *")
            // {
              inputs.window = "nightly";
            }
          )
          (freminalJob "freminal-nightly" "nightly.yml" "0 6 * * *")
          (freminalJob "freminal-security-audit" "security-audit.yml" "30 7 * * *")
          # An hour apart, so the two noise-sensitive jobs do not contend for
          # GitHub's hosted runners.
          (freminalJob "freminal-bench" "bench.yml" "0 6 * * 1")
          (freminalJob "freminal-gl-pixel" "gl-pixel.yml" "0 7 * * 1")
          # Live clipboard test on headless sway (llvmpipe), also noise- and
          # runner-sensitive, so an hour after gl-pixel.
          (freminalJob "freminal-wayland-test" "wayland-test.yml" "0 8 * * 1")
          # A few HTTP fetches; the time is its old `schedule:` trigger's.
          (freminalJob "freminal-unicode-version-watch" "unicode-version-watch.yaml" "17 6 * * 1")

          # --- Rust security audits -----------------------------------------

          # The same cargo-deny advisory check as freminal-security-audit, at
          # the same time.
          {
            name = "oxide1090-security-audit";
            repos = [ "fredsystems/oxide1090" ];
            workflow = "security-audit.yml";
            cron = "30 7 * * *";
          }
          {
            name = "cubeccino-security-audit";
            repos = [ "fredsystems/cubeccino" ];
            workflow = "security-audit.yml";
            cron = "30 7 * * *";
          }

          # --- docker-acarshub data updaters --------------------------------

          # Each opens a PR when its upstream data has changed. The times are
          # the ones their old `schedule:` triggers had; the most that runs at
          # once is two, at 03:00 on Mondays.
          (acarshubJob "acarshub-update-sprites" "update-sprites.yaml" "0 2 * * *")
          (acarshubJob "acarshub-update-tracon-boundaries" "update-tracon-boundaries.yaml" "0 3 * * *")
          (acarshubJob "acarshub-update-fir-boundaries" "update-fir-boundaries.yaml" "0 4 * * *")
          (acarshubJob "acarshub-update-airframes-data" "update-airframes-data.yaml" "0 3 * * 1")

          # --- airframes-desktop-flake --------------------------------------

          # Normally fired by airframesio/assets' release pipeline through
          # repository_dispatch; this is the fallback for a missed dispatch.
          # A run with no new release changes nothing and opens no PR.
          {
            name = "airframes-desktop-update";
            repos = [ "fredsystems/airframes-desktop-flake" ];
            workflow = "update.yaml";
            cron = "25 */6 * * *";
          }
        ];
      };
  };
}
