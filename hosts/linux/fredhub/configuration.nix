{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  system = config.nixpkgs.hostPlatform.system;
  unstablePkgs = import inputs.nixpkgs {
    inherit system;
    # This instance is created here rather than by flake/lib/mk-system.nix, so
    # it starts with no overlays at all -- including the package fixes in
    # overlays/default.nix, which is where this repo carries workarounds for
    # broken nixpkgs builds. Without it, a fix that unbreaks `pkgs.foo` for
    # every other host silently does not apply to the unstable packages taken
    # here, and the host fails to build on the unfixed derivation (that is how
    # open-webui broke on the otel-contrib-5118-sqlalchemy-2-1 fix). The other
    # overlays mk-system.nix adds are inputs' own, not fixes, so only this one
    # is needed.
    overlays = [ (import ../../../overlays/default.nix) ];
    config.allowUnfreePredicate =
      pkg:
      builtins.elem (lib.getName pkg) [
        "open-webui"
      ];
  };
in
{
  imports = [
    ./hardware-configuration.nix
    ../../../profiles/adsb-hub.nix
    ../../../modules/services/attic/attic_server.nix
    ./nginx.nix
  ];

  # open-webui's nixpkgsUnfree.allowed entry is contributed by
  # features/ai/lammacpp/default.nix itself (mkIf ai.local-llm.enable), so no
  # entry is needed here. The near-identical predicate in the `let` above is
  # NOT a duplicate of that: this one configures a separate
  # `import nixpkgs { }` instance for unstable packages, which the NixOS
  # module system never reaches.

  ai = {
    local-llm = {
      enable = true;
      ollamaPackage = unstablePkgs.ollama;
      openwebPackage = unstablePkgs.open-webui;
      host = "0.0.0.0";
      models = [
        "qwen3.6:latest"
        "gemma4:latest"
      ];
    };
  };

  media.jellyfin = {
    enable = true;
  };

  networking.hostName = "fredhub";

  sops.secrets."github-token".sopsFile = ../../../modules/secrets/github/runner.yaml;

  ci.githubRunners = {
    enable = true;
    repo = "FredSystems/nixos";
    defaultTokenFile = config.sops.secrets."github-token".path;
    # Auto-generates runner-1 through runner-8.
    #
    # fredhub is the only Linux runner host, and ci-linux.yaml's matrix can
    # fan out to 9 hosts, so 4 was the throughput ceiling for a full-fleet
    # rebuild. The box is 32 cores / 125 GiB with ~120 GiB genuinely
    # available; an idle runner costs ~65 MiB, so the runners themselves are
    # free. See the max-jobs note below before raising this further.
    runnerCount = 8;
  };

  # Self-hosted runner for fredsystems/freminal's nightly fuzzing
  # (.github/workflows/fuzz-nightly.yml in that repo, label `freminal-fuzz`).
  #
  # Defined directly, not through `ci.githubRunners`: that wrapper can express
  # neither labels nor serviceOverrides, and its stale-registration cleanup is
  # hard-wired to `ci.githubRunners.repo` (this repo). `replace = true` covers
  # re-registration instead.
  #
  # Non-ephemeral on purpose: the work dir (cargo's target/ and fuzz/target/)
  # then survives between nightly jobs and spares a cold build. The fuzz
  # corpus does NOT live here -- the job pulls it from and pushes it back to
  # the private fredsystems/freminal-fuzz-corpus repo -- so a wiped work dir or
  # a rebuilt host only costs one cold build.
  #
  # Only maintainer-triggered code reaches it: the freminal workflow runs on
  # schedule / workflow_dispatch only, never pull_request (public repo).
  #
  # Scheduling: github-ci-exporter's scheduler dispatches the job at 01:00
  # UTC (freminal-fuzz-nightly in modules/monitoring/master/
  # github-ci-exporter.nix), and the workflow makes it finish by 08:00 UTC.
  # It overlaps this fleet's CI freely: the unit runs at the lowest CPU and
  # I/O priority, so the ci-linux builds (runner-1..8 above) win the CPU. The
  # 08:00 end only keeps MemoryMax below out of the afternoon CI peak. The
  # measured load is in the workflow's SCHEDULING comment.
  services.github-runners.freminal-fuzz = {
    enable = true;
    name = "nixos-fredhub-freminal-fuzz";
    url = "https://github.com/fredsystems/freminal";
    # Same PAT as the fleet runners; it must be allowed to manage self-hosted
    # runners on fredsystems/freminal.
    tokenFile = config.sops.secrets."github-token".path;
    extraLabels = [ "freminal-fuzz" ];
    replace = true;
    ephemeral = false;
    # Tools the workflow's own shell steps use: `gh` / `jq` for the findings
    # tracking issue, `hostname` for the corpus commit message. The runner's
    # PATH is otherwise bash, coreutils, git, gnutar, gzip and nix from the
    # runner module, plus findutils, gnugrep, gnused and systemd from systemd's
    # default unit PATH. gawk, findutils, gnugrep and gnused are listed anyway
    # so the workflow does not depend on that systemd default.
    extraPackages = with pkgs; [
      gawk
      findutils
      gh
      gnugrep
      gnused
      hostname
      jq
    ];
    serviceOverrides = {
      Nice = 19;
      CPUWeight = 10;
      IOSchedulingClass = "idle";
      # Each fuzz target runs up to 8 libFuzzer workers capped at 2 GiB RSS
      # each; leave headroom for cargo builds without letting a runaway job
      # take the whole box.
      MemoryMax = "40G";
    };
  };
}
