# myqcloud, the myQ cloud API client ./package.nix's integration is built
# against. Up to 0.2.27 the integration vendored it into its release asset
# (_vendor/myqcloud); from 0.2.28 it is a real requirement instead, so it is
# packaged here.
#
# It is neither in nixpkgs nor on PyPI: the integration's manifest.json
# requires it straight from a commit of bvdcode/myqcloud, so `rev` must be the
# commit that manifest names. Bump both together.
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
buildPythonPackage {
  pname = "myqcloud";
  version = "0-unstable-2026-12-23";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "bvdcode";
    repo = "myqcloud";
    rev = "a6dbc72fd9d358757955f4c7289f51dd38ae10b8";
    hash = "sha256-ZxtIN8S+77dGwTQMxXQ0PVzuSRig9donHEPR2U+H/5s=";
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
