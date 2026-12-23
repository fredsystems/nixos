# myqcloud, the myQ cloud API client ./package.nix's integration is built
# against. Up to 0.2.27 the integration vendored it into its release asset
# (_vendor/myqcloud); from 0.2.28 it is a real requirement instead, so it is
# packaged here.
#
# It is neither in nixpkgs nor on PyPI: the integration's manifest.json
# requires it straight from a commit of bvdcode/myqcloud, and a release can
# move that commit (0.2.31 did). Nothing about the source is hand-maintained
# here for that reason -- scripts/update-ha-component.sh reads the commit the
# new release's manifest names and records it, resolved, in ./pin.json. Both
# therefore move in the one automated bump.
{
  lib,
  buildPythonPackage,
  fetchFromGitHub,
  setuptools,
  setuptools-scm,
  aiohttp,
  firebase-messaging,
  protobuf,
}:
let
  pin = (lib.importJSON ./pin.json).gitRequirements.myqcloud;
in
buildPythonPackage {
  pname = "myqcloud";
  version = "0-unstable-${pin.date}";
  pyproject = true;

  src = fetchFromGitHub {
    inherit (pin)
      owner
      repo
      rev
      hash
      ;
  };

  # setuptools-scm takes the version from a git tag, and the repository has
  # none, so it has to be told one. The integration's requirement pins a
  # commit and carries no version specifier, so the manifest check does not
  # read it.
  env.SETUPTOOLS_SCM_PRETEND_VERSION = "0.0.0";

  build-system = [
    setuptools
    setuptools-scm
  ];

  dependencies = [
    aiohttp
    firebase-messaging
    protobuf
  ];

  pythonImportsCheck = [ "myqcloud" ];

  meta = {
    description = "Async Python client for myQ garage doors, gates, lights and cameras";
    homepage = "https://github.com/bvdcode/myqcloud";
    license = lib.licenses.mit;
  };
}
