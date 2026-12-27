{
  config,
  inputs,
  pkgs,
  ...
}:
let
  # This instance is created here rather than by flake/lib/mk-system.nix, so
  # it starts with no overlays and no nixpkgs config at all. Without the
  # overlays it misses the package fixes in overlays/default.nix, where this
  # repo carries its workarounds for broken nixpkgs builds: a fix that
  # unbreaks `pkgs.foo` for every other host would silently not apply to the
  # unstable packages taken here, and the host would fail to build on the
  # unfixed derivation (that is how open-webui broke on the
  # otel-contrib-5118-sqlalchemy-2-1 fix).
  #
  # Both are taken from `pkgs` rather than restated, so this instance
  # differs from it in the tree it comes from and in nothing else, and a new
  # entry in mk-system.nix's overlay list cannot leave it behind. That also
  # means open-webui's unfree allowance arrives through the same
  # `nixpkgsUnfree.allowed` entry that features/ai/lammacpp/default.nix
  # contributes for `pkgs`, instead of a second predicate restated here.
  #
  # From `pkgs`, not `config.nixpkgs.*`: the option records what the module
  # system was asked to build, while `pkgs.overlays` is what the package set
  # in use was actually built with, and the two diverge when a set is handed
  # in from outside the module system.
  # scripts/check-nixpkgs-instances.sh enforces that shape for every
  # package-set instance under hosts/ and modules/.
  unstablePkgs = import inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays config;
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
  # entry is needed here -- and since the `unstablePkgs` instance in the `let`
  # above now inherits this host's `nixpkgs.config`, that one entry covers the
  # unstable open-webui too.

  # ollama-rocm, not plain ollama: this box is a Strix Halo APU, so the plain
  # (CPU) build left the Radeon 8060S idle and every token came off the CPU.
  # The iGPU is a first-class ROCm target here -- the kernel exposes it as
  # gfx1151 (gfx_target_version 110501) and nixpkgs' rocmPackages.clr lists
  # that target -- and ollama reports 62.5 GiB of usable unified memory
  # against it, versus the 0 B of VRAM the CPU build reported. Measured on a
  # 6742-token prompt: prefill 284 -> 1712 tok/s, generation 48 -> 99 tok/s.
  #
  # The 0 B also silently capped the context window, because ollama sizes its
  # default context from reported accelerator memory; see ai.local-llm.
  ai = {
    local-llm = {
      enable = true;
      ollamaPackage = unstablePkgs.ollama-rocm;
      openwebPackage = unstablePkgs.open-webui;
      host = "0.0.0.0";

      # Search goes to corehub's degoog rather than out to a search API.
      # degoog already aggregates Bing, DuckDuckGo, Wikipedia and the
      # Internet Archive from corehub, and emits a SearXNG-shaped payload
      # when asked for `format=json` -- `results[]` carrying url, title,
      # content and score, which is exactly what Open WebUI's SearXNG client
      # reads and sorts on. So this needs no adapter between the two.
      #
      # Over TLS, by the name on corehub's certificate. The queries carry
      # whatever the chat was about, and the snippets come back into the
      # model's context, so a plaintext hop lets anything on the LAN read
      # the one and rewrite the other. corehub already terminates TLS for
      # this exact service (the `search` vhost in its configuration.nix,
      # on the *.int.fredsystems.org ACME certificate), so this costs a
      # hostname.
      #
      # It does NOT cost the property the literal address was chosen for:
      # the networking.hosts entry below answers the name locally, so
      # reaching corehub still does not mean asking corehub's own AdGuard
      # how to get to corehub.
      webSearch = {
        enable = true;
        queryUrl = "https://search.int.fredsystems.org/api/search?q=<query>";
      };

      # Benchmarked on this host, generation throughput as the median of
      # three 256-token passes, each model resident and measured alone:
      #
      #   gemma4:latest  91.6 tok/s    6.6 GB   131072 ctx
      #   qwen3.6:latest 90.7 tok/s     22 GB   262144 ctx
      #   qwen4:latest   53.5 tok/s     36 GB  1048576 ctx
      #   gemma4:12b     49.3 tok/s    8.0 GB   262144 ctx
      #   qwen3.8:latest 25.2 tok/s     17 GB   262144 ctx
      #
      # qwen3.8 is two releases newer than qwen3.6 and the slowest model
      # measured, because it is dense where the qwen3.6/qwen4 pair are MoE
      # with ~3B active parameters. This box reads weights over unified
      # memory at roughly 256 GB/s, so a dense 27B at Q4 is bandwidth-bound
      # near 256/17 ~= 15 tok/s. Newness is not an upgrade here, which is
      # why nothing auto-adopts a new model family.
      #
      # qwen4 earns its 41% speed cost as the long-context option: it is the
      # only model here trained past 262144, and verified to serve its full
      # 1048576 window on this host (28.2 GiB of KV cache, all 42 layers on
      # the GPU). It is also 36 GB, so this is the only host that can hold
      # it -- maranello's 24 GiB card cannot, which is why that host's list
      # stays at the two fast models.
      models = [
        "qwen3.6:latest"
        "gemma4:latest"
        "qwen4:latest"
      ];
    };
  };

  media.jellyfin = {
    enable = true;
  };

  networking.hostName = "fredhub";

  # Resolve corehub's search vhost without using DNS. int.fredsystems.org is
  # split-horizon -- it answers only from corehub's AdGuard, reached through
  # the router -- so looking the name up is asking corehub for the way to
  # corehub. Every other path to corehub in this fleet uses the literal
  # address for that reason (flake/hosts/servers.nix's note on targetHost,
  # modules/monitoring/agent/alloy.nix's Loki and Prometheus endpoints).
  #
  # Local-llm's web search is the one caller that cannot use the address:
  # TLS verifies the certificate against the name. This entry gives it the
  # name and keeps the independence, and is the only reason it exists --
  # anything else here should keep using the address directly.
  networking.hosts."192.168.31.20" = [ "search.int.fredsystems.org" ];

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
