{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  runCommand,
}:
# daloRADIUS at the release pinned in ./source.json, which
# scripts/update-daloradius.sh rewrites. Use the release tag, not master:
# master carries migrations no release has shipped yet. The tag's own
# version.php is not reliable either (2.4 reports "2.3"), so source.json's
# version is the one to trust.
let
  source = lib.importJSON ./source.json;
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "daloradius";
  inherit (source) version;

  src = fetchFromGitHub {
    owner = "lirantal";
    repo = "daloradius";
    inherit (source) rev hash;
  };

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    # contrib: config_read.php resolves its scripts relative to app/, and the
    # migrations are applied from here (./default.nix).
    cp -r app contrib $out/

    # The operator UI rewrites its own config file, so it lives in state.
    ln -s /var/lib/daloradius/daloradius.conf.php \
      $out/app/common/includes/daloradius.conf.php

    # fredvps's Devices report (./pages/rep-devices.php), linked under the
    # Reports sidebar's "Other reports". --replace-fail: a release that
    # reshapes that menu fails the build rather than hiding the page.
    install -m 0444 ${./pages/rep-devices.php} $out/app/operators/rep-devices.php
    substituteInPlace $out/app/operators/include/menu/sidebar/rep/default.php \
      --replace-fail '$descriptors2 = array();' \
        "\$descriptors2 = array();
    \$descriptors2[] = array( 'type' => 'link', 'label' => 'Devices', 'href' => 'rep-devices.php', 'icon' => 'phone', );"
    runHook postInstall
  '';

  passthru = {
    migrationsDir = "${finalAttrs.finalPackage}/contrib/db/migrations";

    # Applied after the migrations on every install; idempotent.
    indexScript = "${finalAttrs.finalPackage}/contrib/db/update-performance-indexes.sql";

    # daloRADIUS's own tables, for seeding an empty database, without the
    # stock operator (administrator / radius): on a public login page a
    # well-known default is an open door until real data is imported. Its
    # grant of every page to operator id 1 goes too, or the first operator
    # anyone creates would inherit it.
    #
    # The schema already contains every migration this release ships, so
    # they are recorded as applied; ./default.nix's migration service would
    # otherwise run them again on a fresh install.
    schema = runCommand "daloradius-schema.sql" { } ''
      awk '/^INSERT INTO `operators(_acl)?` / { skip = 1 }
           !skip { print }
           skip && /;[[:space:]]*$/ { skip = 0 }' \
        ${finalAttrs.src}/contrib/db/mariadb-daloradius.sql > $out
      if grep -qE "'administrator','radius'|^INSERT INTO .operators(_acl)?. " $out; then
        echo "a default operator or its grants survived in the seed schema" >&2
        exit 1
      fi
      cat ${finalAttrs.src}/contrib/db/mariadb-daloradius-dictionaries.sql >> $out

      cat ${./migrations-table.sql} >> $out
      for m in ${finalAttrs.src}/contrib/db/migrations/*.sql; do
        echo "INSERT INTO daloradius_migrations (name, sha256) VALUES ('$(basename "$m")', '$(sha256sum "$m" | cut -d' ' -f1)');" >> $out
      done
    '';
  };
})
