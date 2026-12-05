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

  cider3 = final.callPackage ./cider.nix { };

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

  # FIXME(nixpkgs-590129-bluebubbles-ffmpeg-kit): WORKAROUND, not a fix.
  #
  # bluebubbles 2.1.1 bundles ffmpeg-kit from a GitHub release asset that
  # upstream re-uploaded on 2026-11-17, so nixpkgs' pinned hash no longer
  # matches and the build fails with a hash mismatch. This points the build
  # at the re-uploaded archive, with the hash from
  # https://github.com/NixOS/nixpkgs/pull/590129 (bluebubbles 2.1.1 -> 2.1.6),
  # which carries the same fix.
  #
  # Only applied to exactly 2.1.1 on x86_64 (the only platform nixpkgs uses
  # the archive on), so a nixpkgs bump falls through to nixpkgs' own package.
  #
  # Revert: once nixpkgs ships bluebubbles >= 2.1.6, delete the
  # `withFfmpegKit` override and this FIXME. See
  # .github/workflows/track-upstream-fixes.yaml.
  #
  # FIXME(nixpkgs-244096e-flutter-wrapper-out): WORKAROUND, not a fix.
  #
  # Since nixpkgs 3650b5b0e867, extraWrapProgramArgs reaches wrapProgram
  # without eval, so bluebubbles' "$out/app/bluebubbles/lib" lands in the
  # wrapper as the literal text $out. LD_LIBRARY_PATH then points nowhere,
  # the Dart code cannot dlopen libobjectbox.so, and the app exits at startup
  # with "Failed to load ObjectBox library". Same change as
  # https://github.com/NixOS/nixpkgs/commit/244096e7dcba70c3a2e98fd12ab493b1ad88764e
  # (placeholder "out"), which our pin does not have yet. Applied whatever the
  # version: once the pin has that commit, it sets the same value.
  #
  # Revert: once our nixpkgs pin contains 244096e7dc, delete the
  # extraWrapProgramArgs override and this FIXME.
  bluebubbles =
    let
      withFfmpegKit =
        if prev.bluebubbles.version == "2.1.1" && prev.stdenv.hostPlatform.isx86_64 then
          prev.bluebubbles.overrideAttrs (old: {
            env = old.env // {
              FFMPEGKIT_LOCAL_DIR = "${
                prev.fetchzip {
                  name = "ffmpeg-kit-linux-x86_64-min-8.1.2";
                  url = "https://github.com/sk3llo/ffmpeg_kit_flutter/releases/download/8.1.2-min/ffmpeg-kit-linux-x86_64-min-8.1.2.tar.gz";
                  hash = "sha256-O5hDf12HfUzKxemp1IIuWTYd48rdPYEIIbUSP0gVRcU=";
                  stripRoot = false;
                }
              }/ffmpeg-kit";
            };
          })
        else
          prev.bluebubbles;
    in
    withFfmpegKit.overrideAttrs (_: {
      extraWrapProgramArgs = [
        "--prefix"
        "LD_LIBRARY_PATH"
        ":"
        "${placeholder "out"}/app/bluebubbles/lib"
      ];
    });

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
  noctalia = prev.noctalia.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./noctalia-temperature-unit.patch ];
  });

  # FIXME(nixpkgs-596428-discord-new-updater): WORKAROUND, not a fix.
  #
  # Discord's new updater ignores the settings.json keys nixpkgs'
  # disable-breaking-updates.py writes, so the client dies on launch with
  # "Cannot find module 'discord_desktop_core'"
  # (https://github.com/NixOS/nixpkgs/issues/587050).  This mirrors
  # https://github.com/NixOS/nixpkgs/pull/596428 (unmerged, commit
  # 786030c5e0) on the unwrapped package: drop the disable-breaking-updates
  # / stage-modules / stdout-redirect wrapper flags and instead set
  # `disableUpdater` and `localModulesRoot` in resources/build_info.json at
  # build time.  One deliberate deviation: the PR also deletes the
  # `--add-flags commandLineArgs` line, which would make that argument a
  # silent no-op, so it is kept.  Done with overrideAttrs rather than
  # callPackage on a patched copy of the recipe, which would be
  # import-from-derivation.
  #
  # Wrapped in makeOverridable so `discord.override { withVencord = true; }`
  # (and the package's own passthru.tests) still work: each override builds
  # the unwrapped package from its own arguments, then patches that.
  #
  # Linux-only (darwin installs Discord from homebrew).  Self-disables once
  # upstream's postInstall already sets `disableUpdater`, and throws if the
  # wrapper flags it removes change shape, so it can never silently no-op.
  #
  # Revert: once #596428 (or an equivalent) is in our unstable pin, delete
  # this override and FIXME.  See .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  discord =
    let
      inherit (prev) lib;
      withNewUpdater =
        args:
        let
          base = prev.discord.override args;
          unwrapped = base.unwrappedDiscord;
          disableUpdates = args.disableUpdates or true;
          updaterFlags = lib.concatMapStrings (flag: "    ${flag} \\\n") (
            lib.optional disableUpdates "--run ${lib.getExe unwrapped.disableBreakingUpdates}"
            ++ [
              ''--run "${unwrapped.stageModules} $out/opt/Discord/modules"''
              "--run '[ -t 1 ] || exec > /dev/null 2>&1'"
            ]
          );
          fixed = unwrapped.overrideAttrs (old: {
            nativeBuildInputs = old.nativeBuildInputs ++ [ final.jq ];
            installPhase =
              let
                stripped = lib.replaceStrings [ updaterFlags ] [ "" ] old.installPhase;
              in
              assert lib.assertMsg (stripped != old.installPhase)
                "FIXME(nixpkgs-596428-discord-new-updater): discord's wrapper flags changed upstream; re-check the overlay";
              stripped;
            postInstall =
              lib.optionalString disableUpdates ''
                for app in $out/opt/*/; do
                  jq --arg root "''${app}modules" '. + { disableUpdater: true, localModulesRoot: $root }' \
                    "$app/resources/build_info.json" > build_info.json
                  install -m444 build_info.json "$app/resources/build_info.json"
                done
              ''
              + old.postInstall;
          });
        in
        if
          !prev.stdenv.hostPlatform.isLinux
          || args ? unwrappedDiscord
          || lib.hasInfix "disableUpdater" (unwrapped.postInstall or "")
        then
          base
        else
          base.override (args // { unwrappedDiscord = fixed; });
    in
    lib.makeOverridable withNewUpdater { };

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
