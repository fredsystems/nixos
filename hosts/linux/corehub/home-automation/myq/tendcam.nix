# tendcam, the Tend camera client ./package.nix's integration uses for the
# opener camera's live stream. A requirement from 0.2.28, when the
# integration stopped vendoring its libraries into its release asset.
#
# Not in nixpkgs, so packaged here. The integration's manifest.json pins an
# exact version, and a release can move it (0.2.37 did), so as with
# ./myqcloud.nix nothing about the source is hand-maintained here: ./pin.json
# has an entry for tendcam in `pypiRequirements`, which
# scripts/update-ha-component.sh moves to the version the manifest requires.
{
  lib,
  buildPythonPackage,
  fetchPypi,
  setuptools,
  setuptools-scm,
  aiohttp,
  cryptography,
}:
let
  pin = (lib.importJSON ./pin.json).pypiRequirements.tendcam;
in
buildPythonPackage rec {
  pname = "tendcam";
  inherit (pin) version;
  pyproject = true;

  src = fetchPypi {
    inherit pname version;
    inherit (pin) hash;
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
