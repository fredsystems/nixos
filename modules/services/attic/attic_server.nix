{
  config,
  lib,
  pkgs,
  ...
}:
{
  # Procedure for generating RS256 secret for Attic server token:
  # sudo mkdir -p /etc/attic
  # sudo bash -c 'nix run nixpkgs#openssl -- genrsa -traditional 4096 | base64 -w0 > /etc/attic/rs256.secret'
  # sudo bash -c 'echo "ATTIC_SERVER_TOKEN_RS256_SECRET_BASE64=\"$(cat /etc/attic/rs256.secret)\"" > /etc/attic/atticd.env'
  # sudo chmod 600 /etc/attic/atticd.env
  # sudo rm /etc/attic/rs256.secret
  # atticd-atticadm make-token --validity "12y" --sub "fred" --push "fred" --pull "fred" --create-cache "fred"
  # atticd-atticadm make-token --validity "12y" --sub "fred_root" --push "*" --pull "*" --create-cache "*" --delete "*" --configure-cache "*" --configure-cache-retention "*" --destroy-cache "*"
  # copy the root token to `modules/base/system.nix`
  # copy the non root one to `.github/workflows/ci-linux.yaml`
  # attic login local http://localhost:8080 <token above>
  # attic cache create fred
  # attic cache configure fred --public
  #
  # Deliberately NOT run: `attic cache configure --retention-period ... fred`.
  # Retention is set declaratively below via the server-wide default, so it
  # survives the cache being destroyed and recreated. A per-cache value
  # overrides the global default (attic coalesces cache.retention_period with
  # the server default), so setting it by hand would silently take precedence
  # over this file.

  sops.secrets = {
    # restartUnits is load-bearing, not decoration.
    #
    # This file is passed to atticd as `environmentFile`, which systemd reads
    # once at process start. The unit references it by a path that never
    # changes, so editing the secret's VALUE produces a byte-identical unit:
    # switch-to-configuration sees no change, restarts nothing, and atticd goes
    # on serving with the old key held in memory.
    #
    # That is not hypothetical. It happened during the 2026-08-17 key rotation.
    # The new signing key deployed to /run/secrets correctly, and
    # `atticd-atticadm` -- which reads that file directly -- duly minted tokens
    # against it. But the running daemon had not restarted since 2026-08-08, so
    # it still validated against the OLD key and rejected every new token.
    #
    # The symptom was maximally confusing: attic push failed with a 403
    # AccessError, identical with and without a token, because a signature it
    # cannot verify makes the request anonymous rather than producing an
    # authentication error. It looked like a permissions problem on a token
    # whose permissions were correct.
    #
    # Worse, the rotation had silently not taken effect at all -- the leaked
    # token stayed valid the entire time it appeared to have been revoked.
    #
    # sops-install-secrets resolves restartUnits at activation by comparing the
    # decrypted bytes, so this restarts atticd only when the key actually
    # changes. Same mechanism, and the same reasoning, as
    # modules/services/mk-container-secret.nix.
    "atticd_env" = {
      sopsFile = ../../secrets/attic/server.yaml;
      restartUnits = [ "atticd.service" ];
    };
  };

  # Hold this host back from a live `switch` whenever atticd itself changes.
  #
  # atticd is the binary cache the whole fleet substitutes from, including the
  # machine running `colmena apply`. Restarting it during activation while
  # closures for seven other nodes are being fetched fails those fetches --
  # and the node being deployed at that moment is the one that took the cache
  # down, so the failure looks like an unrelated network fault.
  #
  # Declared here rather than by hostname in the deploy script so that moving
  # atticd to another host moves this with it. See
  # modules/base/deployment-meta.nix for the mechanism.
  deployment.criticalUnits."atticd.service" =
    "the binary cache every other node's deploy substitutes from";

  # atticd's database (agent-docs/plans/PLAN_10_ATTIC_POSTGRES.md), over the
  # Unix socket with peer authentication as the `atticd` user, so there is no
  # password to keep. Restarting it takes attic down with it.
  deployment.criticalUnits."postgresql.service" =
    "the database of the binary cache every other node's deploy substitutes from";

  services.postgresql = {
    enable = true;
    # Pinned: a major upgrade needs a dump and restore, so it is never implicit.
    package = pkgs.postgresql_18;
    ensureDatabases = [ "atticd" ];
    ensureUsers = [
      {
        name = "atticd";
        ensureDBOwnership = true;
      }
    ];
  };

  services.atticd = {
    enable = true;

    environmentFile = config.sops.secrets."atticd_env".path;

    settings = {
      listen = "[::]:8080";
      jwt = { };

      # We’ll tune chunking later; defaults are fine for now.
      chunking = {
        nar-size-threshold = 64 * 1024;
        min-size = 16 * 1024;
        avg-size = 64 * 1024;
        max-size = 256 * 1024;
      };

      # PostgreSQL on this host (below), as the `atticd` role over the Unix
      # socket with peer authentication. The role must be named: without
      # `user=`, sqlx sends the name the process sees for itself, which
      # under the unit's PrivateUsers is "anonymous", and peer
      # authentication refuses it. Moved from SQLite by Plan 10
      # (agent-docs/plans/PLAN_10_ATTIC_POSTGRES.md): SQLite took one writer
      # at a time through a one-connection pool, and on 2026-12-02 a single
      # slow statement stalled every push in the fleet.
      database.url = "postgresql:///atticd?host=/run/postgresql&user=atticd";

      garbage-collection = {
        # NOT the upstream default of 12 hours.
        #
        # Orphan chunk reaping is capped per pass by database backend in
        # attic's gc.rs (65,535 on PostgreSQL; it was 500 on SQLite), and the
        # reaper does NOT loop -- it deletes one batch and returns, so
        # throughput is the cap times passes per day. This cache produces
        # roughly 16,000 orphan chunks a day. On SQLite that took a pass every
        # 15 minutes (48,000 a day) and still let a 3.1M-chunk, 82 GiB
        # backlog build up before the interval was shortened (2026-08-06).
        #
        # Hourly gives 24 passes, up to ~1.5M chunks a day, in passes small
        # enough not to matter to pushes, which PostgreSQL no longer blocks
        # behind a single writer anyway.
        interval = "1 hour";

        # Time-based expiry. Attic deletes an object only when BOTH its
        # created_at and last_accessed_at are older than the cutoff, and
        # last_accessed_at is bumped only when a client actually downloads
        # the NAR (not on a bare .narinfo lookup). So this is "delete
        # anything nothing has fetched in 30 days", not an LRU eviction:
        # there is no size cap and nothing is freed early under disk
        # pressure.
        #
        # Until this was set, default-retention-period was the upstream
        # default of zero, which excludes every cache from time-based GC
        # entirely.
        #
        # Interaction with the cache-warming jobs, worth knowing before
        # shortening this:
        #   - cache-flake-inputs.yaml pushes flake input sources. Cold CI
        #     runners download every one of them on every job, so they are
        #     bumped constantly and never expire.
        #   - scripts/attic-push.sh pushes build closures. Those are only
        #     downloaded when CI actually has to build something, so a
        #     rarely used build dep can expire. That is fine: the next
        #     build refetches it from cache.nixos.org and re-pushes it.
        default-retention-period = "30 days";
      };
    };
  };

  # Before atticd serves: its migrations, then two indexes attic does not
  # create. PostgreSQL copes without them (Plan 10, "Decisions at
  # activation"); they are cheap insurance for GC's cascaded deletes of
  # orphan NARs (object.nar_id has a foreign key but no index) and for the
  # NAR lookup every upload makes (nar.nar_hash). The migrations run here
  # rather than only at startup so the indexes never race them; atticd's own
  # run at startup is then a no-op. The role is named for the same reason as
  # in database.url.
  systemd.services.atticd.serviceConfig.ExecStartPre =
    let
      migrationsConfig =
        (pkgs.formats.toml { }).generate "atticd-migrations.toml"
          config.services.atticd.settings;
      indexes = pkgs.writeText "atticd-local-indexes.sql" ''
        CREATE INDEX IF NOT EXISTS local_idx_object_nar_id ON object (nar_id);
        CREATE INDEX IF NOT EXISTS local_idx_nar_nar_hash ON nar (nar_hash);
      '';
    in
    [
      "${lib.getExe config.services.atticd.package} -f ${migrationsConfig} --mode db-migrations"
      "${config.services.postgresql.package}/bin/psql -X -v ON_ERROR_STOP=1 -h /run/postgresql -U atticd -d atticd -f ${indexes}"
    ];

  networking.firewall.allowedTCPPorts = [ 8080 ];
}
