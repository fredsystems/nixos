# Nixpkgs overlays applied to all systems.
#
# This file is a standard nixpkgs overlay (final: prev: { ... }) and is
# imported directly by flake/lib/mk-system.nix and
# flake/lib/mk-darwin-system.nix via nixpkgs.overlays.
#
# To add overlays, create a new file next to this one and add it here as
# a callPackage entry, e.g.:
#
#   my-package = final.callPackage ./my-package.nix { };
#
# Each standalone overlay file should follow the callPackage convention:
#
#   { someDep, anotherDep, ... }:
#   derivation ...

final: prev: {
  # Apple's SF / New York families, vendored rather than pulled from the
  # apple-fonts flake input. See overlays/apple-fonts.nix for why (short
  # version: Apple mutates the dmg URLs in place, which breaks *evaluation*
  # when they are flake inputs but is harmless for a fetchurl FOD).
  apple-fonts = final.callPackage ./apple-fonts.nix { };

  # Raise attic's hardcoded 500-chunk-per-GC-pass SQLite limit. See
  # overlays/attic-server.nix for the full rationale and the revert
  # condition (FIXME id: attic-gc-sqlite-chunk-limit).
  attic-server = final.callPackage ./attic-server.nix {
    inherit (prev) attic-server;
  };

  # g5a Grafana dashboard TUI. Not in nixpkgs; pinned in overlays/g5a.json
  # and bumped daily by update-g5a.yaml.
  g5a = final.callPackage ./g5a.nix { };

  # nixpkgs' updater broke when the MultiViewer API stopped returning
  # download ids, leaving it stuck at 2.8.4. Pinned in
  # overlays/multiviewer-for-f1.json and bumped daily by
  # update-multiviewer.yaml; defers to nixpkgs once it catches up.
  multiviewer-for-f1 = final.callPackage ./multiviewer-for-f1.nix {
    inherit (prev) multiviewer-for-f1;
  };

  # SyncClipboard desktop client. Upstream ships an AppImage only and it is
  # not in nixpkgs; see overlays/syncclipboard.nix for the ICU caveat.
  syncclipboard = final.callPackage ./syncclipboard.nix { };

  # Task Manager TMOG. Closed source and not in nixpkgs; pinned in
  # overlays/tmog.json and bumped daily by update-tmog.yaml.
  tmog = final.callPackage ./tmog.nix { };

  # `direnv`'s checkPhase runs `make test-go test-bash test-fish test-zsh`.
  # On darwin, the fish test suite hangs indefinitely (CI hits the 6h max
  # execution time with no output).  Tracked upstream:
  # https://github.com/NixOS/nixpkgs/issues/507531 (still open).  The related
  # zsh sigsuspend issue (#513543) is fixed in our pinned nixpkgs, but the
  # fish hang appears to be a separate codesign/sigsuspend interaction
  # (see also #208951).  Disable the check phase on darwin only; Linux still
  # runs the full test suite.
  direnv =
    if prev.stdenv.hostPlatform.isDarwin then
      prev.direnv.overrideAttrs (_: {
        doCheck = false;
      })
    else
      prev.direnv;

  # FIXME(toybox-0.8.15-darwin-readahead): WORKAROUND, not a fix.
  #
  # toybox 0.8.15 switched `readahead` to posix_fadvise(POSIX_FADV_WILLNEED)
  # (landley/toybox@9bd9d7dad5), which macOS does not provide, so the
  # Darwin build fails in toys/other/readahead.c.  Fixed upstream in
  # https://github.com/landley/toybox/commit/6a0c0ef5ee by dropping
  # CONFIG_READAHEAD from scripts/macos_miniconfig (which nixpkgs'
  # `make macos_defconfig` reads), but that landed after the 0.8.15 tag.
  # We apply the same one-line change here.  `extraConfig` cannot do this:
  # nixpkgs prepends it, so the generated CONFIG_READAHEAD=y would win.
  #
  # Darwin-only so the Linux toybox derivation is untouched.
  #
  # Revert: once nixpkgs ships toybox >= 0.8.16, delete this override and
  # FIXME.  See .github/workflows/track-upstream-fixes.yaml.
  toybox =
    if prev.stdenv.hostPlatform.isDarwin then
      prev.toybox.overrideAttrs (old: {
        # Leading newline: nixpkgs' postPatch ("patchShebangs .") has no
        # trailing newline, so plain concatenation would fuse the commands.
        postPatch = (old.postPatch or "") + ''

          sed -i '/^CONFIG_READAHEAD=y$/d' scripts/macos_miniconfig
        '';
      })
    else
      prev.toybox;

  # FIXME(noctalia-4722-temperature-unit): WORKAROUND, not a fix.
  #
  # Noctalia only exposes `[weather] unit = "metric" | "imperial"`, which
  # drives temperature, wind speed and elevation together. The UK (and
  # similar locales) uses Celsius for temperature but mph for wind speed, so
  # no `unit` value matches local convention. Upstream feature request:
  # https://github.com/noctalia-dev/noctalia/issues/4722 (open, no PR yet).
  #
  # Adds an optional `[weather] temperature_unit = "auto" | "celsius" |
  # "fahrenheit"` config key (default "auto", preserving the existing
  # unit-follows-everything behaviour) that overrides ONLY the temperature
  # display; `unit` still governs wind speed and elevation. Covers the
  # config schema, WeatherService::displayTemperature() /
  # displayTemperatureUnit(), the settings UI entry and its English
  # strings -- see overlays/noctalia-temperature-unit.patch.
  # features/desktop/environments/modules/noctalia/default.nix sets
  # `unit = "imperial"; temperature_unit = "celsius";` to get Celsius
  # temperatures with mph wind and ft elevation.
  #
  # Revert: once #4722 lands upstream (as this patch or an equivalent),
  # delete this override and the FIXME, and confirm the generated
  # config.toml still produces Celsius temperatures with mph wind/ft
  # elevation (with `temperature_unit` dropped from the noctalia module's
  # settings, or kept if upstream's key matches). See
  # .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  #
  # FIXME(noctalia-brightness-test-deadline): WORKAROUND, not a fix. A
  # SECOND, unrelated reason this attribute exists -- see the entry above
  # for the temperature-unit patch.
  #
  # tests/brightness_service_test.cpp's fixture gives every wait 2500ms
  # (`waitFor`'s default), which is a wall-clock deadline on a machine the
  # test does not control. On a loaded builder that is not enough:
  # `checkScheduleWaitsForResolvedCoordinates` failed in CI at line 555
  # waiting for the first scheduled `setvcp`, with the log showing the
  # simulated display being discovered at 2.51s -- just past the deadline.
  # The service's own ddcutil timeouts are 15s/10s/8s and the fixture
  # allows only three discovery retries, so the slack is all on the test's
  # side.
  #
  # We are the only ones who run these tests: Hydra built plain
  # noctalia-5.8.0 fine, but the temperature-unit patch above changes our
  # derivation, so we cannot substitute that build and compile (and test)
  # it ourselves on every bump that touches its dependencies.
  #
  # Raising the DEFAULT deadline cannot mask a real regression: a write
  # that never happens still fails the check, just later, and the negative
  # assertions ("no write in this window") come from `observe()`, which
  # passes its own explicit duration and is untouched. The cost is that a
  # genuine failure now takes 30s to report instead of 2.5s.
  #
  # Revert: once the fixture derives its deadline from something other than
  # wall-clock patience (or upstream drops the vendored-timing assumption),
  # delete this postPatch and the FIXME, and confirm the suite passes on a
  # busy machine. See .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  noctalia = prev.noctalia.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./noctalia-temperature-unit.patch ];

    postPatch = (old.postPatch or "") + ''
      substituteInPlace tests/brightness_service_test.cpp \
        --replace-fail 'std::chrono::milliseconds timeout = 2500ms' \
          'std::chrono::milliseconds timeout = 30000ms'
    '';
  });

  # sbomnix source patches.  (The deriver-recovery patch that used to live
  # here, FIXME(sbomnix-substituted-deriver-drop), was retired at 1.9.0:
  # upstream now keeps substituted paths itself, and an unpatched 1.9.0
  # covers the same 88% of sdrhub's closure, component for component, as
  # one carrying the patch.  See its entry in
  # .github/tracked-upstream-fixes.json.)
  #
  # FIXME(sbomnix-pinned-version-cpe-drop): WORKAROUND, not a fix.
  #
  # sbomnix attaches nixpkgs metadata only when a component's output or
  # derivation path is byte-identical to the one the nixpkgs attribute
  # evaluates to.  When a closure pins a different version than the attr
  # currently builds, nothing matches and the component is emitted with
  # no CPE -- which makes it invisible to grype and reads as "no known
  # vulnerabilities" rather than "never checked".
  #
  # This was hiding most of the fleet.  Servers pinning linux 6.18.41
  # while `pkgs.linux` was 6.18.43 emitted the kernel with `cpe: null`
  # and scored ZERO kernel CVEs, while Daytona (whose kernel matched its
  # attr) scored 74.  A newer kernel looking cleaner than an older one is
  # the signature of this bug, not a security finding.
  #
  # The patch adds a lowest-priority pname fallback that carries over
  # only the CPE, retargeted to the version actually in the closure.
  # Still needed on 1.10.0 (1.9.0's new canonical-CPE mapping only covers
  # components it infers when metadata cannot be loaded at all): on sdrhub
  # it takes scannable components from 61 to 100, and restores CPEs for
  # glibc, openssl, bash, curl, xz, zlib, sqlite and the kernel.
  #
  # Revert: once sbomnix matches metadata for pinned versions itself (no
  # upstream issue filed yet), delete the patch and this FIXME.  See
  # .github/workflows/track-upstream-fixes.yaml.
  #
  # Only meaningful on Linux (cve-scan runs on the self-hosted Linux
  # runners); guarded to no-op on darwin.
  #
  # The patch is additionally version-gated to exactly 1.10.0, the version
  # it was last verified against.  Two reasons:
  #
  #   * `nixpkgs-stable` ships an older sbomnix whose tree predates the
  #     code the patch touches; applying it there fails the build.
  #     Nothing consumes the stable sbomnix today, so this is latent
  #     rather than broken -- but it would break the moment something
  #     did.
  #   * A patch that silently stops applying is worse than one that
  #     fails: the scan would keep running and quietly lose its CPEs.
  #
  # An exact-version gate means a bump drops the patch.  The
  # `sbomnix-patch-version` flake check (flake/dev/checks.nix) is meant to
  # catch that at eval time, and the scannable-component floor in
  # cve-scan.yaml at scan time.  On a bump: re-verify the patch against
  # the new tree, then move this bound.
  #
  # The bound was 1.8.0 until nixpkgs moved to 1.9.0, which silently
  # dropped both patches on main: the check above was not run by any
  # workflow, and the scan's floor (then 50) sat below the unpatched 61.
  # Re-verified at 1.9.0: the CPE patch applies with small offsets (each
  # hunk confirmed to land in the intended function), sbomnix's own test
  # suite passes with it, and an SBOM of sdrhub is identical with and
  # without the retired deriver patch.
  #
  # Re-verified at 1.10.0: package_meta.py is unchanged from 1.9.0, so the
  # path-only metadata match is still upstream.  The builder.py hunks only
  # moved; the patch was regenerated against 1.10.0 so it applies without
  # fuzz, and each hunk still lands in the intended function.
  sbomnixPatchedVersion = "1.10.0";

  sbomnix =
    if prev.stdenv.hostPlatform.isDarwin || prev.sbomnix.version != final.sbomnixPatchedVersion then
      prev.sbomnix
    else
      prev.sbomnix.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./sbomnix-recover-pinned-version-cpes.patch
        ];
      });

  # FIXME(nixpkgs-wezterm-clang23-cairo-sys): WORKAROUND, not a fix.
  #
  # wezterm vendors cairo through cairo-sys-rs 0.18.0, whose build script
  # compiles cairo's own C sources. nixpkgs' darwin clang moved to 23.1.7,
  # which makes -Wincompatible-pointer-types an error by default, and
  # cairo-image-source.c passes `pixman_image_t **` where `void **` is
  # expected (lines 89, 121 and 153), so the build dies in cc-rs. The
  # `-w` that cc-rs already passes does not help: these are errors, not
  # warnings. This re-downgrades exactly that diagnostic; NIX_CFLAGS_COMPILE
  # is appended by the cc wrapper, so it wins over cc-rs's own flags.
  #
  # Darwin-only: the Linux wezterm build does not compile this code with a
  # clang new enough to reject it.
  #
  # Nothing is filed upstream (neither nixpkgs, gtk-rs/gtk-rs-core nor
  # wezterm); the real fix is cairo-sys-rs vendoring a cairo that compiles
  # clean, or wezterm not vendoring cairo at all.
  #
  # Revert: once wezterm builds on darwin without it, delete this override
  # and the FIXME, and confirm `.#darwinConfigurations.Freds-Mac-Studio`
  # builds. See .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  wezterm =
    if prev.stdenv.hostPlatform.isDarwin then
      prev.wezterm.overrideAttrs (old: {
        NIX_CFLAGS_COMPILE = (old.NIX_CFLAGS_COMPILE or "") + " -Wno-error=incompatible-pointer-types";
      })
    else
      prev.wezterm;

  # FIXME(nixpkgs-nodejs-26-zwave-js-server): WORKAROUND, not a fix.
  #
  # nixpkgs moved the default `nodejs` from 24.22.3 to 26.15.1, and
  # zwave-js-server 3.13.0's `npm run build` dies under it with
  # "ReferenceError: require is not defined in ES module scope" from a
  # yargs entry point (`require('./build/index.cjs')`) -- Node 26 resolves
  # that ambiguous .js file as ESM where Node 24 resolved it as CommonJS.
  # The same source and npmDepsHash build cleanly on nodejs_24, which is
  # what this pins. zwave-js-server itself declares `engines: node >= 20`,
  # so this is a dependency's problem, not a deliberate upstream bound.
  #
  # `nodejs` is a top-level argument of buildNpmPackage (defaulted
  # per-call via `nodejs ? topLevelArgs.nodejs`), and the package does not
  # take it, so the builder is what gets overridden here.
  #
  # Only corehub builds this (services.zwave-js), where a Node 24 runtime
  # is fine: Home Assistant talks to it over a websocket.
  #
  # Revert: once nixpkgs' zwave-js-server builds on the default nodejs
  # again -- upstream fixes the dependency, or nixpkgs pins the Node
  # version itself -- delete this override and the FIXME, and confirm
  # `.#nixosConfigurations.corehub.config.system.build.toplevel` still
  # builds. No upstream issue is filed yet. See
  # .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  zwave-js-server = prev.zwave-js-server.override {
    buildNpmPackage = prev.buildNpmPackage.override { nodejs = prev.nodejs_24; };
  };

  pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
    (pyFinal: pyPrev: {
      # FIXME(nixpkgs-607160-hid-parser-flit-core): WORKAROUND, not a fix.
      #
      # nixpkgs moved `flit-core` to 4.2.0, but hid-parser 0.1.0's
      # pyproject.toml still requires `flit_core >=3.2,<4`, so its
      # pypaBuildPhase fails with "Unmet dependencies ... found: 4.2.0".
      # That takes out solaar (hid-parser is a runtime dependency), and
      # with it Daytona's system-path and udev rules.
      #
      # nixpkgs keeps the 3.x series as `flit-core_3` for exactly this
      # case; building against it is what upstream's own fix,
      # https://github.com/NixOS/nixpkgs/pull/607160 ("hid-parser: pin to
      # flit-core_3, adopt"), does.
      #
      # Revert: once #607160 (or an equivalent) is in our pinned nixpkgs,
      # delete this override and the FIXME, and confirm solaar still
      # builds. See .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      hid-parser = pyPrev.hid-parser.overridePythonAttrs (_: {
        build-system = [ pyFinal.flit-core_3 ];
      });

      # FIXME(otel-contrib-5118-sqlalchemy-2-1): WORKAROUND, not a fix.
      #
      # nixpkgs ships sqlalchemy 2.1.10 but opentelemetry-instrumentation-
      # sqlalchemy 0.64b0, whose `_instruments` caps sqlalchemy at
      # "< 2.1.0". Every instrumentor call then raises DependencyConflict,
      # which fails 37 of its own tests and so breaks open-webui (maranello
      # and fredhub).
      #
      # Upstream widened the bound to the value used here -- issue
      # https://github.com/open-telemetry/opentelemetry-python-contrib/issues/5118,
      # closed as completed -- and released it in 0.67b0, which our pin has
      # not reached. Only the bound changes; the relaxed package then
      # passes its full test suite against sqlalchemy 2.1.10, which is the
      # evidence that 0.64b0's instrumentation code itself is compatible.
      #
      # Version-gated so a nixpkgs bump to >= 0.67b0 drops it on its own
      # rather than failing on a `--replace-fail` that no longer matches.
      #
      # Revert: once our pinned nixpkgs ships >= 0.67b0, delete this
      # override and the FIXME. See .github/tracked-upstream-fixes.json
      # and .github/workflows/track-upstream-fixes.yaml.
      # FIXME(chroma-pytest9-nodeid): WORKAROUND, not a fix.
      #
      # chromadb 1.5.9's own test suite does not run under pytest 9.2:
      # chromadb/test/conftest.py's pytest_itemcollected writes
      # `item._nodeid` to tag each test with a [single-region] /
      # [multi-region] suffix, and pytest 9 removed that private
      # attribute, so collection dies with "AttributeError: 'Function'
      # object has no attribute '_nodeid'" and the run ends in an
      # INTERNALERROR. open-webui depends on chromadb, so maranello and
      # fredhub cannot build.
      #
      # This is upstream's, not ours: plain `nixpkgs#python3Packages
      # .chromadb` at this revision fails identically, and no prebuilt
      # output for it exists on cache.nixos.org. Nothing is filed yet,
      # with chroma-core/chroma or nixpkgs.
      #
      # The suffixing is cosmetic, so the two writes become `pass`. Its
      # one real consequence is that nixpkgs' three `--deselect`s for
      # `test_add_{small,medium,large}[single-region]` stop matching, so
      # those names are added to disabledTests to keep them excluded.
      # --replace-fail means a chromadb bump that rewrites this hook
      # fails loudly here rather than silently dropping the workaround.
      #
      # Revert: once chromadb's conftest works under pytest 9, delete this
      # override and the FIXME, and confirm the package builds with its
      # tests enabled. See .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      chromadb = pyPrev.chromadb.overridePythonAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace chromadb/test/conftest.py \
            --replace-fail 'item._nodeid = f"{item._nodeid}{suffix}"' pass \
            --replace-fail 'item._nodeid = f"{item._nodeid}[single-region]"' pass
        '';
        disabledTests = (old.disabledTests or [ ]) ++ [
          "test_add_small"
          "test_add_medium"
          "test_add_large"
        ];
      });

      # FIXME(otel-contrib-5000-starlette-native-telemetry): WORKAROUND, not
      # a fix.
      #
      # starlette 1.x emits its own OpenTelemetry spans, so with nixpkgs'
      # starlette 1.10.0 and fastapi 0.162.0 the instrumentation's span
      # counts no longer match what its tests assert: 7 of 105 fail with
      # "AssertionError: 7 != 3" and the like, including
      # `test_no_instrumentation` ("4 != 0" -- spans exist with the
      # instrumentation switched off entirely, which is the native
      # telemetry). That breaks open-webui (maranello and fredhub).
      #
      # The co-existence problem is upstream's, tracked in
      # https://github.com/open-telemetry/opentelemetry-python-contrib/issues/5000,
      # and is still unresolved on 0.67b2, so this is not something a
      # nixpkgs bump of the package fixes. Only the three affected test
      # names are skipped (the other 98 still run); the instrumentation
      # code is untouched.
      #
      # Revert: once #5000 lands and nixpkgs ships a release carrying it,
      # delete this override and the FIXME, and confirm the test suite
      # passes against the pinned starlette. See
      # .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      opentelemetry-instrumentation-fastapi =
        pyPrev.opentelemetry-instrumentation-fastapi.overridePythonAttrs
          (old: {
            disabledTests = (old.disabledTests or [ ]) ++ [
              "test_sub_app_fastapi_call"
              "test_uninstrument_app"
              "test_no_instrumentation"
            ];
          });

      opentelemetry-instrumentation-sqlalchemy =
        if prev.lib.versionAtLeast pyPrev.opentelemetry-instrumentation-sqlalchemy.version "0.67b0" then
          pyPrev.opentelemetry-instrumentation-sqlalchemy
        else
          pyPrev.opentelemetry-instrumentation-sqlalchemy.overridePythonAttrs (old: {
            postPatch = (old.postPatch or "") + ''
              substituteInPlace src/opentelemetry/instrumentation/sqlalchemy/package.py \
                --replace-fail '"sqlalchemy >= 1.0.0, < 2.1.0"' '"sqlalchemy >= 1.4.3, < 2.2.0"'
            '';
          });
    })
  ];

  # Shadow the deprecated top-level `pkgs.hostPlatform` warnAlias (added
  # 2025-10-28 in nixpkgs aliases.nix) with the real value so that packages
  # which still reference `pkgs.hostPlatform` (e.g. the Flutter build
  # infrastructure used by yubioath-flutter) don't fire
  # "'hostPlatform' has been renamed to/replaced by 'stdenv.hostPlatform'"
  # evaluation warnings.  CI treats warnings as errors so this is
  # build-critical.  Mirrors the `withShadowedSystem` pattern in
  # flake/deployment/colmena.nix for the analogous `pkgs.system` alias.
  inherit (final.stdenv) hostPlatform;
}
