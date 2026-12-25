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
  ...
}:
let
  # overlays/default.nix is where this repo carries its fixes for broken
  # nixpkgs builds, and an instance created here (rather than by
  # flake/lib/mk-system.nix) starts with no overlays at all. Without it, a
  # fix that unbreaks `pkgs.foo` for every other host silently misses the
  # unstable packages taken from here, and the host fails to build on the
  # unfixed derivation -- which is how zwave-js-server broke on the
  # nixpkgs-nodejs-26-zwave-js-server fix. The other overlays mk-system.nix
  # adds are inputs' own, not fixes, so only this one is needed.
  unstable = import inputs.nixpkgs {
    inherit (config.nixpkgs.hostPlatform) system;
    overlays = [ (import ../../../../overlays/default.nix) ];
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
