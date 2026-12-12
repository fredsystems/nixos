{
  stdenvNoCC,
  fetchFromGitHub,
  fetchurl,
  runCommand,
}:
# daloRADIUS at the commit the old zabnatca.org host ran, plus the PEAR
# libraries it loads by include path. nixpkgs packages none of them; the old
# host had Ubuntu's php-db, php-mail and friends. These are their current
# PHP 8 releases.
let
  pear =
    map
      (
        { name, hash }:
        fetchurl {
          url = "https://download.pear.php.net/package/${name}.tgz";
          inherit hash;
        }
      )
      [
        {
          # Base class every other PEAR package extends.
          name = "PEAR-1.10.16";
          hash = "sha256-ZSaBh/IRhodq9QeK/z7H2Kj4VOougI/KFJRj7qTaLpE=";
        }
        {
          # The database layer every page uses (db_open.php).
          name = "DB-1.12.2";
          hash = "sha256-17rdNpuz/dCMyEPmrtAC2CSptuRNxEsolFJFIZlHyLQ=";
        }
        # The rest are only for e-mail notifications, which are off, but
        # notifications/common.php require_once's them, and a missing file is
        # fatal.
        {
          name = "Mail-2.0.0";
          hash = "sha256-BwAq9eYqgfweUziHwXqB7Xc7c9AjT4JDfxLJH3l9z/o=";
        }
        {
          name = "Mail_Mime-1.10.12";
          hash = "sha256-2krdQa4/pehESWL22IaQ5QAevTAAq/t5LIWg5BjcgtU=";
        }
        {
          name = "Net_SMTP-1.12.1";
          hash = "sha256-g3z54cPvitKQa0x96s49YwuFsaqWjunfZ9O6iKNnU0I=";
        }
        {
          name = "Net_Socket-1.2.2";
          hash = "sha256-H5cc8PgPpqe7vruGlZFyk+rt6XZoBxhBOEcXdjOkFok=";
        }
        {
          name = "Auth_SASL-1.2.0";
          hash = "sha256-bvpMAQMdjgTf3pGYjyaUs1BcJDNwRnJfWQzBqJow0lQ=";
        }
      ];

  # Each tarball is package.xml plus a <Name>-<version>/ tree; the trees merge
  # into one include_path root.
  pearLibs = runCommand "daloradius-pear-libs" { } ''
    mkdir -p $out
    for t in ${toString pear}; do
      tar -xzf "$t" -C "$TMPDIR"
    done
    for d in "$TMPDIR"/*/; do
      cp -r "$d". $out/
    done
  '';
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "daloradius";
  version = "0-unstable-2025-01-18";

  src = fetchFromGitHub {
    owner = "lirantal";
    repo = "daloradius";
    rev = "5d001a1179eef80660212ef6c20eb942a0e5ba53";
    hash = "sha256-Rt+TEMlpuKD74lofCWHs9krtkeAABf+n1C8Q4ukvdls=";
  };

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp -r app $out/

    # The operator UI rewrites its own config file, so it lives in state.
    ln -s /var/lib/daloradius/daloradius.conf.php \
      $out/app/common/includes/daloradius.conf.php
    runHook postInstall
  '';

  passthru = {
    inherit pearLibs;

    # daloRADIUS's own tables, for seeding an empty database, without the
    # stock operator (administrator / radius): on a public login page a
    # well-known default is an open door until real data is imported.
    schema = runCommand "daloradius-schema.sql" { } ''
      grep -v "^INSERT INTO \`operators\` VALUES" \
        ${finalAttrs.src}/contrib/db/mariadb-daloradius.sql > $out
    '';
  };
})
