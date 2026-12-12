{
  config,
  pkgs,
  lib,
  ...
}:
let
  # See modules/monitoring/agent/cadvisor.nix for the reasoning. node_exporter
  # served 3021 lines of host metrics -- filesystem sizes, every interface and
  # MAC, systemd unit state -- unauthenticated to the internet on fredvps.
  bindAddress =
    if config.deployment.internetFacing then config.deployment.tailscaleAddress else "0.0.0.0";

  # Filesystem types the filesystem collector must not report.
  #
  # This is node_exporter 1.11's own default list with the network filesystems
  # appended. It has to be restated in full rather than extended, because the
  # flag replaces the default regex rather than adding to it.
  #
  # WHY EXCLUDE NETWORK MOUNTS
  #
  # The NAS shares (five on maranello, /mnt/media on fredhub) are not local
  # capacity and are not this host's problem: every client mounting the same
  # share reports the same usage, so one full NAS would alert once per client
  # while telling nobody anything about the machine that fired. Nothing here
  # monitors the NAS itself -- if that changes, it wants its own target rather
  # than being inferred from whichever hosts happen to have it mounted.
  #
  # They also actively break inode monitoring: NFS reports
  # node_filesystem_files = 0, so an inode-ratio rule evaluates 0/0 and yields
  # NaN. Excluding them at the source is what lets NodeInodesLow cover every
  # real filesystem instead of being pinned to "/".
  #
  # Excluded at the collector rather than in each query because the fstype
  # exclusion list is already restated in several rule files; a series that
  # does not exist cannot be forgotten by the next query someone writes.
  filesystemTypesExcluded = lib.concatStringsSep "|" [
    # node_exporter 1.11 defaults, verbatim.
    "autofs"
    "binfmt_misc"
    "bpf"
    "cgroup2?"
    "configfs"
    "debugfs"
    "devpts"
    "devtmpfs"
    "fusectl"
    "hugetlbfs"
    "iso9660"
    "mqueue"
    "nsfs"
    "overlay"
    "proc"
    "procfs"
    "pstore"
    "rpc_pipefs"
    "securityfs"
    "selinuxfs"
    "squashfs"
    "erofs"
    "sysfs"
    "tracefs"
    # Network filesystems, added here.
    "nfs"
    "nfs4"
    "cifs"
    "smb3"
    "fuse.sshfs"
  ];

  # journald's configured SystemMaxUse, in bytes, for node_journal_max_bytes
  # below (see the journal-retention producer near the bottom of this file).
  #
  # WHY THIS IS READ FROM THE NIXOS OPTION RATHER THAN PARSED AT RUNTIME
  #
  # modules/base/journald.nix sets this, and NixOS renders it into
  # /etc/systemd/journald.conf{,.d/}. Two ways exist to recover the value:
  # parse the rendered file at runtime, or read the NixOS option here at eval
  # time. The rendered file's exact shape (drop-in filename, section ordering,
  # comment/whitespace placement, whether a future NixOS release changes how
  # the settings are emitted) is an implementation detail of the module
  # system, not a stable interface worth depending on from a shell script. The
  # option is the actual value this repo sets, already resolved for whichever
  # host is being built -- including any per-host mkForce/mkMerge override,
  # though none exists today: modules/base/journald.nix is the only place in
  # this repo that touches services.journald.
  #
  # If it is unset (an export evaluated without journald.nix), or the value
  # doesn't parse, this evaluates to null and the systemd unit below simply
  # omits node_journal_max_bytes rather than emitting a hardcoded/wrong
  # constant.
  systemMaxUse = config.services.journald.settings.Journal.SystemMaxUse or null;

  # journald's parse_size() treats these suffixes as IEC (1024-based), same as
  # SystemMaxFileSize and the other size settings in modules/base/journald.nix.
  sizeSuffixMultiplier = {
    "" = 1;
    "K" = 1024;
    "M" = 1024 * 1024;
    "G" = 1024 * 1024 * 1024;
    "T" = 1024 * 1024 * 1024 * 1024;
  };

  # The structured option's freeform type accepts an int as well as a string,
  # so a bare byte count is a legal way to write this and must not be treated
  # as a parse failure.
  systemMaxUseMatch =
    if builtins.isString systemMaxUse then
      builtins.match "[[:space:]]*([0-9]+)([KMGT]?)[[:space:]]*" systemMaxUse
    else
      null;

  systemMaxUseBytes =
    if builtins.isInt systemMaxUse then
      systemMaxUse
    else if systemMaxUseMatch == null then
      null
    else
      let
        number = lib.toInt (builtins.elemAt systemMaxUseMatch 0);
        suffix = builtins.elemAt systemMaxUseMatch 1;
        multiplier = sizeSuffixMultiplier.${suffix} or null;
      in
      if multiplier == null then null else number * multiplier;

  # Emitted only when systemMaxUseBytes was determined above -- see the
  # comment there. This is a build-time (Nix eval) determination shared by
  # every host from the same module, not a per-scrape runtime concern, so it
  # does not participate in the node_journal_metrics_ok liveness flag that
  # the shell script below computes for its own, genuinely runtime, parse
  # failures.
  journalMaxBytesMetricLines =
    if systemMaxUseBytes == null then
      ""
    else
      ''
        echo "# HELP node_journal_max_bytes Configured journald SystemMaxUse (the on-disk journal cap), in bytes."
        echo "# TYPE node_journal_max_bytes gauge"
        echo "node_journal_max_bytes{host=\"$HOST\"} ${toString systemMaxUseBytes}"
      '';
