# tendcam, the Tend camera client ./package.nix's integration uses for the
# opener camera's live stream. A requirement from 0.2.28, when the
# integration stopped vendoring its libraries into its release asset.
#
# Not in nixpkgs, so packaged here. The integration's manifest.json pins an
# exact version, so `version` must match what that manifest requires or the
# component's manifest check fails. Bump both together.
{
  lib,
  buildPythonPackage,
  fetchPypi,
  setuptools,
  setuptools-scm,
  aiohttp,
  cryptography,
}:
buildPythonPackage rec {
  pname = "tendcam";
  version = "1.0.0";
  pyproject = true;

  src = fetchPypi {
    inherit pname version;
    hash = "sha256-dmRUpgwTUJv47IzpOfpTy1Jqsz7uBD+DvdKHa3yz4L0=";
  };

  build-system = [
    setuptools
    setuptools-scm
  ];

  dependencies = [
    aiohttp
    cryptography
  ];

  pythonImportsCheck = [ "tendcam" ];

  meta = {
    description = "Async Python client for live video and two-way audio on Tend TC cameras";
    homepage = "https://github.com/bvdcode/tendcam";
    license = lib.licenses.mit;
  };
}
