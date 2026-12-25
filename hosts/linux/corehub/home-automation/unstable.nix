# Home Assistant from nixos-unstable, on this stable-channel host.
#
# The owner needs fixes newer than the stable channel's Home Assistant
# (2026-11-26: a map tile fix from August). The module is swapped too, not
# just the package, because the two have diverged: from 2026.11 Home
# Assistant imports `http:` from YAML once and then ignores it, and stable's
# module always renders that section, which would leave a standing repair
# issue. The HTTP settings are the reconciler's job instead; see `http` in
# modules/services/home-assistant-reconciler.
#
# Everything Python-side comes from the same nixpkgs, so set custom
# components from `unstable` too (./home-assistant.nix does).
#
# Also imported by the reconciler's VM test (flake/dev/checks.nix), so it
# exercises the Home Assistant deployed here.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}:
let
  # An instance created here, rather than by flake/lib/mk-system.nix, starts
  # with no overlays and no nixpkgs config at all. Without the overlays, a
  # fix that unbreaks `pkgs.foo` for every other host silently misses the
  # unstable packages taken from here and this host fails to build on the
  # unfixed derivation -- which is how zwave-js-server broke on the
  # nixpkgs-nodejs-26-zwave-js-server fix.
  #
  # Both are taken from `pkgs` rather than restated, so this instance
  # differs from it in the tree it comes from and in nothing else, and a new
  # entry in mk-system.nix's overlay list cannot leave it behind.
  #
  # From `pkgs`, not `config.nixpkgs.*`: the option records what the module
  # system was asked to build, while `pkgs.overlays` is what the package set
  # in use was actually built with. The two diverge when a set is handed in
  # from outside the module system -- which matters here, because this file
  # is also imported into the reconciler's VM test nodes
  # (flake/dev/checks.nix). scripts/check-nixpkgs-instances.sh enforces that
  # shape for every package-set instance under hosts/ and modules/.
  unstable = import inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays config;
  };
in
{
  disabledModules = [ "services/home-automation/home-assistant.nix" ];
  imports = [ "${inputs.nixpkgs}/nixos/modules/services/home-automation/home-assistant.nix" ];

  options.services.home-assistant = {
    unstablePkgs = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      default = unstable;
      defaultText = lib.literalExpression "import inputs.nixpkgs { }";
      description = "The unstable package set Home Assistant and its custom components come from.";
    };

    # So a module can patch Home Assistant without owning `package`.
    pythonOverrides = lib.mkOption {
      type = lib.types.listOf (lib.types.functionTo (lib.types.functionTo lib.types.raw));
      default = [ ];
      example = lib.literalExpression "[ (final: prev: { foo = prev.foo.overridePythonAttrs { }; }) ]";
      description = ''
        Overlays on Home Assistant's Python package set, applied after
        nixpkgs' own, so its components' dependencies can be patched.
      '';
    };

    patches = lib.mkOption {
      type = lib.types.listOf lib.types.path;
      default = [ ];
      description = "Patches to Home Assistant's own source.";
    };
  };

  config = {
    services.home-assistant.package =
      let
        cfg = config.services.home-assistant;
      in
      (unstable.home-assistant.override {
        packageOverrides = lib.composeManyExtensions cfg.pythonOverrides;
      }).overrideAttrs
        (old: {
          patches = (old.patches or [ ]) ++ cfg.patches;
          # As the module's own default: the install check runs the whole test
          # suite.
          doInstallCheck = false;
        });

  };
}