in
{
  imports = [ ./systemd-user-units.nix ];

  systemd = {
    services = {
      # Outlast tailscaled when it loses the boot race.
      #
      # On an internet-facing host `bindAddress` is the tailnet address, which
      # does not exist until tailscaled has configured tailscale0. node_exporter
      # exits non-zero on a failed bind, and the upstream unit sets neither
      # RestartSec nor StartLimit*, so systemd's defaults apply: five restarts
      # 100ms apart. All five are spent within ~1.2s and the unit then sits in
      # start-limit-hit permanently -- it never retries once the address lands.
      #
      # Observed on fredvps 2026-09-17: five `bind: cannot assign requested
      # address` failures between 17:17:12.303 and 17:17:13.516, systemd gave up
      # at 17:17:13.816, and tailscale0 received the address at 17:17:14.798 --
      # about a second after the final attempt. The exporter stayed down for 14
      # hours, taking NodeDown, PrometheusTargetDown, and both textfile-derived
      # alerts (backup freshness, fail2ban bans) with it. The textfile writers
      # kept working the whole time; nothing was left to serve their output.
      #
      # Ordering on tailscaled.service does NOT fix this. tailscaled's main
      # process had already started at 17:17:12, ~2.5s before it assigned the
      # address, so the ordering constraint was already satisfied at the time of
      # the first failure. Nothing upstream means "the tailnet address is
      # assigned", so the retry window has to outlast tailscaled's setup instead.
      #
      # Twelve attempts 5s apart is a ~60s window against an observed need of
      # ~2.5s. Deliberately still bounded rather than infinite: a genuinely
      # wrong deployment.tailscaleAddress should come to rest in a failed state
      # and be reported by tailscale-address-drift (modules/base/deployment-meta.nix),
      # not retry in the journal forever.
      #
      # Scoped to internet-facing hosts because LAN hosts bind 0.0.0.0, which
      # cannot fail with EADDRNOTAVAIL -- there the retry policy would be inert.
      prometheus-node-exporter = lib.mkIf config.deployment.internetFacing {
        serviceConfig.RestartSec = 5;
        unitConfig = {
          StartLimitBurst = 12;
          StartLimitIntervalSec = 120;
        };
      };

      nixos-needs-reboot-metric = {
        description = "Emit reboot-needed metric for Prometheus";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "nixos-needs-reboot-metric.sh" ''
            # Run nixos-needsreboot to create/update the /run/reboot-required sentinel
            ${pkgs.nixos-needsreboot}/bin/nixos-needsreboot || true

            NEEDS_REBOOT=0

            if [ -e /run/reboot-required ]; then
              NEEDS_REBOOT=1
            fi

            mkdir -p /var/lib/node_exporter/textfiles

            echo "nixos_needs_reboot{host=\"${config.networking.hostName}\"} $NEEDS_REBOOT" \
              > /var/lib/node_exporter/textfiles/nixos_needs_reboot.prom
          '';
        };
      };

      # Deploy state relative to the fleet manifest published by
      # .github/workflows/fleet-manifest.yaml.
      #
      # This replaces three earlier services (nixos-branch-metric,
      # nixos-build-info-metric, nixos-revision-metric), all of which keyed off
      # a git SHA written to /etc/nixos/configuration-revision and asked the
      # GitHub compare API for a commit distance. That produced three distinct
      # classes of false alert:
      #
      #   * A commit that moved main without changing THIS host's closure still
      #     counted, so every host alerted on every unrelated commit and the
      #     "fix" was a rebuild that changed nothing. Commit distance simply is
      #     not a measure of whether a host needs a deploy.
      #   * A dirty or branch build recorded the literal string "dirty", and the
      #     script then hard-coded BEHIND=0 for that case -- so a host built
      #     from a WIP tree reported healthy no matter how far main moved. The
      #     one situation most deserving an alert was the one that silenced it.
      #   * The SHA was written from a system.activationScripts entry, which is
      #     part of system.build.toplevel. Every commit therefore changed every
      #     host's store path, poisoning the only exact signal available. See
      #     the note in flake/lib/mk-system.nix.
      #
      # The manifest records the toplevel store path main expects per host, so
      # the comparison here is exact: identical paths means identical systems,
      # and a commit that does not alter this host's closure cannot move it.
      nixos-deploy-state-metric = {
        description = "Emit NixOS deploy state metrics from the fleet manifest";
        # Needs the network to refresh the manifest. It degrades to the cached
        # copy rather than failing, but ordering after the network avoids a
        # guaranteed-failing fetch on every boot.
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "nixos-deploy-state";
          ExecStart = pkgs.writeShellScript "nixos-deploy-state-metric.sh" ''
            set -uo pipefail

            CURL=${pkgs.curl}/bin/curl
            JQ=${pkgs.jq}/bin/jq
            GIT=${pkgs.git}/bin/git

            HOST="${config.networking.hostName}"
            MANIFEST_REPO="https://github.com/fredsystems/nixos.git"
            MANIFEST_URL="https://raw.githubusercontent.com/fredsystems/nixos/fleet-manifest/manifest.json"

            STATE_DIR=/var/lib/nixos-deploy-state
            CACHE="$STATE_DIR/manifest.json"
            TEXTFILE_DIR=/var/lib/node_exporter/textfiles
            OUT="$TEXTFILE_DIR/nixos_deploy_state.prom"

            mkdir -p "$STATE_DIR" "$TEXTFILE_DIR"

            RUNNING=$(readlink -f /run/current-system 2>/dev/null || echo "")

            # Deploy timestamp, read straight off the system profile symlink.
            #
            # /nix/var/nix/profiles/system is atomically replaced on every
            # activation that sets a new generation -- by nixos-rebuild switch and
            # by colmena apply alike -- so its own mtime IS the deploy time. It
            # needs no state file, is correct on the very first run, and survives
            # both a wiped StateDirectory and a reboot.
            #
            # An earlier version tracked this in state: it recorded the running
            # closure and stamped the clock whenever that changed, seeding from
            # the superseded metric's file on first run to avoid every host
            # reporting "deployed just now" at once. That reasoning was wrong.
            # This unit's first run can only ever happen on a closure that was
            # just activated, because installing the unit requires activating
            # one -- so "just now" was the correct answer, and seeding replaced it
            # with the host's PREVIOUS deploy time.
            #
            # /run/current-system is deliberately NOT used for this: it lives on
            # tmpfs and is recreated at boot, so its mtime is the last boot time
            # rather than the last deploy.
            #
            # It is read here, before the state machine, because the state
            # machine needs it to tell "main never produced this closure" apart
            # from "the manifest is older than this closure".
            DEPLOY_TS=$(stat -c %Y /nix/var/nix/profiles/system 2>/dev/null || echo 0)
            if [[ ! "$DEPLOY_TS" =~ ^[0-9]+$ ]]; then
              DEPLOY_TS=0
            fi

            # Refresh the manifest into a temp file first: a truncated or
            # error-page response must not clobber a good cached copy, or a
            # transient GitHub failure would flip the whole fleet to unknown.
            #
            # generated_at is type-checked here rather than only sanitised at
            # emission. Age is derived from it, and a non-numeric value coerced to
            # 0 would report the manifest as brand new -- silencing
            # NixOSFleetManifestStale precisely when the manifest is unusable.
            # There is no honest way to express an unknown age in that metric, so
            # a manifest that cannot supply one is refused at the door and the
            # last good cache is kept instead.
            # Fetch by commit, not by branch, when the branch head can be read.
            #
            # raw.githubusercontent.com caches the branch URL for 300s
            # (`cache-control: max-age=300`) and keys on the path alone, so a
            # query-string cache-buster is ignored (verified: x-cache HIT, old
            # rev). A host deployed right after the manifest publishes therefore
            # kept reading the previous manifest for up to five minutes and
            # reported `unknown` for its brand-new closure. A commit-pinned URL is
            # a different path, which the CDN has never cached.
            #
            # The head comes from `git ls-remote`, the git smart-HTTP protocol, not
            # the REST API: it is not subject to the 60/hour unauthenticated API
            # limit the whole fleet shares behind one NAT, which is why this unit
            # stopped calling api.github.com in the first place. Any failure falls
            # back to the branch URL, which is merely up to five minutes stale:
            # a failed ls-remote skips the pinned URL, and a failed or invalid
            # pinned response falls through to the branch URL below.
            URLS=("$MANIFEST_URL")
            HEAD_SHA=$(GIT_TERMINAL_PROMPT=0 HOME="$STATE_DIR" timeout 20 \
              $GIT ls-remote "$MANIFEST_REPO" refs/heads/fleet-manifest 2>/dev/null | cut -f1)
            if [[ "$HEAD_SHA" =~ ^[0-9a-f]{40}$ ]]; then
              URLS=("https://raw.githubusercontent.com/fredsystems/nixos/$HEAD_SHA/manifest.json" "$MANIFEST_URL")
            fi

            FETCH_OK=0
            TMP="$CACHE.tmp"
            for URL in "''${URLS[@]}"; do
              if $CURL -sfL --max-time 30 -o "$TMP" "$URL" \
                && $JQ -e '.schema == 1
                            and (.generated_at | type == "number")
                            and (.hosts | type == "object")' "$TMP" >/dev/null 2>&1; then
                mv "$TMP" "$CACHE"
                FETCH_OK=1
                break
              fi
              rm -f "$TMP"
            done

            STATE="unknown"
            MANIFEST_BEHIND=0
            DRIFTED_SINCE=0
            EXPECTED=""
            EXPECTED_REV=""
            CHANGED_AT=0
            GENERATED_AT=0

            if [[ -s "$CACHE" ]]; then
              GENERATED_AT=$($JQ -r '.generated_at // 0' "$CACHE" 2>/dev/null || echo 0)
              # history is newest-first and history[0] is the currently
              # expected closure; see scripts/gen-fleet-manifest.sh.
              EXPECTED=$($JQ -r --arg h "$HOST" '.hosts[$h].history[0].toplevel // ""' "$CACHE" 2>/dev/null || echo "")
              EXPECTED_REV=$($JQ -r --arg h "$HOST" '.hosts[$h].history[0].rev // ""' "$CACHE" 2>/dev/null || echo "")
              CHANGED_AT=$($JQ -r --arg h "$HOST" '.hosts[$h].history[0].at // 0' "$CACHE" 2>/dev/null || echo 0)
            fi

            # Every value that reaches the exposition below is validated here
            # rather than trusted.
            #
            # `// 0` only substitutes for null or false, so a manifest carrying a
            # string where a number belongs passes straight through and is emitted
            # verbatim. One invalid sample makes the textfile collector reject the
            # ENTIRE file, so a single corrupt field silences every deploy-state
            # metric for the host -- and with it the alerts that depend on them.
            # Demonstrated: a string `at` produced
            # `nixos_expected_change_timestamp_seconds{...} corrupt`.
            #
            # The label values get the same treatment. Legitimate store paths and
            # revisions cannot contain a quote, backslash or newline, but a corrupt
            # cached file could, and that breaks the exposition the same way.
            # Stripping to the characters those values can legitimately hold is
            # cheaper than escaping and fails closed.
            [[ "$CHANGED_AT" =~ ^[0-9]+$ ]] || CHANGED_AT=0
            [[ "$GENERATED_AT" =~ ^[0-9]+$ ]] || GENERATED_AT=0
            EXPECTED="''${EXPECTED//[^A-Za-z0-9._:\/+-]/}"
            EXPECTED_REV="''${EXPECTED_REV//[^A-Za-z0-9]/}"

            # Position of the running closure in the history, and the oldest entry
            # still retained. Both feed the classification below.
            RUNNING_IDX=-1
            OLDEST_AT=0
            if [[ -s "$CACHE" && -n "$RUNNING" ]]; then
              RUNNING_IDX=$($JQ -r --arg h "$HOST" --arg p "$RUNNING" \
                '[.hosts[$h].history[].toplevel] | (index($p) // -1)' "$CACHE" 2>/dev/null || echo -1)
              OLDEST_AT=$($JQ -r --arg h "$HOST" '.hosts[$h].history[-1].at // 0' "$CACHE" 2>/dev/null || echo 0)
            fi
            [[ "$RUNNING_IDX" =~ ^-?[0-9]+$ ]] || RUNNING_IDX=-1
            [[ "$OLDEST_AT" =~ ^[0-9]+$ ]] || OLDEST_AT=0

            if [[ -n "$RUNNING" && -n "$EXPECTED" ]]; then
              if [[ "$RUNNING" == "$EXPECTED" ]]; then
                STATE="up_to_date"
              elif [[ "$RUNNING_IDX" -ge 1 ]]; then
                # A closure main published previously: genuinely a deploy behind.
                # The entry one position newer is the one that superseded it, so
                # its timestamp is when this host started being behind.
                STATE="drifted"
                DRIFTED_SINCE=$($JQ -r --arg h "$HOST" --argjson i "$RUNNING_IDX" \
                  '.hosts[$h].history[$i - 1].at // 0' "$CACHE" 2>/dev/null || echo 0)
                # Validated like the other jq-derived values. A malformed `at` in
                # a cached manifest would otherwise be emitted verbatim, and one
                # invalid sample makes the textfile collector reject the entire
                # file -- taking every deploy-state metric for this host with it
                # and silencing the alerts that depend on them.
                [[ "$DRIFTED_SINCE" =~ ^[0-9]+$ ]] || DRIFTED_SINCE=0
              elif [[ "$GENERATED_AT" -gt 0 && "$DEPLOY_TS" -gt 0 && "$GENERATED_AT" -lt "$DEPLOY_TS" ]]; then
                # The manifest was generated BEFORE the running closure was
                # activated, so it cannot possibly contain that closure and
                # `unmanaged` is not a conclusion the evidence supports.
                #
                # This is the normal state for the first few minutes after any
                # deploy: the manifest is published by a workflow that runs after
                # the merge, and each host only refetches on its timer. Reporting
                # `unmanaged` here blamed the host for the publisher simply not
                # having caught up yet -- and `unmanaged` has a 2h fuse, so a
                # deploy racing a slow or failed manifest run would have paged
                # about a perfectly healthy fleet. That is the same
                # misattribution NixOSFleetManifestStale uses min() to avoid, one
                # layer down.
                #
                # `unknown` is the honest answer -- deploy state cannot be
                # determined -- and its 12h fuse is long enough to never fire on
                # a normal deploy while still catching a genuinely stuck
                # publisher, which is exactly when this must not stay quiet.
                STATE="unknown"
                MANIFEST_BEHIND=1
              elif [[ "$DEPLOY_TS" -gt 0 && "$OLDEST_AT" -gt 0 && "$DEPLOY_TS" -lt "$OLDEST_AT" ]]; then
                # Not in the history, but this closure was activated BEFORE the
                # oldest entry we still retain -- so it cannot be in the window,
                # and its absence says nothing about whether main published it.
                #
                # Without this branch a host more than MAX_HISTORY closure
                # changes behind would be reported `unmanaged`, whose alert text
                # blames a dirty or feature-branch checkout. That is a misleading
                # diagnosis for a host that is merely very far behind, and it
                # arrives on a 2h fuse rather than the drift rule's 6h.
                #
                # drifted_since is the oldest retained timestamp, which
                # understates the true age. That is the safe direction: the value
                # is already old enough to fire immediately, and it can never
                # claim the host fell behind more recently than it did.
                STATE="drifted"
                DRIFTED_SINCE="$OLDEST_AT"
              else
                # Never published by main -- a local, dirty or branch build.
                # Distinguishing this from "drifted" is the whole point: the old
                # script reported it as healthy.
                #
                # A dirty build activated before the oldest retained entry is
                # caught by the branch above and called `drifted` instead. That
                # trade is deliberate: when the two are genuinely indistinguishable
                # the remedy is identical -- deploy the host -- and "you are
                # behind" is the less alarming way to say it.
                STATE="unmanaged"
              fi
            fi

            # Revision the running closure came from, recovered by reverse
            # lookup now that the SHA is deliberately not baked into the system.
            RUNNING_REV=""
            if [[ -s "$CACHE" && -n "$RUNNING" ]]; then
              RUNNING_REV=$($JQ -r --arg h "$HOST" --arg p "$RUNNING" \
                'first(.hosts[$h].history[] | select(.toplevel == $p) | .rev) // ""' \
                "$CACHE" 2>/dev/null || echo "")
            fi
            RUNNING_REV="''${RUNNING_REV//[^A-Za-z0-9]/}"

            # Deploy timestamp, read straight off the system profile symlink.
            #
            # /nix/var/nix/profiles/system is atomically replaced on every
            # activation that sets a new generation -- by nixos-rebuild switch and
            # by colmena apply alike -- so its own mtime IS the deploy time. It
            # needs no state file, is correct on the very first run, and survives
            # both a wiped StateDirectory and a reboot.
            #
            # An earlier version tracked this in state: it recorded the running
            # Retire the state and textfiles the superseded services left behind.
            # The deploy timestamp is now derived from the system profile mtime
            # near the top of this script, so none of these files are read any
            # more; removing them stops a stale .prom re-exporting withdrawn
            # metric names forever, since the textfile collector has no concept
            # of expiry.
            rm -f /var/lib/node_exporter/textfiles/nixos_build_timestamp.val \
                  /var/lib/node_exporter/textfiles/nixos_build_last_sha \
                  "$STATE_DIR/deploy_timestamp_seconds" \
                  "$STATE_DIR/deploy_timestamp_ms" \
                  "$STATE_DIR/last_toplevel"

            # Tells nixos-deploy-metrics-refresh (below) that this run could not
            # classify the host only because the manifest predates the deploy,
            # so another attempt shortly will succeed. A file rather than an exit
            # status: this unit must keep exiting 0 so the timer's runs are not
            # recorded as failures for what is a normal, transient condition.
            if [[ "$MANIFEST_BEHIND" -eq 1 ]]; then
              touch "$STATE_DIR/manifest_behind"
            else
              rm -f "$STATE_DIR/manifest_behind"
            fi

            MANIFEST_AGE=0
            if [[ "$GENERATED_AT" -gt 0 ]]; then
              MANIFEST_AGE=$(( $(date +%s) - GENERATED_AT ))
              [[ "$MANIFEST_AGE" -lt 0 ]] && MANIFEST_AGE=0
            fi

            # Store paths are safe as label values (no quotes, backslashes or
            # newlines are possible in a /nix/store path), so no escaping is
            # needed here. Basenames only: the /nix/store prefix is noise in a
            # dashboard and the hash is what identifies the closure.
            TMP_OUT="$OUT.tmp"
            {
              echo "# HELP nixos_deploy_state Deploy state vs the fleet manifest (1 on the active state)."
              echo "# TYPE nixos_deploy_state gauge"
              # Every state is emitted on every run, including the zeros. An
              # alert must never depend on a series being absent: absence is
              # indistinguishable from a broken exporter, and scripts/
              # check-alert-metrics.sh exists precisely because a rule matching
              # nothing is reported healthy.
              for s in up_to_date drifted unmanaged unknown; do
                if [[ "$s" == "$STATE" ]]; then v=1; else v=0; fi
                echo "nixos_deploy_state{host=\"$HOST\",state=\"$s\"} $v"
              done

              echo "# HELP nixos_expected_change_timestamp_seconds Unix time main last changed this host's expected closure."
              echo "# TYPE nixos_expected_change_timestamp_seconds gauge"
              echo "nixos_expected_change_timestamp_seconds{host=\"$HOST\"} $CHANGED_AT"

              # How long this host has been behind, as opposed to how recently
              # main moved. The two diverge whenever main changes this host again
              # while it is already behind, and it is this one the drift alert
              # measures: keying on the expected-change timestamp meant a stream
              # of merges kept resetting the clock and could suppress the alert
              # indefinitely for a host that had been stale for days.
              #
              # 0 when the host is not behind, so the alert must gate on the
              # drifted state rather than on this value alone.
              echo "# HELP nixos_drifted_since_seconds Unix time this host stopped running the expected closure (0 if not drifted)."
              echo "# TYPE nixos_drifted_since_seconds gauge"
              echo "nixos_drifted_since_seconds{host=\"$HOST\"} $DRIFTED_SINCE"

              # Value is always 1: this is an identity/"info" metric whose
              # payload is its labels. Keeping the value at 1 is what lets the
              # NixOSDeployDrift rule pull these labels into its annotations
              # with `* on (host) group_left (...)` without the join altering
              # the alert expression's value.
              echo "# HELP nixos_deploy_info Running and expected closure identity for this host."
              echo "# TYPE nixos_deploy_info gauge"
              echo "nixos_deploy_info{host=\"$HOST\",running=\"$(basename "$RUNNING")\",expected=\"$(basename "$EXPECTED")\",rev=\"$RUNNING_REV\",short_rev=\"''${RUNNING_REV:0:7}\",expected_rev=\"$EXPECTED_REV\",short_expected_rev=\"''${EXPECTED_REV:0:7}\"} 1"

              echo "# HELP nixos_deploy_timestamp_seconds Unix time this host's running closure last changed."
              echo "# TYPE nixos_deploy_timestamp_seconds gauge"
              echo "nixos_deploy_timestamp_seconds{host=\"$HOST\"} $DEPLOY_TS"

              echo "# HELP nixos_manifest_age_seconds Age of the fleet manifest this host compared against."
              echo "# TYPE nixos_manifest_age_seconds gauge"
              echo "nixos_manifest_age_seconds{host=\"$HOST\"} $MANIFEST_AGE"

              echo "# HELP nixos_manifest_fetch_success Whether the last manifest refresh succeeded."
              echo "# TYPE nixos_manifest_fetch_success gauge"
              echo "nixos_manifest_fetch_success{host=\"$HOST\"} $FETCH_OK"
            } > "$TMP_OUT"
            mv "$TMP_OUT" "$OUT"

            # Retire the files written by the three superseded services so a
            # stale .prom does not keep re-exporting removed metrics forever.
            # The textfile collector has no concept of expiry: whatever is in
            # the directory is exported until the file is deleted.
            rm -f "$TEXTFILE_DIR/nixos_branch.prom" \
                  "$TEXTFILE_DIR/nixos_build_info.prom" \
                  "$TEXTFILE_DIR/nixos_revision.prom"

            # Also retire the baked-in revision file itself. Nothing reads it
            # any more, and leaving it behind invites someone to trust a value
            # that is now frozen at whatever commit last deployed with the old
            # activation script. Cleaning it up from here rather than from a new
            # system.activationScripts entry is deliberate: the point of this
            # change was getting rev-bearing state out of the closure, and a
            # cleanup activation script would be a confusing thing to find
            # there next to the comment forbidding exactly that.
            rm -f /etc/nixos/configuration-revision
          '';
        };
      };

      # Refresh the deploy metrics at the end of every switch and at boot.
      #
      # WHY wantedBy multi-user.target IS THE TRIGGER
      #
      # switch-to-configuration starts the active targets again once activation
      # has finished, which re-runs any unit they want that is not currently
      # active -- including a oneshot or simple unit that has exited. That
      # happens after /run/current-system points at the new system, for every
      # way a switch happens here: `nixos-rebuild switch|test` on the desktops,
      # `colmena apply`, and scripts/colmena-apply-drifted.sh (which is colmena).
      # Verified on adsbhub before relying on it: linger-users and
      # docker-create-adsbnet, both unchanged between deploys, re-ran at each
      # of four switches, to the second of "finished switching". A `boot`-goal
      # deploy is covered by the reboot itself.
      #
      # Two mechanisms were rejected. The activation-script hook this replaces
      # started nixos-deploy-state-metric with --no-block mid-activation, so it
      # raced the /run/current-system update and recorded the PREVIOUS closure
      # as running (observed on maranello: reported `drifted` against its own
      # new generation); starting units from activation scripts is also
      # deprecated, with removal announced for NixOS 26.11. A path unit on
      # /run/current-system never fires: inotify follows the symlink to its
      # target, which never changes (tested on adsbhub; no trigger).
      #
      # WHY A TRIGGER AND A SEPARATE WORKER
      #
      # The deploy usually lands before fleet-manifest.yaml has published the
      # manifest for it, so the first run reports `unknown` (the
      # MANIFEST_BEHIND case in nixos-deploy-state-metric). Retrying every
      # minute for up to 20 minutes turns that into `up_to_date` within about a
      # minute of publication, instead of at the next 10-minute timer.
      #
      # That retry loop cannot itself be the unit the target wants. A
      # long-running unit is still active at the next switch, and the target
      # restart only starts units that are NOT active, so a second deploy inside
      # the window would get no reboot-metric refresh and would inherit the
      # first deploy's deadline. It cannot be a oneshot either: the target is
      # ordered after every unit it wants, so a oneshot that waited for the
      # manifest would hold up the switch, and boot.
      #
      # So the unit the target wants is a oneshot that does nothing but
      # restart, without blocking, the reboot metric and the retry worker. It is
      # inactive again by the next switch, so every switch re-runs it, and a
      # restart gives every switch a fresh sample and a fresh deadline.
      #
      # Restart rather than start, for the metric units too: `systemctl start`
      # on a unit whose timer run is already in flight joins that run, which may
      # have read /run/current-system before the switch moved it -- and if that
      # stale sample was conclusive, it would clear manifest_behind and end the
      # retries. Every output goes through a temporary file and `mv`, so a run
      # cut short by the restart publishes nothing partial.
      #
      # Neither unit is ordered after network-online.target, for the same
      # reason as the oneshot; nixos-deploy-state-metric carries that ordering
      # itself, and the worker's `systemctl restart` waits for it.
      #
      # The timers stay as the backstop: these are what make the metrics
      # prompt, they are what make them guaranteed.
      nixos-deploy-metrics-refresh = {
        description = "Refresh NixOS deploy metrics after a switch or boot";
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        path = [ config.systemd.package ];
        script = ''
          systemctl restart --no-block nixos-needs-reboot-metric.service || true
          systemctl restart --no-block nixos-deploy-state-catchup.service || true
        '';
      };

      nixos-deploy-state-catchup = {
        description = "Re-evaluate NixOS deploy state until the fleet manifest catches up";
        serviceConfig.Type = "simple";
        path = [ config.systemd.package ];
        script = ''
          deadline=$(( $(date +%s) + 1200 ))
          while :; do
            systemctl restart nixos-deploy-state-metric.service || true
            [ -e /var/lib/nixos-deploy-state/manifest_behind ] || exit 0
            [ "$(date +%s)" -lt "$deadline" ] || exit 0
            sleep 60
          done
        '';
      };

      # Audit item 6.11 (reshaped): is the journald retention policy in
      # modules/base/system.nix actually being achieved, or is the 1G
      # SystemMaxUse cap evicting entries before MaxRetentionSec=30day gets
      # a chance to? Measured on this host (maranello): 966.2M used, oldest
      # entry 8 days old -- size is binding ~3.7x before time, so the
      # 30-day policy is currently fiction here and nothing reported it.
      # This unit makes that observable instead of asserting a threshold on
      # it; see node_journal_max_bytes above for why no alert ships yet.
      node-journal-metrics = {
        description = "Emit journald disk-usage and oldest-entry metrics for Prometheus";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "node-journal-metrics.sh" ''
            set -uo pipefail

            # Forced C locale for the whole script, not just the commands
            # below: the parsing here depends on journalctl emitting the
            # literal English string "take up" and both journalctl and awk
            # using "." as the decimal separator. Under any locale that
            # translates that message or uses "," for decimals, every match
            # below silently fails -- the collector would then report
            # OK=0 on EVERY run, forever, rather than only when something
            # is actually wrong. Raised in review on PR #2251.
            export LC_ALL=C

            JOURNALCTL=${pkgs.systemd}/bin/journalctl
            AWK=${pkgs.gawk}/bin/awk
            HOST="${config.networking.hostName}"
            TEXTFILE_DIR=/var/lib/node_exporter/textfiles
            OUT="$TEXTFILE_DIR/node_journal.prom"
            TMP="$OUT.tmp"

            mkdir -p "$TEXTFILE_DIR"

            # Tracks whether every value below was actually parsed, as
            # opposed to falling back to 0 because journalctl's human-
            # readable output didn't match what this script expects. See
            # node_journal_metrics_ok below for why this has to be its own
            # exported series rather than a silent fallback.
            OK=1

            # --- On-disk usage -------------------------------------------
            #
            # `journalctl --disk-usage` is the cheap (~2ms), verified route:
            # it already accounts for archived + active journals across
            # every file, sparse or not. Output is one line, e.g.
            # "Archived and active journals take up 966.2M in the file
            # system." -- parsed carefully because it emits B/K/M/G/T
            # suffixes depending on size.
            disk_usage_re='take up ([0-9.]+)([BKMGT]) in'
            DISK_BYTES=0
            DISK_LINE=$("$JOURNALCTL" --disk-usage 2>/dev/null) || OK=0
            if [[ "$DISK_LINE" =~ $disk_usage_re ]]; then
              disk_num="''${BASH_REMATCH[1]}"
              disk_unit="''${BASH_REMATCH[2]}"
              case "$disk_unit" in
                B) disk_mult=1 ;;
                K) disk_mult=1024 ;;
                M) disk_mult=1048576 ;;
                G) disk_mult=1073741824 ;;
                T) disk_mult=1099511627776 ;;
                *) disk_mult=0 ;;
              esac
              if [[ "$disk_mult" -gt 0 ]]; then
                DISK_BYTES=$("$AWK" -v n="$disk_num" -v m="$disk_mult" 'BEGIN { printf "%.0f", n * m }')
              else
                OK=0
              fi
            else
              OK=0
            fi

            # --- Oldest retained entry ------------------------------------
            #
            # `journalctl --header` prints one block per journal file
            # (~25 on this fleet); the minimum "Head realtime timestamp"
            # across all of them is the oldest entry actually still on
            # disk. Deliberately NOT `journalctl -o json -n1[--reverse]`:
            # verified on this host that both forms return the NEWEST
            # entry, which would silently report retention as "0 days" on
            # every scrape. The parenthesised value is microseconds since
            # the epoch, in hex.
            head_ts_re='Head realtime timestamp:.*\(([0-9a-fA-F]+)\)'
            OLDEST_US=""
            HEADER=$("$JOURNALCTL" --header 2>/dev/null) || OK=0
            while IFS= read -r line; do
              if [[ "$line" =~ $head_ts_re ]]; then
                hex="''${BASH_REMATCH[1]}"
                us=$((16#$hex))
                if [[ -z "$OLDEST_US" || "$us" -lt "$OLDEST_US" ]]; then
                  OLDEST_US=$us
                fi
              fi
            done <<< "$HEADER"

            if [[ -z "$OLDEST_US" ]]; then
              OK=0
              OLDEST_SEC=0
            else
              OLDEST_SEC=$(( OLDEST_US / 1000000 ))
            fi

            # One invalid sample makes the textfile collector reject the
            # ENTIRE file (see nixos-deploy-state-metric's comment above for
            # the demonstrated case), so this is written to a temp file and
            # renamed into place atomically -- a failure partway through
            # never leaves a half-written .prom for the collector to trip
            # over.
            {
              echo "# HELP node_journal_disk_bytes Current on-disk size of the systemd journal (journalctl --disk-usage)."
              echo "# TYPE node_journal_disk_bytes gauge"
              echo "node_journal_disk_bytes{host=\"$HOST\"} $DISK_BYTES"

              ${journalMaxBytesMetricLines}
              echo "# HELP node_journal_oldest_entry_timestamp_seconds Unix timestamp of the oldest journal entry still retained (min Head realtime timestamp across all journal files)."
              echo "# TYPE node_journal_oldest_entry_timestamp_seconds gauge"
              echo "node_journal_oldest_entry_timestamp_seconds{host=\"$HOST\"} $OLDEST_SEC"

              # journalctl --header's output is human-readable, not a
              # stable API: if systemd rewords a field, the regexes above
              # silently match nothing and a naive collector would just
              # emit no metric, leaving the host looking healthy while
              # retention drifted unnoticed underneath it. This flag turns
              # that failure mode into a first-class, alertable series
              # instead -- 0 means the two metrics above are stale/wrong for
              # this scrape, not "no data".
              echo "# HELP node_journal_metrics_ok Whether this collector run successfully parsed journalctl's output (0 = parse failure; node_journal_disk_bytes / node_journal_oldest_entry_timestamp_seconds are unreliable for this scrape)."
              echo "# TYPE node_journal_metrics_ok gauge"
              echo "node_journal_metrics_ok{host=\"$HOST\"} $OK"
            } > "$TMP"
            mv "$TMP" "$OUT"
          '';
        };
      };

      # Report the firmware's UEFI variable store so exhaustion is visible
      # before it blocks something.
      #
      # fredhub (Framework Desktop, Insyde 0.774) sat at 5,923 B free of a
      # 151,464 B store with nothing in the fleet saying so. The only symptom
      # was fwupd refusing the dbx update with "Not enough efivarfs space,
      # requested 30.7 kB and got 5.9 kB" -- an error that names fwupd rather
      # than the variable store, and which surfaces only when someone runs
      # `fwupdmgr update` by hand. FwupdUpdatesAvailable did fire, but it says
      # "an update is available", which is indistinguishable from the ordinary
      # case of nobody having applied one yet.
      #
      # That firmware never garbage-collects stale variable records on its own:
      # the 2026-06-30 dbx write consumed 24,629 B and not a byte came back
      # across any reboot or the 2026-08-04 capsule update. It reclaims only
      # when a write provokes a real EFI_OUT_OF_RESOURCES, which is what
      # scripts/efivars-force-gc.sh does deliberately (84,819 B recovered on
      # fredhub, 2026-09-18). Because each dbx append rewrites the entire
      # record, the store refills on every firmware update, so this needs a
      # standing signal rather than a one-time cleanup.
      #
      # Not gated on a Nix-level predicate: whether efivarfs exists is a
      # runtime property, and `boot.loader.*` does not answer it -- fredvps
      # runs grub, and a UEFI machine booted in legacy mode has no efivarfs at
      # all. A host without the directory deletes its textfile so a stale
      # reading cannot outlive the condition it described.
      efivars-space-metric = {
        description = "Emit UEFI variable store (efivarfs) capacity metrics";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "efivars-space-metric.sh" ''
            set -u

            HOST="${config.networking.hostName}"
            EFIVARS=/sys/firmware/efi/efivars
            TEXTFILE_DIR=/var/lib/node_exporter/textfiles
            OUT="$TEXTFILE_DIR/efivars_space.prom"
            TMP="$OUT.tmp"

            mkdir -p "$TEXTFILE_DIR"

            if [ ! -d "$EFIVARS" ]; then
              rm -f "$OUT"
              exit 0
            fi

            # efivarfs answers statfs from the firmware's QueryVariableInfo()
            # with a fundamental block size of 1, so these counts are already
            # bytes: %b is total variable storage, %f the remaining size. %f is
            # deliberately the reported figure rather than %a, because %f is
            # what fwupd compares against and what the kernel's own headroom
            # check in efi_query_variable_store() reads.
            TOTAL=$(stat -f -c %b "$EFIVARS" 2>/dev/null || echo "")
            FREE=$(stat -f -c %f "$EFIVARS" 2>/dev/null || echo "")

            # Firmware whose QueryVariableInfo() returns EFI_UNSUPPORTED, and
            # the alternative efivars backends that implement no statfs at all,
            # yield empty or zero here. Emitting free=0 in that case would be
            # indistinguishable from a genuinely full store and would raise
            # EfivarsSpaceLow forever on a host that has no such problem.
            VALID=1
            for value in "$TOTAL" "$FREE"; do
              case "$value" in
                "" | *[!0-9]*) VALID=0 ;;
              esac
            done

            if [ "$VALID" -eq 0 ] || [ "$TOTAL" -eq 0 ]; then
              rm -f "$OUT"
              exit 0
            fi

            {
              echo "# HELP efivars_total_bytes Total UEFI variable storage reported by the firmware, in bytes."
              echo "# TYPE efivars_total_bytes gauge"
              echo "efivars_total_bytes{host=\"$HOST\"} $TOTAL"
              echo "# HELP efivars_free_bytes Remaining UEFI variable storage reported by the firmware, in bytes."
              echo "# TYPE efivars_free_bytes gauge"
              echo "efivars_free_bytes{host=\"$HOST\"} $FREE"
            } > "$TMP"
            mv "$TMP" "$OUT"
          '';
        };
      };
    }
    // lib.optionalAttrs config.services.fwupd.enable {
      fwupd-updates-metric = {
        description = "Emit fwupd available-firmware-updates metrics";
        # Ordering only — `after=` does NOT trigger fwupd-refresh. We rely on
        # the upstream fwupd-refresh.timer (daily, persistent) to keep LVFS
        # metadata current; this service simply consumes whatever metadata
        # exists on disk when it fires (every 30 minutes).
        after = [ "fwupd-refresh.service" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = pkgs.writeShellScript "fwupd-updates-metric.sh" ''
            set -u
            FWUPDMGR=${config.services.fwupd.package}/bin/fwupdmgr
            GDBUS=${lib.getExe' pkgs.glib.bin "gdbus"}
            JQ=${pkgs.jq}/bin/jq
            HOST="${config.networking.hostName}"
            OUT=/var/lib/node_exporter/textfiles/fwupd_updates.prom
            TMP="$OUT.tmp"

            mkdir -p /var/lib/node_exporter/textfiles

            # With --json, `get-updates` prints the device list (empty
            # Releases when there is nothing to install) and exits 0 whenever
            # it could ask the daemon; the "nothing to do" exit 2 belongs to
            # the human-readable mode only (fwupd 2.1 src/fu-util.c). So any
            # non-zero exit, or output that is not a device list, is a failed
            # scrape. It used to be read as "no updates", which silenced
            # FwupdUpdatesAvailable / FwupdCriticalUpdate for as long as
            # fwupd kept failing. Now the counts are left out and
            # fwupd_updates_scrape_success says 0 (FwupdUpdatesScrapeFailing).
            # stderr goes to the journal.
            RC=0
            JSON=$("$FWUPDMGR" get-updates --json) || RC=$?
            OK=0
            if [ "$RC" -eq 0 ] &&
              printf '%s' "$JSON" | "$JQ" -e '.Devices | type == "array"' >/dev/null 2>&1; then
              OK=1
            else
              echo "fwupdmgr get-updates --json failed (exit $RC) or returned no device list" >&2
            fi

            # That exit 0 is not the whole story: the JSON path asks for each
            # supported device's upgrades and silently skips the device on ANY
            # error -- including the normal "nothing to do", so its output
            # cannot tell "no updates" from "lookup failed". Ask the daemon
            # for each supported device directly and judge by the D-Bus error
            # name, which is API: NothingToDo is the healthy answer, anything
            # else means this device was not checked.
            if [ "$OK" -eq 1 ]; then
              # Two steps, not a pipe: this script has no pipefail, so a
              # failing fwupdmgr would hide behind jq's exit 0 on empty input.
              IDS=""
              if ! DEVICES=$("$FWUPDMGR" get-devices --json) ||
                ! IDS=$(printf '%s' "$DEVICES" | "$JQ" -r '
                  if (.Devices | type) == "array" then .Devices[] else error("no device list") end
                  | select((.Flags // []) | index("supported")) | .DeviceId'); then
                OK=0
                echo "fwupdmgr get-devices --json failed or returned no device list" >&2
              fi
              for ID in $IDS; do
                ERR=$("$GDBUS" call --system --dest org.freedesktop.fwupd --object-path / \
                  --method org.freedesktop.fwupd.GetUpgrades "$ID" 2>&1 >/dev/null) && continue
                case "$ERR" in
                  *GDBus.Error:org.freedesktop.fwupd.NothingToDo:*) ;;
                  *)
                    OK=0
                    echo "GetUpgrades failed for device $ID: $ERR" >&2
                    ;;
                esac
              done
            fi

            {
              echo "# HELP fwupd_updates_scrape_success Whether fwupdmgr get-updates succeeded; the update metrics are only present when it did."
              echo "# TYPE fwupd_updates_scrape_success gauge"
              echo "fwupd_updates_scrape_success{host=\"$HOST\"} $OK"
            } > "$TMP"

            if [ "$OK" -eq 1 ]; then
              COUNT=$(printf '%s' "$JSON" | "$JQ" '[.Devices[]?.Releases[0]?] | map(select(. != null)) | length')
              {
                echo "# HELP fwupd_updates_available Total firmware updates available on this host."
                echo "# TYPE fwupd_updates_available gauge"
                echo "fwupd_updates_available{host=\"$HOST\"} $COUNT"
                echo "# HELP fwupd_device_update_info Per-device firmware update info (value is always 1; metadata in labels)."
                echo "# TYPE fwupd_device_update_info gauge"
                # Prometheus exposition format requires label values to escape
                # backslash, double-quote, and newline. Order matters: escape
                # backslashes first or you'll double-escape the ones added by
                # the quote/newline steps.
                echo "$JSON" | "$JQ" -r --arg host "$HOST" '
                  def promesc:
                    tostring
                    | gsub("\\\\"; "\\\\")
                    | gsub("\""; "\\\"")
                    | gsub("\n"; "\\n");
                  .Devices[]?
                  | select(.Releases[0]? != null)
                  | . as $d
                  | .Releases[0] as $r
                  | "fwupd_device_update_info{host=\"\($host | promesc)\",device=\"\(($d.Name // "unknown") | promesc)\",vendor=\"\(($d.Vendor // "unknown") | promesc)\",version_current=\"\(($d.Version // "") | promesc)\",version_available=\"\(($r.Version // "") | promesc)\",urgency=\"\(($r.Urgency // "unknown") | ascii_downcase | promesc)\"} 1"
                '
              } >> "$TMP"
            fi
            mv "$TMP" "$OUT"
          '';
        };
      };
    };

    timers = {
      nixos-needs-reboot-metric = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/10"; # run every 10 minutes
        };
      };

      nixos-deploy-state-metric = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Every 10 minutes. One conditional-GET-friendly fetch of a small
          # JSON file per host; raw.githubusercontent.com serves it from a CDN,
          # so this is far cheaper than the two unauthenticated api.github.com
          # calls per host per run that this replaces (those were also subject
          # to a 60/hour/IP rate limit the whole fleet shared behind one NAT).
          OnCalendar = "*:0/10";
          Persistent = true;
          # Without this the whole fleet fetches on the same wall-clock minute.
          RandomizedDelaySec = "120";
        };
      };

      node-journal-metrics = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Every 15 minutes; both journalctl calls run in ~2ms so cost isn't
          # a reason to go coarser, and retention drift is a slow-moving
          # signal that doesn't need finer resolution than that.
          OnCalendar = "*:0/15";
          Persistent = true;
        };
      };

      efivars-space-metric = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Every 30 minutes. The value only moves when something writes an EFI
          # variable, which is a firmware-update-frequency event, so this is
          # already far finer than the signal warrants -- it is cheap (two
          # statfs calls) and matches fwupd-updates-metric below so the two
          # firmware signals stay in step.
          OnCalendar = "*:0/30";
          Persistent = true;
        };
      };
    }
    // lib.optionalAttrs config.services.fwupd.enable {
      fwupd-updates-metric = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*:0/30"; # every 30 minutes — firmware changes infrequently
          Persistent = true;
        };
      };
    };
  };

  services = {
    #########################################################
    # Node Exporter
    #########################################################
    prometheus.exporters.node = {
      enable = true;
      # openFirewall only for LAN nodes; an internet-facing node is scraped
      # over Tailscale, which does not traverse nixos-fw's port rules.
      openFirewall = !config.deployment.internetFacing;
      listenAddress = bindAddress;
      port = 9100;

      enabledCollectors = [
        "cpu"
        "meminfo"
        "diskstats"
        "filesystem"
        "loadavg"
        "netdev"
        "systemd"
        "textfile"
      ];

      extraFlags = [
        "--collector.textfile.directory=/var/lib/node_exporter/textfiles"

        # Drops NAS mounts from the filesystem collector. See
        # `filesystemTypesExcluded` above for why this is done at the source
        # rather than in each query.
        "--collector.filesystem.fs-types-exclude=^(${filesystemTypesExcluded})$"

        # The systemd collector does not emit node_systemd_service_restart_total
        # unless this is set. Without it the DockerUnitFlapping alert selects
        # a metric that does not exist and silently never fires.
        "--collector.systemd.enable-restarts-metrics"
      ];
    };
  };

  networking.firewall.allowedTCPPorts = lib.optionals (!config.deployment.internetFacing) [
    9100 # node_exporter
  ];
}
