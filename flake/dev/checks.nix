# Flake checks, run per supported system.
#
# Usage:
#   nix flake check
#   nix build .#checks.x86_64-linux.pre-commit-check
#   nix build .#checks.x86_64-linux.prometheus-alert-rules
{
  inputs,
  self,
  forAllSystems,
  ...
}:
{
  checks = forAllSystems (
    system:
    let
      pkgs = import inputs.nixpkgs { inherit system; };
      inherit (pkgs) lib;

      # sops files: any reformatting breaks their MAC. All of them sit one
      # directory below modules/secrets/, so .sops.yaml itself is still
      # linted.
      excludes = [
        "^modules/secrets/.+/[^/]+\\.yaml$"
        "tsconfig.json"
      ];

      # Validates the Prometheus alerting rules: `check rules` for syntax and
      # templates, `test rules` for behaviour.
      #
      # Shared by the standalone flake check and the pre-commit hook below so
      # the two can never diverge.
      #
      # Both halves matter. `check rules` catches malformed YAML and bad label
      # templates. `test rules` is the only thing that catches a rule which is
      # valid but wrong -- Prometheus reports a rule matching nothing as
      # health=ok, so an expression that can never be true looks identical to a
      # healthy rule with nothing to report. Five such rules accumulated here
      # before anyone noticed.
      #
      # The rules generated from .github/flake-input-policy.json are copied in
      # next to the hand-written ones, from the same Nix expression
      # prometheus.nix loads, so the tests exercise exactly what is deployed.
      alertRuleCheck = pkgs.writeShellApplication {
        name = "check-prometheus-alert-rules";
        runtimeInputs = [
          pkgs.prometheus.cli
          pkgs.coreutils
          (pkgs.python3.withPackages (ps: [ ps.pyyaml ]))
        ];
        text = ''
          rules_dir="modules/monitoring/master/alert-rules"

          if [ ! -d "$rules_dir" ]; then
            echo "error: $rules_dir not found (run from the repository root)" >&2
            exit 1
          fi

          # Every alert must say whether it is delivered while the house is on
          # Vacation (agent-docs/plans/PLAN_15_VACATION_MODE.md), so a new
          # alert is a decision, not silently muted or silently kept. The Loki
          # rules get theirs where loki-ruler.nix builds them.
          echo "==> vacation labels"
          python3 - "$rules_dir"/*.yaml <<'EOF'
          import sys, yaml
          bad = []
          for path in sys.argv[1:]:
              for group in (yaml.safe_load(open(path)) or {}).get("groups", []):
                  for rule in group.get("rules", []):
                      if "alert" in rule and (rule.get("labels") or {}).get("vacation") not in ("keep", "mute"):
                          bad.append(f"{path}: {rule['alert']}")
          if bad:
              print("These alerts need the label vacation: keep or vacation: mute:", *bad, sep="\n  ", file=sys.stderr)
              sys.exit(1)
          EOF

          # A scratch copy: the tree is read-only inside the flake check.
          work="$(mktemp -d)"
          trap 'rm -rf "$work"' EXIT
          cp -R "$rules_dir"/. "$work"/
          chmod -R u+w "$work"
          cp ${import ../../modules/monitoring/master/flake-input-policy-rules.nix pkgs} "$work/flake-input-policy-rules.yaml"

          echo "==> promtool check rules"
          promtool check rules "$work"/*.yaml

          echo "==> promtool test rules"
          # promtool resolves rule_files relative to the test file, so the unit
          # tests must be run from their own directory.
          cd "$work/tests"
          promtool test rules ./*.yaml
        '';
      };

      # Verifies that every local script/action ci-linux.yaml and
      # ci-darwin.yaml shell out to directly is registered in the matching
      # FORCE_ALL_FILES array in scripts/impacted-hosts.sh -- see that
      # script's own header and the nixos-ci-pipeline-file-sync skill for
      # why this is a mechanical check rather than a documented habit.
      ciPipelineFilesSync = pkgs.writeShellApplication {
        name = "check-ci-pipeline-files-sync";
        text = ''
          script="scripts/check-ci-pipeline-files-sync.sh"

          if [ ! -f "$script" ]; then
            echo "error: $script not found (run from the repository root)" >&2
            exit 1
          fi

          bash "$script"
        '';
      };

      # Verifies that no two image pins in modules/data/docker-image-pins.nix
      # are on adjacent lines. Renovate opens one PR per image from the same
      # base, and git conflicts on adjacent-line edits, so without the
      # spacing the merge queue keeps ejecting bumps whose neighbour landed
      # first. See scripts/check-docker-pin-spacing.sh's header.
      dockerPinSpacingCheck = pkgs.writeShellApplication {
        name = "check-docker-pin-spacing";
        text = ''
          bash scripts/check-docker-pin-spacing.sh
        '';
      };

      # Verifies every sops-encrypted file under modules/secrets/ is
      # encrypted for exactly the recipients its creation rule in
      # modules/secrets/.sops.yaml lists, that every declared key is used by
      # a rule, and that every rule matches a file.
      #
      # Changing a rule's recipients (new host, key rotation, a secret moved
      # to another file) requires `sops updatekeys <file>` on every file it
      # matches. Nothing enforced it. Miss it and a host fails to decrypt at
      # deploy time, on real hardware, instead of at review time. No
      # decryption key is needed: sops embeds who it encrypted for in the
      # clear, so this check runs anywhere, including CI runners with none
      # of the private keys. Runs the script's hermetic tests first.
      sopsRecipientsCheck = pkgs.writeShellApplication {
        name = "check-sops-recipients";
        runtimeInputs = [
          pkgs.yq-go
          pkgs.jq
          pkgs.coreutils
          pkgs.findutils
        ];
        text = ''
          bash scripts/tests/check-sops-recipients-test.sh
          bash scripts/check-sops-recipients.sh
        '';
      };

      # Hermetic tests for scripts/check-sops-least-privilege.sh. The check
      # itself evaluates every configuration, so it is a flake check built
      # by name in lint.yaml, not a hook (a hook would make every dev-shell
      # load evaluate all of them); its tests are cheap and run as one.
      sopsLeastPrivilegeTests = pkgs.writeShellApplication {
        name = "check-sops-least-privilege-tests";
        runtimeInputs = [
          pkgs.yq-go
          pkgs.jq
          pkgs.coreutils
          pkgs.findutils
        ];
        text = ''
          bash scripts/tests/check-sops-least-privilege-test.sh
        '';
      };

      # Verifies a doc invariant that was previously in sync only by luck:
      # MODULES.md documents exactly the modules exported by `nixosModules`.
      #
      # ACTUAL_MODULES_JSON is baked in at build time from the
      # already-evaluated `self.nixosModules` rather than left for the
      # script to fetch via `nix eval` at runtime. That matters here
      # specifically because this SAME derivation is used both as the
      # pre-commit hook entry below and as the standalone
      # `checks.doc-drift` -- and git-hooks' own `run` derivation (what
      # `nix build .#checks.pre-commit-check` and CI's lint job exercise)
      # runs the WHOLE hook suite inside a
      # sandboxed Nix build with the nix-command feature disabled and no
      # daemon-socket access, so a runtime `nix eval` call from inside a
      # hook fails there unconditionally, commit-time invocation or not.
      # (See scripts/check-doc-drift.sh's header: the script itself still
      # falls back to a live `nix eval` when that env var is unset, for
      # convenience when a human runs it directly.)
      docDriftCheck = pkgs.writeShellApplication {
        name = "check-doc-drift";
        runtimeInputs = [ pkgs.jq ];
        text = ''
          export ACTUAL_MODULES_JSON=${lib.escapeShellArg (builtins.toJSON (lib.attrNames self.nixosModules))}
          bash scripts/check-doc-drift.sh
        '';
      };

      # Detects `.nix` files that are never imported anywhere and are not
      # themselves a recognised entry point (flake.nix, flake/**, a host's
      # configuration.nix/hardware-configuration.nix/home.nix, or a
      # profiles/*.nix).
      #
      # `firmware.nix` used to sit in this repo imported by nothing, while CI
      # still treated any change to it as a global rebuild trigger. It has
      # since been deleted, so this check currently has no subject on the
      # current tree -- that is fine and is the point: it is preventative,
      # not remedial. See scripts/check-module-reachability.sh's header for
      # the full design and its deliberate false-negative bias.
      moduleReachabilityCheck = pkgs.writeShellApplication {
        name = "check-module-reachability";
        text = ''
          bash scripts/check-module-reachability.sh
        '';
      };

      # Asserts that every `mkOption { ... }` call declares both a `type`
      # (so a bad value is an eval-time error, not a silent no-op) and a
      # `description` (so the option is discoverable without reading the
      # defining module). An audit found one option with no type at all and
      # roughly seventeen with no description; both classes are now fixed,
      # and this check is what keeps them from coming back. See
      # scripts/check-option-schema.sh's header for the brace-matching
      # parse strategy and its documented limitation.
      optionSchemaCheck = pkgs.writeShellApplication {
        name = "check-option-schema";
        runtimeInputs = [ pkgs.python3 ];
        text = ''
          bash scripts/check-option-schema.sh
        '';
      };

      # Rejects ES6+ syntax in the inline <script> blocks of the statically
      # served landing pages under hosts/*/html/.
      #
      # Those pages are deliberately ES5: they exist to be usable during a
      # DNS/AdGuard outage on whatever browser is to hand, and a syntax
      # error there costs the WHOLE <script> element at parse time rather
      # than just the feature that used the new construct.
      #
      # The reason this is mechanised rather than left as a comment is that
      # the other formatter in this repo actively reintroduces the problem:
      # `prettier` runs on these files and emits ES2017, so any call it
      # cannot fit in 80 columns gets split with a trailing comma in the
      # argument list. That happened while adding the repository-jump
      # script, to a line that had been written correctly by hand. See
      # scripts/check-page-scripts-es5.sh's header.
      pageScriptsEs5Check = pkgs.writeShellApplication {
        name = "check-page-scripts-es5";
        # Two parsers, deliberately. eslint pinned to `ecmaVersion: 5` is
        # the authoritative gate -- a real grammar, so it also rejects
        # generators, default parameters, destructuring and for...of, which
        # no hand-maintained blocklist would have covered. The esprima
        # token scan runs alongside it purely to name the construct, since
        # eslint reports the trailing-comma case as "Unexpected token )",
        # which blames the paren rather than the comma.
        #
        # A tokeniser either way, never a grep: `,)` occurs legitimately
        # inside string literals and comments on that page.
        runtimeInputs = [
          pkgs.eslint
          (pkgs.python3.withPackages (ps: [ ps.esprima ]))
        ];
        text = ''
          bash scripts/check-page-scripts-es5.sh "$@"
        '';
      };

      # Hermetic tests for the deploy guard shared by switch-preflight.sh and
      # colmena-apply-drifted.sh (scripts/lib/deploy-guard.sh): every
      # switch-vs-boot rule, the probe and scan scripts run against a fixture
      # /run + /proc tree, and the preflight's exit codes. A wrong answer
      # there is either a needless reboot or a frozen PID 1, so the rules are
      # tested rather than reviewed.
      deployGuardCheck = pkgs.writeShellApplication {
        name = "check-deploy-guard";
        runtimeInputs = [
          pkgs.jq
          pkgs.gawk
          pkgs.gnugrep
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/deploy-guard-test.sh
        '';
      };

      # Hermetic tests for the helpers scripts/rotate-home-ip.sh uses to
      # decide what lands in fredvps's fail2ban ignoreIP list, plus a check
      # that modules/data/home-network.nix is still in the shape the script
      # can edit. Found broken on rotation day is the worst time to find it.
      homeIpCheck = pkgs.writeShellApplication {
        name = "check-home-ip";
        runtimeInputs = [
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/home-ip-test.sh
        '';
      };

      # Hermetic tests for features/common/trash/repair-trashinfo.py, run
      # against the real autotrash: one unreadable .trashinfo makes autotrash
      # abort without deleting anything, which went unnoticed for months.
      trashRepairCheck = pkgs.writeShellApplication {
        name = "check-trash-repair";
        runtimeInputs = [
          pkgs.autotrash
          pkgs.python3
          pkgs.findutils
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/trash-repair-test.sh
        '';
      };

      # Hermetic tests for features/common/trash/prune-trash.sh, which decides
      # WHICH trash directories the daily service empties. autotrash only knows
      # about the home trash, so anything deleted on another mount (~/GitHub is
      # its own disk on maranello) was never aged out at all.
      trashPruneCheck = pkgs.writeShellApplication {
        name = "check-trash-prune";
        runtimeInputs = [
          pkgs.autotrash
          pkgs.python3
          pkgs.findutils
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/trash-prune-test.sh
        '';
      };

      # Unit tests for scripts/cve-report/, which turns the weekly scan's SBOMs
      # into the rolling "CVE report" issue: kernel CNA matching, package
      # folding, fix lookup and the week-over-week diff. Nothing else runs
      # that code until the Monday scan, so a regression would otherwise
      # surface as a wrong or broken report. -B: the source is read-only in
      # the sandbox.
      cveReportCheck = pkgs.writeShellApplication {
        name = "check-cve-report";
        runtimeInputs = [ pkgs.python3 ];
        text = ''
          python3 -I -B -m unittest discover -s scripts/cve-report/tests -t scripts/cve-report
        '';
      };

      # Hermetic tests for modules/monitoring/agent/systemd-user-units.sh, the
      # textfile collector for failed systemd user units, against fake
      # loginctl/systemctl. Output is checked with promtool, because one bad
      # sample makes node_exporter drop the whole file.
      systemdUserUnitsCheck = pkgs.writeShellApplication {
        name = "check-systemd-user-units";
        runtimeInputs = [
          pkgs.jq
          pkgs.prometheus.cli
          pkgs.gnugrep
          pkgs.findutils
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/systemd-user-units-test.sh
        '';
      };

      # Hermetic tests for scripts/nix-build-no-warnings.sh, the gate that
      # fails lint.yaml's `nix build` steps on any evaluation warning. Nix
      # exits 0 on a warning, so if this gate stops working nothing else
      # notices.
      nixBuildNoWarningsCheck = pkgs.writeShellApplication {
        name = "check-nix-build-no-warnings";
        runtimeInputs = [
          pkgs.gnugrep
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/nix-build-no-warnings-test.sh
        '';
      };

      # Hermetic tests for scripts/update-g5a.sh, the updater
      # update-g5a.yaml runs daily, with a mock curl and nix: the 0/1/2 exit
      # contract the workflow relies on, and that a failed or cancelled run
      # never leaves overlays/g5a.json holding the provisional empty
      # vendorHash.
      updateG5aCheck = pkgs.writeShellApplication {
        name = "check-update-g5a";
        runtimeInputs = [
          pkgs.jq
          pkgs.gawk
          pkgs.gnugrep
          pkgs.coreutils
          pkgs.diffutils
        ];
        text = ''
          bash scripts/tests/update-g5a-test.sh
        '';
      };

      # Hermetic tests for scripts/update-daloradius.sh, the updater
      # update-daloradius.yaml runs weekly, with a mock GitHub API and nix: the
      # 0/1/2 exit contract, the migrations it lists in the PR description
      # (including an old pin with no migrations directory, and C-collation
      # joins), and that a failed run never rewrites source.json.
      updateDaloradiusCheck = pkgs.writeShellApplication {
        name = "check-update-daloradius";
        runtimeInputs = [
          pkgs.jq
          pkgs.gawk
          pkgs.gnugrep
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/update-daloradius-test.sh
        '';
      };

      # Hermetic tests for scripts/update-ha-component.sh, the updater
      # update-ha-components.yaml runs daily, with a mock GitHub API and nix:
      # the 0/1/2 exit contract, tag pins vs release-asset pins (which
      # prefetcher, the URL custom-component.nix fetches, the asset field
      # carried over), and that a failed run never rewrites the pin.
      updateHaComponentCheck = pkgs.writeShellApplication {
        name = "check-update-ha-component";
        runtimeInputs = [
          pkgs.jq
          pkgs.gnugrep
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/update-ha-component-test.sh
        '';
      };

      # Hermetic tests for scripts/check-alert-metrics.sh with a mock
      # Prometheus and a scratch repo: a metric a PR adds with its producer
      # is PENDING, while a typo, a metric main's rules already used, a run
      # without a base, a missing tool or an unreachable Prometheus fail.
      checkAlertMetricsCheck = pkgs.writeShellApplication {
        name = "check-check-alert-metrics";
        runtimeInputs = [
          pkgs.python3
          pkgs.git
          pkgs.gnugrep
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/check-alert-metrics-test.sh
        '';
      };

      # Hermetic tests for .github/scripts/check-upstream-fixes.sh with a
      # mock gh and nix: "could not check" (exit 2) must never read as "not
      # resolved yet", because track-upstream-fixes.yaml closes its sticky
      # issue when nothing resolves.
      checkUpstreamFixesCheck = pkgs.writeShellApplication {
        name = "check-check-upstream-fixes";
        runtimeInputs = [
          pkgs.jq
          pkgs.git
          pkgs.gnugrep
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/check-upstream-fixes-test.sh
        '';
      };

      # Hermetic tests for scripts/check-ignore-pulls.sh with a mock gh:
      # merged, closed and not-found entries are STALE, and a failed lookup
      # or a malformed list is an error, never a pass. Also asserts the real
      # list is well-formed.
      checkIgnorePullsCheck = pkgs.writeShellApplication {
        name = "check-check-ignore-pulls";
        runtimeInputs = [
          pkgs.jq
          pkgs.gnugrep
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/check-ignore-pulls-test.sh
        '';
      };

      # Hermetic tests for scripts/ventoy-stick.sh. `check` (which
      # track-ventoy-stick.yaml runs), with a mock curl and nix: each track's
      # staleness rule, and that an upstream source that disappears or
      # changes shape is an error rather than a silent "up to date". `sync`,
      # with directories for the stick, a real GnuPG test key and a local
      # origin: nothing reaches the stick unverified, failures leave it
      # untouched, deletion needs consent, and the record PR matches the stick.
      ventoyStickCheck = pkgs.writeShellApplication {
        name = "check-ventoy-stick";
        runtimeInputs = [
          pkgs.jq
          pkgs.gawk
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gnupg
          pkgs.git
          pkgs.findutils
          pkgs.util-linux
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/ventoy-stick-test.sh
          bash scripts/tests/ventoy-stick-sync-test.sh
        '';
      };

      # Hermetic tests for scripts/opencode-node-modules-hash.sh (relock,
      # hash recording keyed by release + toolchain) and the warning/error
      # gate in renovate-relock.yaml's relock step, with a mock nix. The
      # caret rules in flake/lib/opencode-bun.nix are asserted at evaluation
      # time, so building this hook's entry (as pre-commit-check does) runs
      # them too.
      opencodeNodeModulesHashCheck =
        let
          compatible =
            packageManager: version:
            (import ../lib/opencode-bun.nix {
              inherit lib packageManager;
              bun = { inherit version; };
            }).compatible;
          failures = lib.runTests {
            testBelowPin = {
              expr = compatible "bun@1.4.4" "1.4.2";
              expected = false;
            };
            testExactPin = {
              expr = compatible "bun@1.4.4" "1.4.4";
              expected = true;
            };
            testNewerMinor = {
              expr = compatible "bun@1.4.4" "1.9.0";
              expected = true;
            };
            testNextMajor = {
              expr = compatible "bun@1.4.4" "2.0.0";
              expected = false;
            };
            testZeroMajorNextMinor = {
              expr = compatible "bun@0.4.4" "0.5.0";
              expected = false;
            };
            testPrereleaseOfNextMajor = {
              expr = compatible "bun@1.4.4" "2.0.0-pre.1";
              expected = false;
            };
            testPrereleaseInRange = {
              expr = compatible "bun@1.4.4" "1.5.0-canary.1";
              expected = false;
            };
            testPrereleaseOfPinnedPrerelease = {
              expr = compatible "bun@1.4.4-beta.1" "1.4.4-beta.2";
              expected = true;
            };
            testBuildMetadata = {
              expr = compatible "bun@1.4.4+deadbeef" "1.4.4";
              expected = true;
            };
          };
        in
        assert lib.assertMsg (failures == [ ]) "flake/lib/opencode-bun.nix: ${builtins.toJSON failures}";
        pkgs.writeShellApplication {
          name = "check-opencode-node-modules-hash";
          runtimeInputs = [
            pkgs.jq
            pkgs.git
            pkgs.gawk
            pkgs.gnugrep
            pkgs.gnused
            pkgs.coreutils
          ];
          text = ''
            bash scripts/tests/opencode-node-modules-hash-test.sh
          '';
        };

      # Hermetic tests for scripts/flake-input-impact.sh: fixture flakes under
      # scripts/tests/fixtures/flake-input-impact exercise the
      # none/rebuild/source classification offline, with tiny flakes
      # (`builtins.derivation`, never built) standing in for
      # nixosConfigurations/devShells/packages.
      #
      # The suite runs `nix flake lock` / `nix flake update`, which cannot use
      # the system store inside a build sandbox (its state dir is not
      # writable). So the test harness points every `nix` at a throwaway
      # store, state dir and config under its temp directory; locking and
      # evaluating the fixtures never builds, so nothing else is needed. That
      # is why `pkgs.nix` is a runtime input, and why this runs as a normal
      # hook and flake check like the other script tests.
      flakeInputImpactCheck = pkgs.writeShellApplication {
        name = "check-flake-input-impact";
        runtimeInputs = [
          pkgs.jq
          pkgs.git
          pkgs.gnused
          pkgs.gnutar
          pkgs.gzip
          pkgs.coreutils
          pkgs.nix
        ];
        text = ''
          bash scripts/tests/flake-input-impact-test.sh
        '';
      };

      # Hermetic tests for scripts/impacted-hosts.sh, which decides what CI
      # builds: both --target hosts and --target dev, against a fixture flake
      # (scripts/tests/fixtures/impacted-hosts) whose outputs are hashed,
      # never built. Same throwaway-store setup as flakeInputImpactCheck.
      impactedHostsCheck = pkgs.writeShellApplication {
        name = "check-impacted-hosts";
        runtimeInputs = [
          pkgs.jq
          pkgs.git
          pkgs.gnused
          pkgs.gnugrep
          pkgs.gawk
          pkgs.findutils
          pkgs.coreutils
          pkgs.nix
        ];
        text = ''
          bash scripts/tests/impacted-hosts-test.sh
        '';
      };

      # Hermetic tests for the hourly flake input watch
      # (.github/workflows/flake-input-watch.yaml): scripts/flake-watch.sh's
      # candidates / resolve-heads / plan / merge decisions, the flake-watch
      # branch publisher, and scripts/check-flake-input-policy.sh, which also
      # validates the real .github/flake-input-policy.json against flake.lock.
      # No network: a fake git and a local bare repository stand in.
      flakeWatchCheck = pkgs.writeShellApplication {
        name = "check-flake-watch";
        runtimeInputs = [
          pkgs.jq
          pkgs.git
          pkgs.gawk
          pkgs.gnused
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/flake-watch-test.sh
        '';
      };

      # Hermetic tests for Plan 09's release-sync decision
      # (scripts/release-sync.sh): the `decide` rule against literal
      # releases and open-PR fixtures, and `releases` against fixture
      # source trees (scripts/tests/fixtures/release-sync/sources) with a
      # stubbed RELEASE_SYNC_PREFETCH. No network, no gh, no nix flake
      # update.
      releaseSyncCheck = pkgs.writeShellApplication {
        name = "check-release-sync";
        runtimeInputs = [
          pkgs.jq
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/release-sync-test.sh
        '';
      };

      # Hermetic tests for Plan 09's replay simulator
      # (scripts/release-sync-replay.sh): the 12 cycle/schedule/CI-duration
      # replays against the committed fixtures (scripts/tests/fixtures/
      # release-sync/replay/), driving the REAL scripts/release-sync.sh
      # `decide` and scripts/flake-watch.sh `plan`/`merge`/`mark-dispatched`
      # against a simulated GitHub. No network, no nix: `releases` is read
      # from the fixtures' own per-revision release fields.
      releaseSyncReplayCheck = pkgs.writeShellApplication {
        name = "check-release-sync-replay";
        runtimeInputs = [
          pkgs.jq
          pkgs.coreutils
        ];
        text = ''
          bash scripts/tests/release-sync-replay-test.sh
        '';
      };

      # Validates opencode.jsonc: a structural check (offline, default --
      # unknown top-level keys and command entries missing `template`,
      # wired into both the hook and the standalone check below via
      # `--offline`) plus, when run by hand with no flag, full validation
      # against opencode's live JSON Schema over the network. See
      # scripts/check-opencode-jsonc.sh's header for why the live-schema
      # mode cannot be wired into either the hook or the flake check.
      opencodeJsoncCheck = pkgs.writeShellApplication {
        name = "check-opencode-jsonc";
        runtimeInputs = [
          (pkgs.python3.withPackages (ps: [ ps.json5 ]))
          pkgs.jq
          pkgs.check-jsonschema
        ];
        text = ''
          bash scripts/check-opencode-jsonc.sh "$@"
        '';
      };

      # Verifies that a hand-rolled nixpkgs package set in the module tree
      # (`import inputs.nixpkgs { }`, used to take a few packages from
      # another channel on a host) takes the host's own overlays and
      # nixpkgs config. Such an instance is not the one mk-system.nix
      # configures: it starts with nothing, so every fix in
      # overlays/default.nix silently skips it -- which is how open-webui
      # and zwave-js-server broke on fixes this repo already carried. See
      # scripts/check-nixpkgs-instances.sh's header.
      nixpkgsInstancesCheck = pkgs.writeShellApplication {
        name = "check-nixpkgs-instances";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.findutils
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gawk
        ];
        text = ''
          bash scripts/tests/check-nixpkgs-instances-test.sh
          bash scripts/check-nixpkgs-instances.sh
        '';
      };

      # Verifies that every root flake input which keeps its OWN nixpkgs
      # (does not follow one of ours) carries a `# NOTE:` reason directly
      # above its `<input> = {` block in flake.nix. An owned nixpkgs is
      # sometimes the right call (a binary cache, a hash tied to upstream's
      # toolchain) and sometimes an oversight -- nixos-needsreboot was the
      # latter, pinned to an EOL channel with nothing flagging it. See
      # scripts/check-owned-nixpkgs.sh's header and
      # agent-docs/plans/PLAN_03_FLAKE_INPUT_TRACKING.md.
      ownedNixpkgsCheck = pkgs.writeShellApplication {
        name = "check-owned-nixpkgs";
        runtimeInputs = [
          pkgs.jq
          pkgs.coreutils
          pkgs.gnugrep
          pkgs.gnused
        ];
        text = ''
          bash scripts/tests/check-owned-nixpkgs-test.sh
          bash scripts/check-owned-nixpkgs.sh
        '';
      };
    in
    {
      # pre-commit-checks' mkCheck: its base hook set plus this repo's own
      # hooks (`extraHooks`). Never git-hooks' `run` directly: mkCheck pins
      # the hook tool (prek) and repairs clones a tool switch broke.
      pre-commit-check =
        let
          # Repo-local hooks, named so checks-in-ci can tell which flake
          # checks already run in CI through pre-commit-check.
          localHooks = {
            prometheus-alert-rules = {
              enable = true;
              name = "prometheus alert rules (promtool check + test)";
              entry = "${pkgs.lib.getExe alertRuleCheck}";

              # Fires when a rule file or its tests change. pass_filenames is
              # off because the script globs the directory itself: a rule file
              # and its test file must always be validated together, and
              # promtool needs the whole set to resolve rule_files.
              # Also the policy file and its generator: FlakeInputOutdated's
              # tests run against the rules generated from them.
              files = "^(modules/monitoring/master/alert-rules/.*\\.ya?ml|modules/monitoring/master/flake-input-policy-rules\\.nix|\\.github/flake-input-policy\\.json)$";
              pass_filenames = false;
            };

            ci-pipeline-files-sync = {
              enable = true;
              name = "CI pipeline files force-all-hosts sync (2 locations)";
              entry = "${pkgs.lib.getExe ciPipelineFilesSync}";

              # Fires on the two workflow files plus every file either
              # workflow shells out to directly and scripts/impacted-hosts.sh
              # itself, since the checker cross-references all of these
              # against the FORCE_ALL_FILES arrays in that script.
              files = "^(\\.github/workflows/ci-(linux|darwin)\\.yaml|\\.github/merge-queue-ci-skipper/action\\.yaml|scripts/(attic-push|check-colmena-parity|diff-closures-comment|impacted-hosts)\\.sh)$";
              pass_filenames = false;
            };

            deploy-guard = {
              enable = true;
              name = "deploy guard tests (switch vs boot rules)";
              entry = "${pkgs.lib.getExe deployGuardCheck}";

              # The library, both scripts built on it, the tests, and the
              # Nix half of the facts they compare against.
              files = "^(scripts/(lib/deploy-guard|switch-preflight|colmena-apply-drifted|tests/deploy-guard-test)\\.sh|flake/lib/deploy-facts\\.nix)$";
              pass_filenames = false;
            };

            flake-input-impact = {
              enable = true;
              name = "flake input impact classifier tests";
              entry = "${pkgs.lib.getExe flakeInputImpactCheck}";

              files = "^scripts/(flake-input-impact|tests/flake-input-impact-test)\\.sh$|^scripts/tests/fixtures/flake-input-impact/";
              pass_filenames = false;
            };

            impacted-hosts = {
              enable = true;
              name = "impacted hosts / dev outputs detection tests";
              entry = "${pkgs.lib.getExe impactedHostsCheck}";
              # Any .nix file too: the suite fails if one starts reading a
              # path impacted-hosts.sh treats as inert.
              files = "^scripts/(impacted-hosts|tests/impacted-hosts-test)\\.sh$|^scripts/tests/fixtures/impacted-hosts/|\\.nix$";
              pass_filenames = false;
            };

            flake-watch = {
              enable = true;
              name = "flake input watch and policy tests";
              entry = "${pkgs.lib.getExe flakeWatchCheck}";
              files = "^(scripts/(flake-watch|check-flake-input-policy|tests/flake-watch-test)\\.sh|\\.github/scripts/flake-watch-[a-z]+\\.sh|\\.github/flake-input-policy\\.json|flake\\.lock)$";
              pass_filenames = false;
            };

            release-sync = {
              enable = true;
              name = "release-sync decision tests (Plan 09)";
              entry = "${pkgs.lib.getExe releaseSyncCheck}";
              files = "^(scripts/(release-sync|tests/release-sync-test)\\.sh|scripts/tests/fixtures/release-sync/.*|\\.github/flake-input-policy\\.json)$";
              pass_filenames = false;
            };

            release-sync-replay = {
              enable = true;
              name = "release-sync replay simulator tests (Plan 09)";
              entry = "${pkgs.lib.getExe releaseSyncReplayCheck}";
              files = "^(scripts/(release-sync|release-sync-replay|flake-watch|tests/release-sync-replay-test)\\.sh|scripts/tests/fixtures/release-sync/replay/.*|\\.github/flake-input-policy\\.json)$";
              pass_filenames = false;
            };

            opencode-node-modules-hash = {
              enable = true;
              name = "opencode relock, Bun range and hash recording tests";
              entry = "${pkgs.lib.getExe opencodeNodeModulesHashCheck}";
              files = "^(scripts/(opencode-node-modules-hash|tests/opencode-node-modules-hash-test)\\.sh|flake/lib/opencode-bun\\.nix|\\.github/workflows/renovate-relock\\.yaml)$";
              pass_filenames = false;
            };

            home-ip = {
              enable = true;
              name = "home IP rotation helper tests";
              entry = "${pkgs.lib.getExe homeIpCheck}";
              files = "^(scripts/(lib/home-ip|rotate-home-ip|tests/home-ip-test)\\.sh|modules/data/home-network\\.nix)$";
              pass_filenames = false;
            };

            trash-repair = {
              enable = true;
              name = "autotrash trashinfo repair tests";
              entry = "${pkgs.lib.getExe trashRepairCheck}";
              files = "^(features/common/trash/repair-trashinfo\\.py|scripts/tests/trash-repair-test\\.sh)$";
              pass_filenames = false;
            };

            trash-prune = {
              enable = true;
              name = "autotrash trash directory discovery tests";
              entry = "${pkgs.lib.getExe trashPruneCheck}";
              files = "^(features/common/trash/prune-trash\\.sh|scripts/tests/trash-prune-test\\.sh)$";
              pass_filenames = false;
            };

            cve-report = {
              enable = true;
              name = "CVE report generator tests";
              entry = "${pkgs.lib.getExe cveReportCheck}";
              files = "^scripts/cve-report/.*\\.py$";
              pass_filenames = false;
            };

            systemd-user-units = {
              enable = true;
              name = "failed systemd user units collector tests";
              entry = "${pkgs.lib.getExe systemdUserUnitsCheck}";
              files = "^(modules/monitoring/agent/systemd-user-units\\.sh|scripts/tests/systemd-user-units-test\\.sh)$";
              pass_filenames = false;
            };

            nix-build-no-warnings = {
              enable = true;
              name = "nix build evaluation-warning gate tests";
              entry = "${pkgs.lib.getExe nixBuildNoWarningsCheck}";
              files = "^scripts/(nix-build-no-warnings|tests/nix-build-no-warnings-test)\\.sh$";
              pass_filenames = false;
            };

            update-g5a = {
              enable = true;
              name = "g5a updater tests";
              entry = "${pkgs.lib.getExe updateG5aCheck}";
              files = "^scripts/(update-g5a|tests/update-g5a-test)\\.sh$";
              pass_filenames = false;
            };

            update-daloradius = {
              enable = true;
              name = "daloRADIUS updater tests";
              entry = "${pkgs.lib.getExe updateDaloradiusCheck}";
              files = "^scripts/(update-daloradius|tests/update-daloradius-test)\\.sh$";
              pass_filenames = false;
            };

            update-ha-component = {
              enable = true;
              name = "HA custom component updater tests";
              entry = "${pkgs.lib.getExe updateHaComponentCheck}";
              files = "^scripts/(update-ha-component|tests/update-ha-component-test)\\.sh$";
              pass_filenames = false;
            };

            check-alert-metrics = {
              enable = true;
              name = "alert metrics checker tests";
              entry = "${pkgs.lib.getExe checkAlertMetricsCheck}";
              files = "^scripts/(check-alert-metrics|tests/check-alert-metrics-test)\\.sh$";
              pass_filenames = false;
            };

            check-upstream-fixes = {
              enable = true;
              name = "upstream-fix checker tests";
              entry = "${pkgs.lib.getExe checkUpstreamFixesCheck}";
              files = "^(\\.github/scripts/check-upstream-fixes|scripts/tests/check-upstream-fixes-test)\\.sh$";
              pass_filenames = false;
            };

            check-ignore-pulls = {
              enable = true;
              name = "ignored-pulls checker tests";
              entry = "${pkgs.lib.getExe checkIgnorePullsCheck}";
              files = "^(scripts/(check-ignore-pulls|tests/check-ignore-pulls-test)\\.sh|modules/monitoring/master/github-ci-ignore-pulls\\.json)$";
              pass_filenames = false;
            };

            ventoy-stick = {
              enable = true;
              name = "ventoy stick checker tests";
              entry = "${pkgs.lib.getExe ventoyStickCheck}";
              files = "^scripts/(ventoy-stick|tests/ventoy-stick(-sync)?-test)\\.sh$";
              pass_filenames = false;
            };

            docker-pin-spacing = {
              enable = true;
              name = "docker image pins are not on adjacent lines";
              entry = "${pkgs.lib.getExe dockerPinSpacingCheck}";
              files = "^modules/data/docker-image-pins\\.nix$";
              pass_filenames = false;
            };

            sops-recipients = {
              enable = true;
              name = "sops age-recipient consistency (keys / creation_rules / encrypted files)";
              entry = "${pkgs.lib.getExe sopsRecipientsCheck}";

              # Fires when either the recipient/anchor declarations or the
              # ciphertext's own embedded recipient metadata change --
              # either side of the invariant can drift independently -- or
              # when the check, its tests or their fixtures do.
              files = "^(modules/secrets/.*|scripts/(check-sops-recipients|tests/check-sops-recipients-test)\\.sh|scripts/tests/fixtures/sops-recipients/.*)$";
              pass_filenames = false;
            };

            sops-least-privilege-tests = {
              enable = true;
              name = "sops least-privilege check tests";
              entry = "${pkgs.lib.getExe sopsLeastPrivilegeTests}";
              files = "^scripts/((check-sops-least-privilege|tests/check-sops-least-privilege-test)\\.sh|tests/fixtures/sops-least-privilege/.*)$";
              pass_filenames = false;
            };

            doc-drift = {
              enable = true;
              name = "MODULES.md / nixosModules drift";
              entry = "${pkgs.lib.getExe docDriftCheck}";

              # flake/exports.nix is where the `nixosModules` attrset itself
              # is declared (module add/rename/removal), so it is the actual
              # trigger for MODULES.md drift, not modules/*.nix directly.
              files = "^(MODULES\\.md|flake\\.nix|flake/exports\\.nix)$";
              pass_filenames = false;
            };

            module-reachability = {
              enable = true;
              name = "no orphaned .nix modules (dead-file reachability)";
              entry = "${pkgs.lib.getExe moduleReachabilityCheck}";

              # Any .nix file change can create or resolve an orphan --
              # adding a new file nobody imports yet, or deleting the last
              # import of an existing one -- so this always re-scans the
              # whole tree rather than reacting to a specific path.
              # pass_filenames is off for the same reason: a single-file
              # view cannot tell whether that file is reachable from
              # anywhere else.
              files = "\\.nix$";
              pass_filenames = false;
            };

            nixpkgs-instances = {
              enable = true;
              name = "hand-rolled nixpkgs instances inherit the host's overlays";
              entry = "${pkgs.lib.getExe nixpkgsInstancesCheck}";

              # Any .nix file under the module tree can introduce an
              # instance, and the check re-scans that whole tree anyway (it
              # is a grep, not an evaluation), so it reacts to every .nix
              # change rather than to a path list that would go stale as
              # soon as a new host or feature directory appears.
              files = "^(hosts|modules|features|profiles|home-profiles|dotfiles)/.*\\.nix$|^scripts/(check-nixpkgs-instances|tests/check-nixpkgs-instances-test)\\.sh$|^scripts/tests/fixtures/nixpkgs-instances/.*$";
              pass_filenames = false;
            };

            option-schema = {
              enable = true;
              name = "mkOption type + description coverage";
              entry = "${pkgs.lib.getExe optionSchemaCheck}";

              # Same reasoning as module-reachability: an mkOption call can
              # appear in any .nix file, so this re-scans the whole tree on
              # any .nix change rather than reacting to a specific path.
              files = "\\.nix$";
              pass_filenames = false;
            };

            page-scripts-es5 = {
              enable = true;
              name = "landing-page <script> blocks are ES5";
              entry = "${pkgs.lib.getExe pageScriptsEs5Check}";

              # git-hooks orders hooks alphabetically by attribute name, so
              # this runs BEFORE `prettier` -- which is the hook that
              # introduces the violation in the first place. That ordering
              # is not fixable without renaming the hook to sort after it,
              # and it does not need to be: prettier fails the commit
              # whenever it rewrites a file, so the sequence is
              #
              #   commit 1: prettier reformats, reports "files were
              #             modified", commit aborts
              #   commit 2: prettier is a no-op, this hook now reads the
              #             reformatted bytes and rejects the trailing
              #             comma
              #
              # The violation therefore cannot reach a commit, it just
              # takes the same two rounds any formatter/linter pair does.
              # The standalone `page-scripts-es5` check is the backstop for
              # anything that got in via --no-verify.
              #
              # pass_filenames is off because the script resolves its own
              # file set from hosts/*/html/*.html; a page can also be
              # broken by an edit to a sibling that git-hooks would not
              # have listed.
              files = "^hosts/.*/html/.*\\.html$";
              pass_filenames = false;
            };

            opencode-jsonc-schema = {
              enable = true;
              name = "opencode.jsonc schema validation (structural, offline)";
              entry = "${pkgs.lib.getExe opencodeJsoncCheck} --offline";

              # `--offline`, not the default network mode: git-hooks'
              # own `run` derivation (this is also what `nix build
              # .#checks.pre-commit-check` and CI's lint job exercise)
              # executes the WHOLE hook suite inside a sandboxed Nix
              # build with no network, regardless of whether a human
              # triggered it via `git commit` or via `nix flake check`.
              # A hook that needs network here doesn't just skip
              # gracefully -- it hard-fails the build for everyone. See
              # scripts/check-opencode-jsonc.sh's header for the full
              # reasoning and how to run the live-schema check manually.
              files = "^opencode\\.jsonc$";
              pass_filenames = false;
            };

            owned-nixpkgs = {
              enable = true;
              name = "inputs that keep their own nixpkgs say why";
              entry = "${pkgs.lib.getExe ownedNixpkgsCheck}";
              files = "^(flake\\.(nix|lock)|scripts/(check-owned-nixpkgs|tests/check-owned-nixpkgs-test)\\.sh|scripts/tests/fixtures/owned-nixpkgs/.*)$";
              pass_filenames = false;
            };
          };

          # Every flake check must run in CI: either as one of the hooks above
          # (pre-commit-check runs them) or by name in lint.yaml. Three did
          # neither for months, so only `nix flake check` by hand ever ran
          # them (agent-docs/plans/PLAN_04_MODULE_INTERFACES.md, 4.15). Names
          # only, so it costs nothing.
          checks-in-ci =
            let
              # Comment lines dropped, so a commented-out build step does not
              # count as coverage. (Not "everything after #": the check
              # references themselves are `.#checks.<system>.<name>`.)
              lintYaml = lib.concatStringsSep "\n" (
                lib.filter (line: builtins.match "[[:space:]]*#.*" line == null) (
                  lib.splitString "\n" (builtins.readFile (self + "/.github/workflows/lint.yaml"))
                )
              );
              inLint = lib.unique (
                lib.concatMap (m: if lib.isList m then m else [ ]) (
                  builtins.split "checks\\.x86_64-linux\\.([a-z0-9-]+)" lintYaml
                )
              );
              # Only enabled hooks run inside pre-commit-check, so only they
              # count as coverage; a disabled one reopens the gap.
              enabledHooks = lib.attrNames (lib.filterAttrs (_: h: h.enable or false) localHooks);
              missing = lib.filter (c: !(lib.elem c enabledHooks) && !(lib.elem c inLint)) (
                lib.attrNames self.checks.${system}
              );
            in
            {
              enable = true;
              name = "every flake check runs in CI (as a hook or in lint.yaml)";
              entry = "${pkgs.lib.getExe (
                pkgs.writeShellApplication {
                  name = "check-checks-in-ci";
                  text =
                    if missing == [ ] then
                      "exit 0"
                    else
                      ''
                        echo "These flake checks run nowhere in CI:" >&2
                        ${lib.concatMapStringsSep "\n" (c: "echo ${lib.escapeShellArg "  ${c}"} >&2") missing}
                        echo "" >&2
                        echo "Add each as a pre-commit hook in flake/dev/checks.nix, or build it" >&2
                        echo "by name in .github/workflows/lint.yaml." >&2
                        exit 1
                      '';
                }
              )}";
              files = "^(flake/dev/(checks|channel-checks)\\.nix|\\.github/workflows/lint\\.yaml)$";
              pass_filenames = false;
            };

        in
        inputs.precommit-base.lib.mkCheck {
          inherit system;
          src = self;
          extraExcludes = excludes;
          extraHooks = localHooks // {
            inherit checks-in-ci;
          };
        };

      # Standalone check, so CI and `nix flake check` can validate the rules
      # without running the whole hook suite.
      prometheus-alert-rules =
        pkgs.runCommand "prometheus-alert-rules-check"
          {
            nativeBuildInputs = [ alertRuleCheck ];
          }
          ''
            cd ${self}
            check-prometheus-alert-rules
            touch "$out"
          '';

      # Standalone check so `nix flake check` and CI catch category drift
      # even when the pre-commit hook is bypassed or the change arrives by
      # a route that never ran hooks (bot PRs, web edits).

      # Enforces that the decoder heartbeat list in loki-ruler.nix matches the
      # containers actually declared on each host.
      #
      # This drifted in production: acarsdec-3 was replaced by xng on
      # acarshub, the host config was updated, and the heartbeat list was not.
      # DecoderHeartbeatMissing then fired continuously for a container that
      # no longer existed, while the container that replaced it went entirely
      # unmonitored. The file carried a comment saying the list "must track
      # the services.adsb.containers definitions"; a comment is not an
      # enforcement mechanism.
      #
      # Only decoder containers are required to be covered. Sidecars like
      # dozzle-agent have no heartbeat and are not expected in the list, so
      # the check is one-directional plus a stale-entry test: every unit named
      # in decoderUnits must exist on its host, and any container matching a
      # known decoder-image prefix must be covered.
      decoder-units-sync =
        let
          decoderPrefixes = [
            "acarsdec"
            "dumpvdl2"
            "dumphfdl"
            "hfdlobserver"
            "dump978"
            "xng"
          ];

          hostsWithDecoders = lib.filterAttrs (
            _: cfg: (cfg.config.services.adsb.containers or [ ]) != [ ]
          ) self.nixosConfigurations;

          # unit name as it appears in the ruler, per host
          actualUnits = lib.mapAttrs (
            _: cfg: map (c: "docker-${c.name}.service") cfg.config.services.adsb.containers
          ) hostsWithDecoders;

          # containers whose name starts with a known decoder prefix
          expectedUnits = lib.mapAttrs (
            _: cfg:
            map (c: "docker-${c.name}.service") (
              lib.filter (
                c: lib.any (prefix: lib.hasPrefix prefix c.name) decoderPrefixes
              ) cfg.config.services.adsb.containers
            )
          ) hostsWithDecoders;

          covered = self.nixosConfigurations.corehub.config.monitoring.decoderUnits;
          coveredByHost = lib.mapAttrs (_: units: map (d: d.unit) units) (lib.groupBy (d: d.host) covered);

          # 1. every covered unit must exist on its host
          stale = lib.flatten (
            map (
              d:
              let
                onHost = actualUnits.${d.host} or [ ];
              in
              lib.optional (
                !lib.elem d.unit onHost
              ) "  stale: ${d.host} has no ${d.unit} (heartbeat rule fires forever)"
            ) covered
          );

          # 2. every decoder container must be covered
          uncovered = lib.flatten (
            lib.mapAttrsToList (
              host: units:
              map (u: "  uncovered: ${host} runs ${u} with no heartbeat rule") (
                lib.subtractLists (coveredByHost.${host} or [ ]) units
              )
            ) expectedUnits
          );

          problems = stale ++ uncovered;
        in
        pkgs.runCommand "decoder-units-sync-check" { } (
          if problems == [ ] then
            ''
              echo "decoder heartbeat coverage OK (${toString (builtins.length covered)} units)"
              touch "$out"
            ''
          else
            ''
              echo "decoder heartbeat list is out of sync with the host configs:" >&2
              ${lib.concatMapStringsSep "\n" (p: "echo ${lib.escapeShellArg p} >&2") problems}
              echo "" >&2
              echo "Update decoderUnits in modules/monitoring/master/loki-ruler.nix." >&2
              exit 1
            ''
        );

      # Fan-out parents turn their sub-features on with lib.mkDefault, so a
      # host can turn any one of them off, or a defaulted-off one on, with a
      # plain definition. With a plain-priority value in the parent, the
      # host's value and the parent's are equal-priority definitions and
      # evaluation fails with "conflicting definition values".
      #
      # Every option set under `desktop` that has an `enable`, at any depth,
      # is flipped on its own on a real host and read back. Discovering them
      # from the option tree means a new fan-out block is covered without
      # editing this check, and flipping one at a time means turning a
      # parent off can never hide a conflict in a child it also enables.
      # Only enable options are evaluated, not the system.
      feature-enables-overridable =
        let
          # Paths (below `prefix`) of every option set with an `enable` option.
          enablePaths =
            opts: prefix:
            lib.concatLists (
              lib.mapAttrsToList (
                name: o:
                lib.optionals (lib.isAttrs o && !lib.isOption o) (
                  lib.optional (o ? enable && lib.isOption o.enable) (prefix ++ [ name ])
                  ++ enablePaths o (prefix ++ [ name ])
                )
              ) opts
            );

          flipProblem =
            sys: path:
            let
              enablePath = path ++ [ "enable" ];
              current = lib.getAttrFromPath enablePath sys.config;
              flipped = sys.extendModules {
                modules = [ (lib.setAttrByPath enablePath (!current)) ];
              };
              after = builtins.tryEval (lib.getAttrFromPath enablePath flipped.config);
              name = lib.concatStringsSep "." enablePath;
              want = lib.boolToString (!current);
            in
            if !after.success then
              [ "  ${name}: setting it to ${want} fails to evaluate (conflicting definitions)" ]
            else
              lib.optional (after.value == current) "  ${name}: setting it to ${want} had no effect";

          hosts = [
            self.nixosConfigurations.Daytona
            self.darwinConfigurations.Freds-MacBook-Pro
          ];

          pathsFor = sys: enablePaths sys.options.desktop [ "desktop" ];
          problems = lib.concatMap (sys: lib.concatMap (flipProblem sys) (pathsFor sys)) hosts;
          checked = lib.concatMap pathsFor hosts;
        in
        pkgs.runCommand "feature-enables-overridable-check" { } (
          if problems == [ ] then
            ''
              echo "every desktop sub-feature is overridable by a host (${toString (builtins.length checked)} checked)"
              touch "$out"
            ''
          else
            ''
              echo "desktop sub-features a host cannot override:" >&2
              ${lib.concatMapStringsSep "\n" (p: "echo ${lib.escapeShellArg p} >&2") problems}
              echo "" >&2
              echo "Set them with lib.mkDefault in the block that enables them." >&2
              exit 1
            ''
        );

      # Guards the Home Manager bridge (modules/base/fleet-identity-hm-bridge.nix):
      # Home Manager is a separate module tree and cannot see the system's
      # `config.shared.*` on its own, so the bridge copies `shared.user.*` and
      # the host's platform string into every Home Manager user's own
      # `shared.*` option tree (modules/base/fleet-identity-home.nix). Nothing
      # reads these options yet (see subtask 4.2), so this is the only thing
      # that would catch the bridge silently copying the wrong value, or not
      # copying it at all.
      #
      # Also asserts the system-level values equal what the builders were
      # given, so a regression in mk-system.nix / mk-darwin-system.nix itself
      # (not just the bridge) is caught too.
      fleet-identity-bridge =
        let
          checkBridgeUser =
            hostLabel: sys: hmUser:
            let
              hm = sys.config.home-manager.users.${hmUser};
              sysUser = sys.config.shared.user;
              sysSystem = sys.config.nixpkgs.hostPlatform.system;
              where = "${hostLabel} HM user ${hmUser}";
            in
            lib.optional (hm.shared.user.name != sysUser.name)
              "  ${where}: shared.user.name = ${hm.shared.user.name}, expected ${sysUser.name} (system shared.user.name)"
            ++ lib.optional (
              hm.shared.user.fullName != sysUser.fullName
            ) "  ${where}: shared.user.fullName = ${hm.shared.user.fullName}, expected ${sysUser.fullName}"
            ++ lib.optional (
              hm.shared.user.email != sysUser.email
            ) "  ${where}: shared.user.email = ${hm.shared.user.email}, expected ${sysUser.email}"
            ++
              lib.optional (hm.shared.hostSystem != sysSystem)
                "  ${where}: shared.hostSystem = ${hm.shared.hostSystem}, expected ${sysSystem} (nixpkgs.hostPlatform.system)";

          daytona = self.nixosConfigurations.Daytona;
          fredvps = self.nixosConfigurations.fredvps;
          macbook = self.darwinConfigurations.Freds-MacBook-Pro;

          bridgeProblems =
            checkBridgeUser "Daytona" daytona "fred"
            ++ checkBridgeUser "fredvps" fredvps "fred"
            # nik must also see the PRIMARY user ("fred") as shared.user.name,
            # which is what preserves today's behaviour.
            ++ checkBridgeUser "fredvps" fredvps "nik"
            ++ checkBridgeUser "Freds-MacBook-Pro" macbook "fred";

          builderProblems =
            lib.optional (
              daytona.config.shared.user.name != "fred"
            ) "  Daytona: system shared.user.name = ${daytona.config.shared.user.name}, expected fred"
            ++ lib.optional (
              fredvps.config.shared.user.name != "fred"
            ) "  fredvps: system shared.user.name = ${fredvps.config.shared.user.name}, expected fred"
            ++ lib.optional (
              macbook.config.shared.user.name != "fred"
            ) "  Freds-MacBook-Pro: system shared.user.name = ${macbook.config.shared.user.name}, expected fred"
            ++
              lib.optional (fredvps.config.shared.extraUsers != [ "nik" ])
                "  fredvps: system shared.extraUsers = [ ${lib.concatStringsSep " " fredvps.config.shared.extraUsers} ], expected [ nik ]";

          problems = bridgeProblems ++ builderProblems;
        in
        pkgs.runCommand "fleet-identity-bridge-check" { } (
          if problems == [ ] then
            ''
              echo "fleet identity bridge OK (Daytona, fredvps fred+nik, Freds-MacBook-Pro)"
              touch "$out"
            ''
          else
            ''
              echo "fleet identity bridge is out of sync:" >&2
              ${lib.concatMapStringsSep "\n" (p: "echo ${lib.escapeShellArg p} >&2") problems}
              echo "" >&2
              echo "See modules/base/fleet-identity-hm-bridge.nix and flake/lib/mk-system.nix / mk-darwin-system.nix." >&2
              exit 1
            ''
        );

      ci-pipeline-files-sync =
        pkgs.runCommand "ci-pipeline-files-sync-check"
          {
            nativeBuildInputs = [ ciPipelineFilesSync ];
          }
          ''
            cd ${self}
            check-ci-pipeline-files-sync
            touch "$out"
          '';

      # Standalone so `nix flake check` and CI run the guard tests even on a
      # route that never ran pre-commit hooks.
      deploy-guard =
        pkgs.runCommand "deploy-guard-check"
          {
            nativeBuildInputs = [ deployGuardCheck ];
          }
          ''
            cd ${self}
            check-deploy-guard
            touch "$out"
          '';

      opencode-node-modules-hash =
        pkgs.runCommand "opencode-node-modules-hash-check"
          {
            nativeBuildInputs = [ opencodeNodeModulesHashCheck ];
          }
          ''
            cd ${self}
            check-opencode-node-modules-hash
            touch "$out"
          '';

      home-ip =
        pkgs.runCommand "home-ip-check"
          {
            nativeBuildInputs = [ homeIpCheck ];
          }
          ''
            cd ${self}
            check-home-ip
            touch "$out"
          '';

      trash-repair =
        pkgs.runCommand "trash-repair-check"
          {
            nativeBuildInputs = [ trashRepairCheck ];
          }
          ''
            cd ${self}
            check-trash-repair
            touch "$out"
          '';

      trash-prune =
        pkgs.runCommand "trash-prune-check"
          {
            nativeBuildInputs = [ trashPruneCheck ];
          }
          ''
            cd ${self}
            check-trash-prune
            touch "$out"
          '';

      # scripts/cve-report/nixpkgs-versions.nix against a fake package set:
      # a missing attribute, a removed alias that throws, and a package with
      # no (or a throwing) version must all come back null rather than abort
      # the whole lookup, which would drop the report's nixpkgs columns.
      cve-report-nixpkgs-versions =
        let
          result = import (self + "/scripts/cve-report/nixpkgs-versions.nix") {
            pkgs = {
              ffmpeg_9.version = "9.1";
              linuxKernel.kernels.linux_6_18.version = "6.18.68";
              noVersion = { };
              removedAlias = throw "removed alias";
              brokenVersion.version = throw "broken";
              notAPackage = "string";
            };
            lookups = [
              [ "ffmpeg_9" ]
              [
                "linuxKernel"
                "kernels"
                "linux_6_18"
              ]
              [ "noVersion" ]
              [ "removedAlias" ]
              [ "brokenVersion" ]
              [ "notAPackage" ]
              [ "absent" ]
            ];
          };
          expected = {
            ffmpeg_9 = "9.1";
            "linuxKernel.kernels.linux_6_18" = "6.18.68";
            noVersion = null;
            removedAlias = null;
            brokenVersion = null;
            notAPackage = null;
            absent = null;
          };
        in
        assert lib.assertMsg (result == expected) "nixpkgs-versions.nix returned ${builtins.toJSON result}";
        pkgs.runCommand "cve-report-nixpkgs-versions-check" { } "touch $out";

      cve-report =
        pkgs.runCommand "cve-report-check"
          {
            nativeBuildInputs = [ cveReportCheck ];
          }
          ''
            cd ${self}
            check-cve-report
            touch "$out"
          '';

      systemd-user-units =
        pkgs.runCommand "systemd-user-units-check"
          {
            nativeBuildInputs = [ systemdUserUnitsCheck ];
          }
          ''
            cd ${self}
            check-systemd-user-units
            touch "$out"
          '';

      nix-build-no-warnings =
        pkgs.runCommand "nix-build-no-warnings-check"
          {
            nativeBuildInputs = [ nixBuildNoWarningsCheck ];
          }
          ''
            cd ${self}
            check-nix-build-no-warnings
            touch "$out"
          '';

      update-daloradius =
        pkgs.runCommand "update-daloradius-check"
          {
            nativeBuildInputs = [ updateDaloradiusCheck ];
          }
          ''
            cd ${self}
            check-update-daloradius
            touch "$out"
          '';

      update-ha-component =
        pkgs.runCommand "update-ha-component-check"
          {
            nativeBuildInputs = [ updateHaComponentCheck ];
          }
          ''
            cd ${self}
            check-update-ha-component
            touch "$out"
          '';

      update-g5a =
        pkgs.runCommand "update-g5a-check"
          {
            nativeBuildInputs = [ updateG5aCheck ];
          }
          ''
            cd ${self}
            check-update-g5a
            touch "$out"
          '';

      check-alert-metrics =
        pkgs.runCommand "check-alert-metrics-check"
          {
            nativeBuildInputs = [ checkAlertMetricsCheck ];
          }
          ''
            cd ${self}
            export HOME="$TMPDIR"
            check-check-alert-metrics
            touch "$out"
          '';

      check-upstream-fixes =
        pkgs.runCommand "check-upstream-fixes-check"
          {
            nativeBuildInputs = [ checkUpstreamFixesCheck ];
          }
          ''
            cd ${self}
            export HOME="$TMPDIR"
            check-check-upstream-fixes
            touch "$out"
          '';

      check-ignore-pulls =
        pkgs.runCommand "check-ignore-pulls-check"
          {
            nativeBuildInputs = [ checkIgnorePullsCheck ];
          }
          ''
            cd ${self}
            export HOME="$TMPDIR"
            check-check-ignore-pulls
            touch "$out"
          '';

      ventoy-stick =
        pkgs.runCommand "ventoy-stick-check"
          {
            nativeBuildInputs = [ ventoyStickCheck ];
          }
          ''
            cd ${self}
            check-ventoy-stick
            touch "$out"
          '';

      # Standalone so CI catches collapsed spacing on Renovate PRs and web
      # edits, neither of which ever runs pre-commit hooks.
      docker-pin-spacing =
        pkgs.runCommand "docker-pin-spacing-check"
          {
            nativeBuildInputs = [ dockerPinSpacingCheck ];
          }
          ''
            cd ${self}
            check-docker-pin-spacing
            touch "$out"
          '';

      sops-recipients =
        pkgs.runCommand "sops-recipients-check"
          {
            nativeBuildInputs = [ sopsRecipientsCheck ];
          }
          ''
            cd ${self}
            check-sops-recipients
            touch "$out"
          '';

      # Every configuration can decrypt exactly the sops files it uses
      # (agent-docs/plans/PLAN_11_SECRETS_SPLIT.md). sops-nix only checks
      # that a key exists in its sopsFile, not that the host is a recipient
      # of that file, so a secret moved to the wrong file fails at
      # activation, on the host. This catches it in CI, and stops recipients
      # creeping back onto files a host does not use.
      #
      # The usage is evaluated here, from every configuration's
      # config.sops.secrets, and baked in. A sopsFile outside this flake
      # keeps its store prefix and is reported as not deployable. Daytona
      # and maranello decrypt everything: secrets are edited there, and sops
      # can only edit a file the machine can decrypt.
      sops-least-privilege =
        let
          configurations = self.nixosConfigurations // self.darwinConfigurations;
          usage = pkgs.writeText "sops-usage.json" (
            builtins.toJSON {
              fullAccess = [
                "Daytona"
                "maranello"
              ];
              configs = lib.mapAttrs (
                _: cfg:
                lib.unique (
                  lib.mapAttrsToList (
                    _: secret: lib.removePrefix "${self}/" (toString secret.sopsFile)
                  ) cfg.config.sops.secrets
                )
              ) configurations;
            }
          );
        in
        pkgs.runCommand "sops-least-privilege-check"
          {
            nativeBuildInputs = [
              pkgs.yq-go
              pkgs.jq
              pkgs.findutils
            ];
          }
          ''
            bash ${self}/scripts/check-sops-least-privilege.sh ${self} ${usage}
            touch "$out"
          '';

      # docDriftCheck already has ACTUAL_MODULES_JSON baked in at build
      # time (see its definition above), so this needs no extra wiring -- same derivation, same
      # hermetic values, as the pre-commit hook entry.
      doc-drift =
        pkgs.runCommand "doc-drift-check"
          {
            nativeBuildInputs = [ docDriftCheck ];
          }
          ''
            cd ${self}
            check-doc-drift
            touch "$out"
          '';

      # `--offline` skips the live-schema fetch: a sandboxed Nix build has
      # no network, so only the structural check (unknown top-level keys,
      # command entries missing `template`) runs here. Same reason the
      # pre-commit hook above passes `--offline` too -- see its comment.
      # Full schema validation is available by running
      # `scripts/check-opencode-jsonc.sh` (no flag) directly, by hand.
      opencode-jsonc-schema =
        pkgs.runCommand "opencode-jsonc-schema-check"
          {
            nativeBuildInputs = [ opencodeJsoncCheck ];
          }
          ''
            cd ${self}
            check-opencode-jsonc --offline
            touch "$out"
          '';

      nixpkgs-instances =
        pkgs.runCommand "nixpkgs-instances-check"
          {
            nativeBuildInputs = [ nixpkgsInstancesCheck ];
          }
          ''
            cd ${self}
            check-nixpkgs-instances
            touch "$out"
          '';

      owned-nixpkgs =
        pkgs.runCommand "owned-nixpkgs-check"
          {
            nativeBuildInputs = [ ownedNixpkgsCheck ];
          }
          ''
            cd ${self}
            check-owned-nixpkgs
            touch "$out"
          '';

      flake-input-impact =
        pkgs.runCommand "flake-input-impact-check"
          {
            nativeBuildInputs = [ flakeInputImpactCheck ];
          }
          ''
            cd ${self}
            check-flake-input-impact
            touch "$out"
          '';

      impacted-hosts =
        pkgs.runCommand "impacted-hosts-check"
          {
            nativeBuildInputs = [ impactedHostsCheck ];
          }
          ''
            cd ${self}
            check-impacted-hosts
            touch "$out"
          '';

      flake-watch =
        pkgs.runCommand "flake-watch-check"
          {
            nativeBuildInputs = [ flakeWatchCheck ];
          }
          ''
            cd ${self}
            check-flake-watch
            touch "$out"
          '';

      release-sync =
        pkgs.runCommand "release-sync-check"
          {
            nativeBuildInputs = [ releaseSyncCheck ];
          }
          ''
            cd ${self}
            check-release-sync
            touch "$out"
          '';

      release-sync-replay =
        pkgs.runCommand "release-sync-replay-check"
          {
            nativeBuildInputs = [ releaseSyncReplayCheck ];
          }
          ''
            cd ${self}
            check-release-sync-replay
            touch "$out"
          '';

      # Standalone check so `nix flake check` and CI catch an orphaned
      # module even on a route that never ran pre-commit hooks.
      module-reachability =
        pkgs.runCommand "module-reachability-check"
          {
            nativeBuildInputs = [ moduleReachabilityCheck ];
          }
          ''
            cd ${self}
            check-module-reachability
            touch "$out"
          '';

      # Standalone check so `nix flake check` and CI catch an ES6 construct
      # in a landing page even on a route that never ran pre-commit hooks
      # -- which is the likely route, since the construct is usually
      # introduced BY a pre-commit hook (prettier) rather than by a human.
      page-scripts-es5 =
        pkgs.runCommand "page-scripts-es5-check"
          {
            nativeBuildInputs = [ pageScriptsEs5Check ];
          }
          ''
            cd ${self}
            check-page-scripts-es5
            touch "$out"
          '';

      # Standalone check so `nix flake check` and CI catch a schema
      # regression (a new mkOption with no type/description) even on a
      # route that never ran pre-commit hooks.
      option-schema =
        pkgs.runCommand "option-schema-check"
          {
            nativeBuildInputs = [ optionSchemaCheck ];
          }
          ''
            cd ${self}
            check-option-schema
            touch "$out"
          '';

      # Fails when nixpkgs moves sbomnix off the version our source
      # patch was verified against.
      #
      # The `sbomnix` overlay carries a patch against sbomnix internals
      # (overlays/default.nix, FIXME sbomnix-pinned-version-cpe-drop).
      # It is gated to an exact version, so a bump silently drops it
      # rather than failing to apply -- and the CVE scan would keep
      # running while quietly losing the CPEs of most core packages
      # (glibc, openssl, the kernel, ...), which reads as "clean" rather
      # than "broken". That happened for real at the 1.8.0 -> 1.9.0 bump,
      # so it must not be reintroduced by a routine flake update.
      #
      # cve-scan.yaml's scannable-component assertion is the runtime
      # backstop; this check is the eval-time one, so a bump is caught by
      # `nix flake check` in CI on the update PR instead of a week later
      # by the Monday scan.
      #
      # On a bump: re-verify the patch against the new sbomnix tree (it
      # touches builder.py and package_meta.py), refresh it if the
      # surrounding code moved, confirm a manual scan still reports a
      # healthy scannable-component count, then update
      # `sbomnixPatchedVersion` in overlays/default.nix. If upstream has
      # fixed the bug, drop the patch and close out its entry in
      # .github/tracked-upstream-fixes.json instead.
      sbomnix-patch-version =
        let
          overlayPkgs = import inputs.nixpkgs {
            inherit system;
            overlays = [ (import ../../overlays) ];
          };
          expected = overlayPkgs.sbomnixPatchedVersion;
          actual = overlayPkgs.sbomnix.version;
        in
        pkgs.runCommand "sbomnix-patch-version-check" { } (
          if actual == expected then
            ''
              echo "sbomnix ${actual} matches the patched version; overlay patch applies"
              touch "$out"
            ''
          else
            ''
              echo "sbomnix is ${actual}, but the overlay patch targets ${expected}." >&2
              echo "" >&2
              echo "The patch is version-gated, so it is NOT being applied." >&2
              echo "Left as-is the CVE scan still runs but silently loses the CPEs" >&2
              echo "of most core packages and reports them as clean." >&2
              echo "" >&2
              echo "Re-verify overlays/sbomnix-recover-pinned-version-cpes.patch" >&2
              echo "against the new tree, then set sbomnixPatchedVersion in" >&2
              echo "overlays/default.nix to ${actual}. If upstream fixed the bug," >&2
              echo "drop the patch and resolve its entry in" >&2
              echo ".github/tracked-upstream-fixes.json." >&2
              exit 1
            ''
        );
    }
    # Every export evaluates in a bare nixosSystem / homeManagerConfiguration
    # with no specialArgs (agent-docs/plans/PLAN_04_MODULE_INTERFACES.md,
    # 4.12; see flake/exports.nix and MODULES.md for the two ways to use
    # them). Keyed off the exports' attribute names, so a new export is
    # covered without touching this check. Linux only: the exports are NixOS
    # modules, and catppuccin's import-from-derivation would need Linux
    # builds on any other platform.
    // lib.optionalAttrs (lib.hasSuffix "-linux" system) {
      exports-standalone =
        let
          inherit (self) nixosModules homeModules;

          # The smallest host a NixOS evaluation accepts.
          stub = {
            nixpkgs.hostPlatform = system;
            boot.loader.grub.enable = false;
            fileSystems."/" = {
              device = "nodev";
              fsType = "ext4";
            };
            system.stateVersion = "26.05";
          };

          # catppuccin/nix warns on every evaluation that leaves `autoEnable`
          # unset. Setting it at all switches to the new semantics, where
          # `catppuccin.enable` gates every port, so this is upstream's
          # behaviour-preserving migration: `autoEnable` takes the old value
          # of `enable` (false, so ports stay opt-in) and `enable` becomes
          # true (so ports an export turns on, such as desktop-common's
          # cursors, still apply). Hosts do the equivalent in modules/base;
          # MODULES.md tells a consumer to. Used at the NixOS and Home
          # Manager level.
          catppuccinConsumer =
            { options, lib, ... }:
            {
              config = lib.optionalAttrs (options ? catppuccin.autoEnable) {
                catppuccin = {
                  enable = lib.mkDefault true;
                  autoEnable = false;
                };
              };
            };

          # The settings MODULES.md tells a consumer to provide, applied only
          # where an export declares the options, so the same module serves
          # every export.
          consumer =
            { options, lib, ... }:
            {
              imports = [ catppuccinConsumer ];
              config = lib.mkMerge [
                # Unconditional: Home Manager's NixOS module looks the user up
                # here even for exports that declare no shared.* options.
                { users.users.alice.isNormalUser = true; }
                (lib.optionalAttrs (options ? home-manager.sharedModules) {
                  home-manager.sharedModules = [ catppuccinConsumer ];
                })
                (lib.optionalAttrs (options ? shared.user) {
                  shared.user = {
                    name = "alice";
                    fullName = "Alice Example";
                    email = "alice@example.com";
                  };
                })
                (lib.optionalAttrs (options ? home-manager.users) {
                  home-manager.users.alice.home.stateVersion = "26.05";
                })
              ];
            };

          # Exports documented in MODULES.md as needing third-party modules,
          # so only checked with `dependencies`. Every other export must also
          # evaluate entirely on its own.
          needsDependencies = [
            "adsb-hub"
            "desktop-common"
          ];

          evaluatesWith =
            nixpkgs: modules:
            (builtins.tryEval (
              builtins.seq (nixpkgs.lib.nixosSystem { inherit modules; }).config.system.build.toplevel.drvPath
                true
            )).value;

          evaluates = evaluatesWith inputs.nixpkgs;

          hmEvaluates =
            module:
            (builtins.tryEval (
              builtins.seq
                (inputs.home-manager.lib.homeManagerConfiguration {
                  pkgs = import inputs.nixpkgs {
                    inherit system;
                    config.allowUnfree = true;
                  };
                  modules = [
                    module
                    catppuccinConsumer
                    {
                      home = {
                        username = "alice";
                        homeDirectory = "/home/alice";
                        stateVersion = "26.05";
                      };
                    }
                  ];
                }).activationPackage.drvPath
                true
            )).value;

          nixosProblems = lib.concatMap (
            name:
            let
              export = nixosModules.${name};
            in
            lib.optional (
              !evaluates [
                export
                nixosModules.dependencies
                stub
                consumer
              ]
            ) "  nixosModules.${name} + dependencies"
            ++ lib.optional (
              !(lib.elem name needsDependencies)
              && !evaluates [
                export
                stub
                consumer
              ]
            ) "  nixosModules.${name} on its own"
          ) (lib.attrNames nixosModules);

          # The "bring your own" path (MODULES.md): overlays plus the
          # consumer's own, differently pinned, sops-nix and home-manager.
          # Evaluated on stable nixpkgs to match: a consumer pinning stable
          # home-manager is on stable nixpkgs, and pairing it with unstable
          # trips Home Manager's release-mismatch warning.
          ownModulesProblems = lib.optional (
            !evaluatesWith inputs.nixpkgs-stable [
              nixosModules.adsb-hub
              nixosModules.overlays
              inputs.sops-nix-stable.nixosModules.sops
              inputs.home-manager-stable.nixosModules.home-manager
              stub
              consumer
            ]
          ) "  nixosModules.adsb-hub + overlays + the consumer's own sops-nix and home-manager";

          hmProblems = lib.concatMap (
            name: lib.optional (!hmEvaluates homeModules.${name}) "  homeModules.${name} on its own"
          ) (lib.attrNames homeModules);

          problems = nixosProblems ++ ownModulesProblems ++ hmProblems;
        in
        pkgs.runCommand "exports-standalone-check" { } (
          if problems == [ ] then
            ''
              echo "exports-standalone OK: ${toString (lib.length (lib.attrNames nixosModules))} nixosModules, ${toString (lib.length (lib.attrNames homeModules))} homeModules"
              touch "$out"
            ''
          else
            ''
              echo "These exports do not evaluate in a bare configuration:" >&2
              ${lib.concatMapStringsSep "\n" (p: "echo ${lib.escapeShellArg p} >&2") problems}
              echo "" >&2
              echo "Each must work as MODULES.md documents, with no specialArgs. To see" >&2
              echo "the error, evaluate the same modules with nixpkgs.lib.nixosSystem" >&2
              echo "(see flake/exports.nix for what each export imports)." >&2
              exit 1
            ''
        );
    }
    # A VM test, so Linux only. It runs on corehub's own pkgs with corehub's
    # Home Assistant swap (unstable module and package), so the Home Assistant
    # whose APIs it exercises is the one deployed there.
    // lib.optionalAttrs (system == "x86_64-linux") {
      home-assistant-reconciler = self.nixosConfigurations.corehub.pkgs.testers.runNixOSTest {
        imports = [ ../../modules/services/home-assistant-reconciler/test.nix ];
        defaults.imports = [ ../../hosts/linux/corehub/home-automation/unstable.nix ];
        node.specialArgs = { inherit inputs; };
      };
      # Every Jinja template in corehub's Home Assistant configuration parses,
      # and none accumulates into a name assigned inside a {% for %}:
      # check_config misses template syntax errors in scripts, which then
      # fail only when Home Assistant loads them, and Jinja discards a
      # loop-scoped accumulator with no error at all.
      home-assistant-templates =
        let
          python = pkgs.python3.withPackages (ps: [
            ps.jinja2
            ps.pyyaml
          ]);
          hass = self.nixosConfigurations.corehub.config.services.home-assistant;
          configuration =
            self.nixosConfigurations.corehub.config.environment.etc."home-assistant/configuration.yaml".source;
          dashboards = lib.mapAttrsToList (_: d: d.filename) (
            lib.filterAttrs (_: d: (d.mode or null) == "yaml" && d ? filename) hass.config.lovelace.dashboards
          );
        in
        pkgs.runCommand "home-assistant-templates" { } ''
          ${python}/bin/python3 ${./ha-templates-check.py} ${configuration} ${lib.escapeShellArgs dashboards}
          touch $out
        '';
      # What corehub's vacation readiness report says (Plan 15, 15.8 and
      # 15.10): the right problems for each phase, and every door and window
      # contact reaching the list -- the report is the one thing between the
      # owner and leaving the house open for a week.
      vacation-readiness =
        let
          python = pkgs.python3.withPackages (ps: [
            ps.jinja2
            ps.pyyaml
          ]);
          configuration =
            self.nixosConfigurations.corehub.config.environment.etc."home-assistant/configuration.yaml".source;
        in
        pkgs.runCommand "vacation-readiness" { } ''
          ${python}/bin/python3 ${./vacation-readiness-check.py} ${configuration}
          touch $out
        '';
      # corehub's presence simulation (Plan 15, 15.7) draws a plan for each
      # weekday that looks like the owner's day: in its windows, dark at noon
      # on workdays, everything off by midnight, and never the same twice.
      presence-simulation =
        let
          python = pkgs.python3.withPackages (ps: [ ps.jinja2 ]);
          spec = pkgs.writeText "presence-simulation.json" (
            builtins.toJSON self.nixosConfigurations.corehub.config.homeAutomation.presenceSimulation
          );
        in
        pkgs.runCommand "presence-simulation" { } ''
          ${python}/bin/python3 ${./presence-simulation-check.py} ${spec}
          touch $out
        '';
      # corehub's Home Assistant is US customary with temperatures in Celsius
      # (hosts/linux/corehub/home-automation/home-assistant.nix): its patched
      # US_CUSTOMARY_SYSTEM must say Celsius, and nothing else may move.
      home-assistant-unit-system =
        let
          inherit (self.nixosConfigurations.corehub.config.services.home-assistant) package;
          # Home Assistant is an application, which withPackages leaves out.
          python = package.python3Packages.python.withPackages (_: package.dependencies);
        in
        pkgs.runCommand "home-assistant-unit-system" { } ''
          PYTHONPATH=${package}/${python.sitePackages} ${python}/bin/python3 - <<'EOF'
          from homeassistant.const import (
              UnitOfLength, UnitOfMass, UnitOfPressure, UnitOfSpeed,
              UnitOfTemperature, UnitOfVolume,
          )
          from homeassistant.util.unit_system import US_CUSTOMARY_SYSTEM, get_unit_system

          units = get_unit_system("us_customary")
          assert units is US_CUSTOMARY_SYSTEM, "us_customary is not US_CUSTOMARY_SYSTEM"
          expected = {
              "temperature_unit": UnitOfTemperature.CELSIUS,
              "length_unit": UnitOfLength.MILES,
              "mass_unit": UnitOfMass.POUNDS,
              "pressure_unit": UnitOfPressure.PSI,
              "volume_unit": UnitOfVolume.GALLONS,
              "wind_speed_unit": UnitOfSpeed.MILES_PER_HOUR,
          }
          wrong = {k: getattr(units, k) for k, v in expected.items() if getattr(units, k) != v}
          assert not wrong, f"us_customary units not as patched: {wrong}"
          assert units.temperature(68, UnitOfTemperature.FAHRENHEIT) == 20
          print("us_customary:", units.as_dict())
          EOF
          touch $out
        '';
      # The planning and validation of modules/services/zwave-js-associations,
      # which decide every change it makes to a device.
      zwave-js-associations =
        let
          python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
        in
        pkgs.runCommand "zwave-js-associations-test" { } ''
          cp ${../../modules/services/zwave-js-associations/associations.py} associations.py
          cp ${../../modules/services/zwave-js-associations/test_associations.py} test_associations.py
          ${python}/bin/python3 -m unittest -v test_associations 2>&1
          touch $out
        '';
      # The planning and validation of modules/services/zwave-js-lock-codes,
      # which decide every change it makes to a lock. A wrong answer there is
      # a door that will not open, or one that still opens for a code that was
      # meant to be gone, so this is the check that matters most in that
      # module.
      zwave-js-lock-codes =
        let
          python = pkgs.python3.withPackages (ps: [ ps.websockets ]);
        in
        pkgs.runCommand "zwave-js-lock-codes-test" { } ''
          cp ${../../modules/services/zwave-js-lock-codes/lock_codes.py} lock_codes.py
          cp ${../../modules/services/zwave-js-lock-codes/test_lock_codes.py} test_lock_codes.py
          ${python}/bin/python3 -m unittest -v test_lock_codes 2>&1
          touch $out
        '';
      # nvrhub's house watchdog (hosts/linux/nvrhub/house-watchdog), built
      # with nvrhub's nixpkgs.
      house-watchdog = self.nixosConfigurations.nvrhub.pkgs.testers.runNixOSTest {
        imports = [ ../../hosts/linux/nvrhub/house-watchdog/test.nix ];
      };
      # fredvps's FreeRADIUS + daloRADIUS (hosts/linux/fredvps/radius), built
      # with fredvps's nixpkgs.
      fredvps-radius = self.nixosConfigurations.fredvps.pkgs.testers.runNixOSTest {
        imports = [ ../../hosts/linux/fredvps/radius/test.nix ];
      };
    }
    // import ./channel-checks.nix {
      inherit
        pkgs
        lib
        self
        inputs
        ;
    }
  );
}
