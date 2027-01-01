# How corehub packages a Home Assistant custom integration that nixpkgs does
# not carry (./alarmdotcom, ./anker_solix, ./myq): pinned by its pin.json
# (repo, version, the tag's prefix when it is not "v",
# hash, and optionally the release asset to build from), which scripts/update-ha-component.sh and
# .github/workflows/update-ha-components.yaml keep current through reviewed
# PRs.
#
# Its Python requirements come from the nixpkgs Home Assistant is built from,
# never pip. The manifest check fails the build when one no longer satisfies
# manifest.json, and the install check imports every module, so a missing or
# renamed dependency fails here rather than on corehub.
#
# A pin also records the release's manifest requirements, and resolves any
# that name a git commit into `gitRequirements`, so a package built for one
# (./myq/myqcloud.nix) moves in the same automated bump. An exact PyPI pin is
# resolved likewise, for the packages that have an entry in the pin's
# `pypiRequirements` because they are built here (./myq/tendcam.nix). See
# scripts/update-ha-component.sh.
{
  lib,
  fetchFromGitHub,
  fetchzip,
  buildHomeAssistantComponent,
  home-assistant,
}:
{
  pinFile,
  domain,
  dependencies ? [ ],
  ignoreVersionRequirement ? [ ],
  meta,
}:
let
  pin = lib.importJSON pinFile;
  owner = lib.head (lib.splitString "/" pin.repo);
  repo = lib.last (lib.splitString "/" pin.repo);

  # Most projects tag a release "v<version>", which is the default. A project
  # that tags the bare version (thomluther/ha-anker-solix: "3.9.2.1") says so
  # with `tagPrefix` in its pin, since the tag is what both the source fetch
  # and the release-asset URL are built from. scripts/update-ha-component.sh
  # reads the same field, so a bump keeps using the project's own form.
  tag = "${pin.tagPrefix or "v"}${pin.version}";
in
buildHomeAssistantComponent {
  inherit
    owner
    domain
    dependencies
    ignoreVersionRequirement
    meta
    ;
  inherit (pin) version;

  # By default the release tag's source. A pin with an `asset` builds from
  # that release asset instead, for projects whose tag is not what they ship
  # (myq bundles its gitignored _vendor/ library only into the release zip).
  # The asset is the integration directory itself, manifest.json at its root,
  # which buildHomeAssistantComponent's installPhase accepts as is.
  src =
    if pin ? asset then
      fetchzip {
        url = "https://github.com/${pin.repo}/releases/download/${tag}/${pin.asset}";
        stripRoot = false;
        inherit (pin) hash;
      }
    else
      fetchFromGitHub {
        inherit owner repo tag;
        inherit (pin) hash;
      };

  # Import every module with Home Assistant and the dependencies, as Home
  # Assistant would when loading the integration. A hook, not
  # installCheckPhase: defining that switches off the manifest check.
  doInstallCheck = true;
  nativeInstallCheckInputs = [ home-assistant.python3Packages.homeassistant ];
  postInstallCheck = ''
    PYTHONPATH="$out:$PYTHONPATH" python3 - <<'EOF'
    import importlib
    import pkgutil

    import custom_components.${domain} as integration

    modules = [integration.__name__] + [
        m.name
        for m in pkgutil.walk_packages(integration.__path__, integration.__name__ + ".")
    ]
    for name in modules:
        importlib.import_module(name)
    print(f"imported {len(modules)} modules")
    EOF
  '';
}
