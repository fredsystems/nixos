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
  lib,
  ...
}:
let
  # FIXME(home-assistant-2026.12.2-security): WORKAROUND, not a fix. Home
  # Assistant 2026.12.1 and earlier have a security issue (Nabu Casa turns
  # off remote access until 2026.12.2), and nixos-unstable is still on
  # 2026.12.1. This takes Home Assistant, its module and its custom
  # components from the nixpkgs master commit that merged 2026.12.2
  # (https://github.com/NixOS/nixpkgs/pull/600547). Once our `nixpkgs` pin
  # has 2026.12.2 or later, delete `hassNixpkgs`, take `inputs` as an
  # argument again, and use `inputs.nixpkgs` in its three places. Tracked in
  # .github/tracked-upstream-fixes.json, flagged by
  # .github/workflows/track-upstream-fixes.yaml.
  hassNixpkgs = builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/cc522ed5c14f19f3aa52a67cdf3d368beee02197.tar.gz";
    sha256 = "043ky3z5fqjbhmwv05w397inj73hsy44pyab4n4hdq4z1hhf8qgk";
  };
  unstable = import hassNixpkgs { inherit (config.nixpkgs.hostPlatform) system; };
in
{
  disabledModules = [ "services/home-automation/home-assistant.nix" ];
  imports = [ "${hassNixpkgs}/nixos/modules/services/home-automation/home-assistant.nix" ];

  options.services.home-assistant = {
    unstablePkgs = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      default = unstable;
      defaultText = lib.literalExpression "import hassNixpkgs { }";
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
