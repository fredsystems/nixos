# modules/monitoring/agent/alloy.nix
#
# Grafana Alloy log shipper.  Replaces promtail, which was removed from
# nixpkgs in 25.11 → 26.05 (upstream EOL).
#
#   * Tails the systemd journal at /var/log/journal.
#   * Forwards to the Loki master at 192.168.31.20:5678 (tenant: default).
#   * Relabels journal `_SYSTEMD_UNIT` → `unit`. Two further rules map
#     `_CONTAINER_NAME` / `_CONTAINER_ID`, but both are inert -- those fields
#     came from dockerd's journald log driver, which this fleet no longer uses.
#     Container logs arrive as `unit="docker-<name>.service"` instead. See the
#     note on those rules below before relying on a `container` label.
#
# Alloy is deliberately a dumb shipper: it extracts no metrics and exposes
# nothing for Prometheus to scrape.  Log-derived alerting is evaluated
# centrally by the Loki ruler on corehub
# (modules/monitoring/master/loki-ruler.nix), so that tuning a pattern is a
# one-host deploy rather than a fleet-wide one.
#
# This module previously carried a `loki.process "docker"` block that
# incremented `sdr_service_failure_total` and `feeder_upstream_failure_total`
# counters.  Those counters were unreachable in three independent ways:
# Alloy's HTTP listener binds 127.0.0.1:12345 only, no Prometheus scrape job
# for Alloy ever existed, and the alert rules referred to them by their old
# `promtail_custom_` prefix.  The block and its firewall opening are removed
# rather than repaired.  Note that log shipping itself was never affected --
# `loki.write` is an outbound push and needs no inbound listener, which is
# why the roaming laptop works the same way.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # nginx's access log is a FILE, not a journal stream. nginx writes it via
  # its compiled-in default path (there is no access_log directive in the
  # generated config), and only stderr goes to the journal -- so the journal
  # source below never sees a single request line.
  #
  # That matters because the 444s emitted by the probe-blocking rule are the
  # raw record of who is scanning us, and they are what the nginx-probe
  # fail2ban jail keys on. Without this source the security dashboard can
  # show that bans happened but not what provoked them.
  #
  # Redirecting nginx to log to stdout instead would put it in the journal
  # for free, but fail2ban's jails read the file, so that would mean moving
  # them onto a journal backend at the same time. Tailing the file is the
  # smaller change and leaves the jails untouched.
  nginxLogSource = lib.optionalString config.services.nginx.enable ''
    // nginx access log (file, not journal -- see the comment in alloy.nix).
    local.file_match "nginx" {
      path_targets = [{
        __path__ = "/var/log/nginx/access.log",
        job      = "nginx",
        hostname = "${config.networking.hostName}",
        host     = "${config.networking.hostName}",
        unit     = "nginx-access",
      }]
    }

    loki.source.file "nginx" {
      targets    = local.file_match.nginx.targets
      forward_to = [loki.write.default.receiver]
    }
  '';

  # Push-based node metrics: scrape node_exporter on loopback and
  # remote_write to the Prometheus master, instead of the master scraping this
  # host.
  #
  # Opt-in because it is the exception, not the rule. Every server has a
  # `<host>.local` AdGuard rewrite on corehub
  # (hosts/linux/corehub/configuration.nix), so the master resolves it from
  # real DNS and a pull works. The desktops have no such rewrite, so a pull
  # depends on mDNS -- avahi alive on the target, nss-mdns on the master, and
  # multicast on the wire -- and any one of those breaking presents as the host
  # being down. Pushing removes the name resolution from the path entirely:
  # there is nothing for the master to resolve.
  #
  # `instance` is forced to "<host>.local:9100", which is the address the
  # master used to scrape. That is deliberate -- it keeps the label set byte
  # identical to the pull-based series, so history is continuous across the
  # switch and no dashboard query or alert rule has to change.
  #
  # KNOWN GAP, read before enabling this on another host. `up` still exists:
  # prometheus.scrape synthesises it for the scrape IT performs, exactly as
  # Prometheus would, and remote_write ships it along with everything else --
  # verified on the live master, where a pushing host reads up=1 and carries
  # scrape_samples_scraped too. It even reads 0 correctly if node_exporter
  # itself dies while Alloy keeps running.
  #
  # What changes is what happens when the host stops reporting ALTOGETHER.
  # A scraped host gets up=0 written for the scrape Prometheus attempted and
  # failed. Nothing attempts anything here, so the series just stops arriving,
  # goes stale, and drops out of the instant vector. It never reads DOWN; it
  # vanishes, and a panel keyed on `up` empties rather than turning red.
  #
  # So liveness for such a host is the AGE of its metrics, not `up`. The fleet
  # overview's Last Seen column exists for that. Note that `time() -
  # node_time_seconds` alone cannot express it -- the series leaves the instant
  # vector about 5 minutes after its last sample, well before any useful
  # threshold -- so it needs last_over_time to carry the value across the gap.
  #
  # Appended to the config text rather than interpolated into it, and with its
  # own leading newline. Interpolating `''${metricsConfig}` on a line of its own
  # would leave that line's indentation and newlines behind when the string is
  # empty, so every host importing this module -- all of which have it
  # disabled -- would get an agent.alloy that differs from the current one by
  # trailing whitespace alone. That is a changed store path, a changed
  # alloy.service, and a changed system closure, i.e. a full fleet redeploy to
  # ship nothing. Verified: fredvps's toplevel moved on the first attempt and
  # stops moving with this form.
  metricsConfig = lib.optionalString config.monitoring.alloy.remoteWrite.enable ''

    // Scrape the local node_exporter over loopback.
    prometheus.scrape "node_exporter" {
      targets         = [
        {"__address__" = "localhost:${toString config.services.prometheus.exporters.node.port}"},
      ]
      forward_to      = [prometheus.relabel.node_exporter.receiver]
      scrape_interval = "15s"
    }

    // Stamp the labels the master would have attached from its scrape config.
    prometheus.relabel "node_exporter" {
      forward_to = [prometheus.remote_write.default.receiver]

      rule {
        target_label = "hostname"
        replacement  = "${config.networking.hostName}"
      }
      rule {
        target_label = "role"
        replacement  = "${config.deployment.role}"
      }
      rule {
        target_label = "exporter"
        replacement  = "node"
      }
      rule {
        target_label = "job"
        replacement  = "node"
      }
      rule {
        target_label = "instance"
        replacement  = "${config.networking.hostName}.local:${toString config.services.prometheus.exporters.node.port}"
      }
    }

    // Push to the central Prometheus master. Requires
    // --web.enable-remote-write-receiver there, which prometheus.nix sets.
    prometheus.remote_write "default" {
      endpoint {
        url = "http://192.168.31.20:9090/api/v1/write"
      }
    }
  '';

  baseConfig = ''
    // Journal source: tail systemd journal and emit Loki entries.
    loki.source.journal "journal" {
      path          = "/var/log/journal"
      forward_to    = [loki.write.default.receiver]
      relabel_rules = loki.relabel.journal.rules
      labels        = {
        job      = "journal",
        hostname = "${config.networking.hostName}",
        host     = "${config.networking.hostName}",
      }
    }

    // Relabel journal metadata into stable Loki labels.
    loki.relabel "journal" {
      forward_to = []

      rule {
        source_labels = ["__journal__systemd_unit"]
        target_label  = "unit"
      }
      // These two are INERT, and were already inert before the log-driver
      // change described below. Recorded rather than deleted because the
      // reasoning is worth keeping.
      //
      // _CONTAINER_NAME and _CONTAINER_ID are attached by dockerd's journald
      // log driver, not by systemd, so they only ever appeared on the
      // duplicate copy of each container's output that dockerd wrote directly
      // (see the long comment in modules/services/adsb-docker-units.nix).
      // Verified against the live Loki instance on 2026-08-18: its /labels
      // endpoint lists only filename, host, hostname, job, service_name and
      // unit -- no `container` label has ever existed there, so nothing has
      // ever queried one.
      //
      // As of the switch to `log-driver = "local"`, dockerd no longer writes
      // to the journal at all, so these fields cannot appear even in
      // principle. Container output still reaches Loki via each container's
      // wrapper unit as unit="docker-<name>.service", which is what the nine
      // Loki alert rules and the Container Logs dashboard panel select on.
      //
      // Left in place deliberately: a relabel rule whose source label is
      // absent is a no-op, so these cost nothing, and keeping them means the
      // config still does the right thing if a host is ever moved back to the
      // journald driver. Do not "fix" them by adding a container label to
      // queries -- there is nothing to query.
      rule {
        source_labels = ["__journal__container_name"]
        target_label  = "container"
      }
      rule {
        source_labels = ["__journal__container_id"]
        target_label  = "container_id"
      }
    }

    ${nginxLogSource}

    // Push to the central Loki master.
    loki.write "default" {
      endpoint {
        url       = "http://192.168.31.20:5678/loki/api/v1/push"
        tenant_id = "default"
      }
    }
  '';

  alloyConfig = pkgs.writeText "agent.alloy" (baseConfig + metricsConfig);
