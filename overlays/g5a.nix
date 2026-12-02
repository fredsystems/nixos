# g5a (https://github.com/gengwg/g5a) -- a read-only terminal UI for live
# Grafana dashboards. Not in nixpkgs.
#
# Built from source with buildGoModule rather than wrapping upstream's
# prebuilt release tarballs, so it works on every platform nixpkgs' Go does.
# Upstream tags releases as `g5a-vX.Y.Z`; the pin stores the bare X.Y.Z.
#
# The pin (version, source hash, Go module vendorHash) lives in g5a.json;
# scripts/update-g5a.sh rewrites it from upstream's latest GitHub release and
# update-g5a.yaml runs that daily.
#
# Usage in overlays/default.nix:
#   g5a = final.callPackage ./g5a.nix { };
{
  lib,
  buildGoModule,
  fetchFromGitHub,
}:
let
  pin = lib.importJSON ./g5a.json;
in
buildGoModule {
  pname = "g5a";
  inherit (pin) version vendorHash;

  src = fetchFromGitHub {
    owner = "gengwg";
    repo = "g5a";
    tag = "g5a-v${pin.version}";
    inherit (pin) hash;
  };

  subPackages = [ "cmd/g5a" ];

  # subPackages also limits buildGoModule's default checkPhase to cmd/g5a,
  # which would skip the grafana and grafanatui suites. Run the whole unit
  # suite, as upstream's `make test` does. The integration tests sit behind
  # the `integration` build tag (they need Docker), so they stay out.
  checkPhase = ''
    runHook preCheck
    go test -p "$NIX_BUILD_CORES" ./...
    runHook postCheck
  '';

  # Same flags as upstream's scripts/build-release.sh.
  ldflags = [
    "-s"
    "-w"
    "-X main.version=v${pin.version}"
  ];

  meta = {
    description = "Read-only Grafana dashboard TUI with responsive grids, variables and live queries";
    homepage = "https://github.com/gengwg/g5a";
    changelog = "https://github.com/gengwg/g5a/releases/tag/g5a-v${pin.version}";
    license = lib.licenses.mit;
    mainProgram = "g5a";
  };
}