in
{
  options.monitoring.alloy.remoteWrite.enable = lib.mkEnableOption ''
    pushing this host's node_exporter metrics to the Prometheus master via
    Alloy remote_write, instead of the master scraping it.

    For hosts whose `<host>.local` name is not in corehub's AdGuard rewrites,
    so that a pull would depend on mDNS. A host with this enabled must also be
    excluded from the `node` scrape job in
    modules/monitoring/master/prometheus.nix, or the master and this host both
    produce the same series. Note that such a host's `up` goes absent rather
    than to 0 when it stops reporting, so it never reads DOWN -- see the
    comment on metricsConfig above
  '';

  config = {
    # Alloy module uses DynamicUser=true + StateDirectory=alloy +
    # SupplementaryGroups=["systemd-journal"], so the user, state dir, and
    # journal access are all handled by the upstream module.  No firewall port
    # is opened: nothing needs to reach Alloy inbound.

    services.alloy = {
      enable = true;
      configPath = alloyConfig;
    };

    # /var/log/nginx/access.log is nginx:nginx 0640, and Alloy runs as a
    # DynamicUser whose only supplementary group is systemd-journal. Without
    # this it cannot open the file, and loki.source.file fails silently -- the
    # dashboard would show an empty panel with no error anywhere obvious.
    systemd.services.alloy.serviceConfig.SupplementaryGroups = lib.mkIf config.services.nginx.enable [
      config.services.nginx.group
    ];

    # remoteWrite scrapes node_exporter over loopback, so node_exporter has to
    # be there. Every host that imports this module gets it from
    # profiles/desktop.nix or the agent profile, but the dependency is real and
    # silent if it is ever not: Alloy would push an empty metric set and the
    # host would look stale rather than misconfigured.
    assertions = [
      {
        assertion =
          config.monitoring.alloy.remoteWrite.enable -> config.services.prometheus.exporters.node.enable;
        message = ''
          ${config.networking.hostName}: monitoring.alloy.remoteWrite.enable is
          set, but services.prometheus.exporters.node.enable is not. Alloy
          scrapes node_exporter on localhost to get something to push, so
          without it this host would push nothing at all.
        '';
      }
    ];
  };
}
