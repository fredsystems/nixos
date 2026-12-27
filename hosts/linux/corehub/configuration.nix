{
  config,
  lib,
  ...
}:
let
  # Restart the consuming container when its --env-file secret changes.
  # See modules/services/mk-container-secret.nix for why this is declared
  # here rather than derived inside adsb-docker-units.nix.
  inherit (import ../../../modules/services/mk-container-secret.nix)
    mkContainerSecret
    ;

  # Map of <bare hostname> -> <answer IP>. Each entry produces both
  # `<name>.lan` and `<name>.local` AdGuard rewrites so that either
  # TLD works on the LAN. Keep this in sync with the nginx vhosts
  # below (which use matching serverAliases).
  # corehub took over sdrhub's LAN services and its 192.168.31.20 address in
  # Plan 05, so every `.20` below is this host. The sdrhub names in lanHosts
  # and the legacy vhost lists are kept because clients still use them.
  #
  # The SDRs and their containers live on adsbhub; the vhosts below
  # terminate here and proxy to it.
  adsbhubAddress = "192.168.31.206";

  lanHosts = {
    "sdrhub" = "192.168.31.20";
    "ai.sdrhub" = "192.168.31.20";
    "search.sdrhub" = "192.168.31.20";
    "karma.sdrhub" = "192.168.31.20";
    "tar1090.sdrhub" = "192.168.31.20";
    "dump978.sdrhub" = "192.168.31.20";
    "piaware.sdrhub" = "192.168.31.20";
    "jellyfin.sdrhub" = "192.168.31.20";
    "clipboard.sdrhub" = "192.168.31.20";
    "acarshub" = "192.168.31.24";
    "fredhub" = "192.168.31.14";
    "fredvps" = "5.161.253.151";
    "hfdlhub1" = "192.168.31.19";
    "hfdlhub2" = "192.168.31.17";
    "vdlmhub" = "192.168.31.23";
    "nvrhub" = "192.168.31.179";
    "adsbhub" = adsbhubAddress;
    "corehub" = "192.168.31.20";
  };

  mkRewrites =
    hosts:
    lib.concatLists (
      lib.mapAttrsToList (name: ip: [
        {
          enabled = true;
          domain = "${name}.lan";
          answer = ip;
        }
        {
          enabled = true;
          domain = "${name}.local";
          answer = ip;
        }
      ]) hosts
    );

  # The zone the wildcard certificate in ./acme.nix is issued for.
  #
  # This string must equal that certificate's name, because `useACMEHost`
  # below is keyed on it. Drift does NOT fail evaluation on its own -- the
  # nginx module would quietly declare a *second* certificate under whatever
  # name it was given, inheriting a null dnsProvider, and that only surfaces
  # as a failed issuance on the host. The assertion at the bottom of this file
  # turns that into a build error instead.
  internalDomain = "int.fredsystems.org";

  # Every nginx vhost on this host, keyed by the label it takes under
  # `internalDomain`. Each entry produces TWO server blocks:
  #
  #   <label>.int.fredsystems.org   the real one -- TLS, ACME, the proxying
  #   <legacy names>                a 308 to it, so old links keep working
  #
  # Generating both from one definition is the point: the serving config
  # exists once, so the two cannot drift, and retiring the plaintext layer
  # later is a matter of deleting `legacy` rather than deleting a vhost and
  # hoping nothing referenced it.
  #
  # Fields:
  #   legacy         plaintext names that must keep working. Head becomes the
  #                  server block's name, tail its serverAliases. An EMPTY list
  #                  means no plaintext block is generated at all -- for a
  #                  service that never had a `.lan` name to be compatible with.
  #   legacyDefault  make the plaintext block port 80's default_server.
  #   vhost          the serving configuration; gains forceSSL + useACMEHost.
  #
  # REACHING adguard AND grafana WHEN DNS IS BROKEN
  #
  # Those two entries have `legacy = [ ]`, bind loopback, and have had their
  # firewall openings removed, so a name under internalDomain is their only
  # entry point -- and that name is answered by an AdGuard rewrite. During the
  # DNS fault this host's monitoring exists to catch, the AdGuard admin UI is
  # therefore unreachable by the very mechanism that is broken, and Grafana with
  # it. That is a real circularity, so the escape hatch is written down here
  # rather than rediscovered under pressure.
  #
  # SSH still works: it needs no name resolution and no nginx. Forward the
  # loopback ports and use 127.0.0.1 in the browser.
  #
  #   ssh -N -L 3003:127.0.0.1:3003 -L 3333:127.0.0.1:3333 192.168.31.20
  #
  # then http://127.0.0.1:3003/ for AdGuard and http://127.0.0.1:3333/ for
  # Grafana. Plaintext is fine: the only wire is the SSH tunnel. Both ports are
  # the ones the vhosts below read out of the service definitions, so if either
  # is retuned this command needs the same edit.
  #
  # Note Grafana's `root_url` is the TLS name, so it will emit absolute links
  # back to grafana.int.fredsystems.org that do not resolve. Log in and use the
  # UI; do not follow redirects out of it. AdGuard has no such problem.
  #
  # Tailscale is the other route in, and is the one to use from off the LAN. Use
  # the tailnet IP (`ssh 100.x.y.z`) rather than the MagicDNS name unless the
  # client is running tailscaled itself: the `tailc21fc7.ts.net` forward-zone in
  # unbound below is only reached THROUGH AdGuard, so it is broken by the same
  # fault. A Tailscale client resolves MagicDNS against its own local
  # 100.100.100.100 and is unaffected; anything else is not.
  migratedVhosts = {
    # Landing page. Also the plaintext default, so an unknown Host (a raw IP,
    # say) still lands here rather than on whichever vhost sorts first.
    sdrhub = {
      legacyDefault = true;
      legacy = [
        "sdrhub.lan"
        "sdrhub.local"
        "localhost"
      ];
      vhost = {
        root = ./html;

        locations = {
          "/" = {
            index = "index.html";
          };

          # The landing page's repository jump box reads this.
          #
          # github-ci-exporter runs on this same host (it comes in with
          # ../../../modules/monitoring/master) bound to loopback, because it
          # holds a GitHub token. That posture is unchanged here: this is an
          # *exact-match* location, so it exposes precisely one read-only
          # JSON document and nothing else on the exporter. A prefix match
          # would publish /metrics -- which names every repository, workflow
          # and open PR -- to anything that can reach this vhost.
          #
          # An exact-match location also wins over the `/` static root above
          # regardless of ordering, so this cannot be shadowed by a file that
          # later lands in ./html.
          #
          # Proxying rather than having the page call api.github.com directly
          # keeps the fleet to one GitHub scraper and one token: the exporter
          # already enumerates these repositories every five minutes, and its
          # ETag cache means the index costs no extra API calls. A browser
          # doing it would burn the unauthenticated 60/hour budget, shared
          # across every device on the LAN, on ~350 paginated repositories.
          #
          # The listen address is read from the service definition rather than
          # hardcoded, the same way the karma and grafana vhosts do it, so the
          # proxy target cannot drift out of sync with the server it proxies.
          "= /repos.json" = {
            proxyPass = "http://${config.services.github-ci-exporter.listen}/repos.json";
          };

          "/dozzle/" = {
            proxyPass = "http://192.168.31.20:9999";
            extraConfig = "proxy_redirect / /dozzle/;";
          };

          "/graphs/" = {
            proxyPass = "http://${adsbhubAddress}:8080/graphs1090/";
          };

          # fr24 and planefinder are reached on their published container
          # ports, with no vhost of their own, so these redirects stay
          # plaintext. Giving them names under internalDomain would be a
          # straightforward follow-up; they are feeder status pages carrying
          # no credentials, which is why they are not in this pass.
          "/fr24/" = {
            return = "302 http://${adsbhubAddress}:8082/";
          };

          "/fr24" = {
            return = "302 http://${adsbhubAddress}:8082/";
          };

          "/planefinder/" = {
            return = "302 http://${adsbhubAddress}:8087/";
          };

          "/planefinder" = {
            return = "302 http://${adsbhubAddress}:8087/";
          };

          # Karma serves its assets from absolute paths, so a sub-path proxy
          # would break them. Redirect to the dedicated vhost instead, the
          # same approach used for fr24 and planefinder above.
          "/karma/" = {
            return = "302 https://karma.${internalDomain}/";
          };

          "/karma" = {
            return = "302 https://karma.${internalDomain}/";
          };

          "/acarshub/" = {
            proxyPass = "http://${adsbhubAddress}:8085/";
            extraConfig = ''
              proxy_http_version 1.1;
              proxy_set_header Upgrade $http_upgrade;
              proxy_set_header Connection $connection_upgrade;
            '';
          };

          "/acarshub-test/" = {
            proxyPass = "http://${adsbhubAddress}:8086/";
            extraConfig = ''
              proxy_http_version 1.1;
              proxy_set_header Upgrade $http_upgrade;
              proxy_set_header Connection $connection_upgrade;
            '';
          };
        };
      };
    };

    # tar1090, dump978 and piaware all serve assets from absolute paths
    # (/data, /chunks, /db, ...). Sub-path proxying breaks them, so each keeps
    # its own vhost.
    tar1090 = {
      legacy = [
        "tar1090.sdrhub.lan"
        "tar1090.sdrhub.local"
      ];
      vhost.locations."/".proxyPass = "http://${adsbhubAddress}:8080";
    };

    # Airspy-only tar1090. New, so there are no `.lan` names to keep working.
    tar1090-airspy = {
      legacy = [ ];
      vhost.locations."/".proxyPass = "http://${adsbhubAddress}:8088";
    };

    dump978 = {
      legacy = [
        "dump978.sdrhub.lan"
        "dump978.sdrhub.local"
      ];
      vhost.locations."/".proxyPass = "http://${adsbhubAddress}:8083";
    };

    piaware = {
      legacy = [
        "piaware.sdrhub.lan"
        "piaware.sdrhub.local"
      ];
      vhost.locations."/".proxyPass = "http://${adsbhubAddress}:8084";
    };

    # degoog. Search queries are worth protecting on their own, and the
    # container carries a settings password.
    search = {
      legacy = [
        "search.sdrhub.lan"
        "search.sdrhub.local"
      ];
      vhost.locations."/".proxyPass = "http://127.0.0.1:4444";
    };

    # Karma alert dashboard. Bound to loopback by
    # modules/monitoring/master/karma.nix and reached only through here, so it
    # needs no firewall port of its own. The port is read from the service
    # definition rather than hardcoded.
    #
    # Karma pushes live alert updates over a websocket, hence the upgrade
    # headers (the $connection_upgrade map is defined in appendHttpConfig).
    karma = {
      legacy = [
        "karma.sdrhub.lan"
        "karma.sdrhub.local"
      ];
      vhost.locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.karma.settings.listen.port}";
        extraConfig = ''
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;
        '';
      };
    };

    # AdGuard Home's admin UI. Bound to loopback by the services.adguardhome
    # block above, which also drops the firewall opening it used to have.
    #
    # No `legacy` names, same reasoning as grafana: it was only ever reached as
    # http://192.168.31.20:3000/, an address and port rather than a name, so
    # there is no `.lan` vhost to preserve and inventing one would mean creating
    # a plaintext entry point for the LAN's DNS control plane.
    #
    # The address is read from the service definition rather than hardcoded, so the
    # proxy target cannot drift away from the bind.
    adguard = {
      legacy = [ ];
      vhost.locations."/" = {
        proxyPass = "http://${config.services.adguardhome.settings.http.address}";
        extraConfig = ''
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;
        '';
      };
    };

    # Grafana. Bound to loopback by modules/monitoring/master/grafana.nix, which
    # also drops the firewall opening it used to need, so this vhost is now the
    # only way in.
    #
    # No `legacy` names, unlike every other entry here. Grafana was never
    # reached by hostname -- it was http://sdrhub.lan:3333/, a port rather than
    # a name -- so there is no `.lan` vhost to preserve and inventing one would
    # mean creating a fresh plaintext entry point for the one service on this
    # host that carries admin credentials. The old URL stops working, which is
    # the point; the landing page link is updated to match.
    #
    # The port is read from the service definition rather than hardcoded, the
    # same way the karma vhost does it, so the proxy target cannot drift out of
    # sync with the server it proxies to.
    #
    # Grafana Live pushes dashboard updates over a websocket on /api/live/ws,
    # hence the upgrade headers (the $connection_upgrade map is defined in
    # appendHttpConfig).
    grafana = {
      legacy = [ ];
      vhost.locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.grafana.settings.server.http_port}";
        extraConfig = ''
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;
        '';
      };
    };

    # Home Assistant. Bound to loopback by ./home-automation/home-assistant.nix,
    # which trusts X-Forwarded-For from 127.0.0.1 only, so this vhost is the
    # only way in. New, so no `legacy` names. The frontend and the companion
    # app both live on a websocket at /api/websocket, hence the upgrade
    # headers.
    ha = {
      legacy = [ ];
      # Home Assistant's Prometheus exporter has no login
      # (./home-automation/monitoring.nix); only corehub's Prometheus reads
      # it, over loopback.
      vhost.locations."= /api/prometheus".return = "404";
      vhost.locations."/" = {
        proxyPass = "http://127.0.0.1:${toString config.services.home-assistant-reconciler.port}";
        extraConfig = ''
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;
        '';
      };
    };

    # Prometheus.
    #
    # UNLIKE grafana and adguard above, this does NOT come with the service
    # being moved to loopback and its firewall port dropped. Port 9090 stays
    # open on the LAN, because daytona remote-writes to
    # http://192.168.31.20:9090/api/v1/write
    # (hosts/linux/daytona/configuration.nix) -- a cross-host write that a
    # loopback bind would break. So this vhost is an ADDITIONAL, encrypted way
    # in, not a replacement for the plaintext port. Anything reachable on the
    # LAN can still speak to :9090 directly.
    #
    # `legacy = [ ]`, same reasoning as grafana and adguard: Prometheus was
    # only ever reached as http://192.168.31.20:9090/, an address and a port
    # rather than a name, so there is no `.lan` vhost to preserve.
    #
    # basicAuth, which no other vhost on this host uses. Prometheus ships no
    # authentication whatsoever, and `--web.enable-admin-api` is set in
    # modules/monitoring/master/prometheus.nix, so an unauthenticated TLS name
    # would be a second route to /api/v1/admin/tsdb/delete_series. Grafana and
    # AdGuard both have their own logins and need no such wrapper.
    #
    # This is emphatically NOT a claim that Prometheus is now protected: the
    # open :9090 above is the honest hole, and basic auth here only ensures
    # the new name is not a *further* one. Closing the hole means repointing
    # daytona's remote-write at this vhost (with credentials) and then binding
    # Prometheus to loopback, which is a separate change.
    #
    # basicAuthFile rather than basicAuth: the latter takes a plaintext
    # attrset and renders it into the world-readable Nix store, which is the
    # same defect as the old hardcoded grafana secret_key. The file is a
    # bcrypt htpasswd from sops, owned by nginx.
    prometheus = {
      legacy = [ ];
      vhost = {
        basicAuthFile = config.sops.secrets."monitoring/prometheus_htpasswd".path;

        locations."/" = {
          # 127.0.0.1 rather than the LAN address: nginx and Prometheus are on
          # the same host, so there is no reason to leave the proxy hop on the
          # wire. The port is read from the service definition so the target
          # cannot drift from the bind.
          proxyPass = "http://127.0.0.1:${toString config.services.prometheus.port}";
        };
      };
    };

    # Clipboard payloads are whatever happened to be on a clipboard, so the
    # default 1m body limit is far too small once images are in play. The
    # upstream is loopback-only, so this vhost is the only way in.
    clipboard = {
      legacy = [
        "clipboard.sdrhub.lan"
        "clipboard.sdrhub.local"
      ];
      vhost.locations."/" = {
        proxyPass = "http://127.0.0.1:5033";
        extraConfig = ''
          client_max_body_size 512m;

          # Stream to the upstream instead of buffering. Auth happens in
          # SyncClipboard, not nginx, so with the default
          # proxy_request_buffering on any LAN client could push 512m of
          # body to disk before ever being told 401. Streaming lets the
          # upstream reject it immediately, and client_body_timeout bounds
          # a slow trickle (proxy_read_timeout only covers the response).
          proxy_request_buffering off;
          client_body_timeout 60s;
          proxy_read_timeout 300s;
        '';
      };
    };

    # Synology DSM on the RackStation, at 192.168.31.16 (the same host
    # modules/data/nas-mounts.nix mounts /volume1/* from).
    #
    # The landing page used to link to http://192.168.31.20/rackstation -- a
    # path nginx on THIS host has never served, so the link 404'd here without
    # ever reaching the NAS.
    #
    # No `legacy` names, same reasoning as adguard and grafana: the old link was
    # an address and a path rather than a name, so there is no `.lan` vhost to
    # preserve, and inventing one would mean creating a plaintext entry point
    # for the machine that stores everything.
    #
    # WHY THE UPSTREAM IS https ON 5001 RATHER THAN http ON 5000
    #
    # DSM's login is the NAS's admin credential. Proxying to :5000 would put it
    # on the LAN in cleartext on the corehub -> NAS hop while the browser showed
    # a padlock -- precisely the defect that moved ai and jellyfin off this host
    # (see externalTlsHosts below and hosts/linux/fredhub/nginx.nix).
    #
    # There the fix was to remove the hop. That is not available here: DSM is not
    # managed by this flake, so terminating TLS on the NAS would mean a
    # hand-made reverse-proxy entry and a certificate maintained outside this
    # repository, and until that was done by hand the name would serve a cert
    # error. Encrypting the hop needs nothing on the NAS, because DSM already
    # listens on 5001.
    #
    # It also keeps DSM's absolute self-links on https, since the connection DSM
    # sees is https. Talking to :5000 would have it emit http:// URLs back to a
    # forceSSL vhost.
    #
    # WHAT THIS DOES NOT ACHIEVE
    #
    # DSM presents Synology's stock certificate (CN=synology.com, issuer
    # "Synology Inc. CA"), which chains to nothing nginx trusts. So this hop is
    # encrypted but NOT authenticated: it stops a passive listener on the LAN,
    # not an active machine-in-the-middle able to impersonate the NAS to nginx.
    #
    # Closing that gap needs a certificate nginx can actually check, which means
    # either vendoring Synology's CA into this repo -- and re-vendoring it every
    # time DSM regenerates -- or issuing a real certificate on the NAS. The
    # latter is the real fix and is DSM-side work; this is deliberately the
    # version that is strictly better than what it replaces with no manual step.
    #
    # The browser is unaffected by any of that. It validates only the wildcard
    # this vhost serves, so nas.int.fredsystems.org shows no warning even though
    # https://192.168.31.16:5001/ directly does.
    nas = {
      legacy = [ ];
      vhost.locations."/" = {
        proxyPass = "https://192.168.31.16:5001";
        extraConfig = ''
          # nginx's default, written out because this is a security posture and
          # not an accident: see WHAT THIS DOES NOT ACHIEVE above. Turning it on
          # without also supplying a trusted certificate would break the vhost
          # entirely rather than harden it.
          proxy_ssl_verify off;

          # DSM pushes desktop notifications, File Station transfer progress and
          # the Container Manager terminal over websockets. recommendedProxySettings
          # sets `Connection ""` at http level, so the upgrade has to be
          # re-established per location ($connection_upgrade lives in
          # appendHttpConfig).
          proxy_http_version 1.1;
          proxy_set_header Upgrade $http_upgrade;
          proxy_set_header Connection $connection_upgrade;

          # File Station uploads are whole files, so there is no sensible
          # ceiling to pick -- and the 1m default would reject nearly all of
          # them with a 413 that DSM surfaces as a generic upload failure.
          client_max_body_size 0;

          # Stream to DSM rather than spooling a multi-gigabyte upload into
          # nginx's temp directory in full before the NAS sees a byte.
          proxy_request_buffering off;

          # The defaults are 60s. A large transfer, a package install or a
          # long-running DSM task legitimately outlasts that and would be cut
          # off with a 504.
          proxy_read_timeout 600s;
          proxy_send_timeout 600s;
        '';
      };
    };
  };

  # The serving half.
  tlsVirtualHosts = lib.mapAttrs' (
    name: def:
    lib.nameValuePair "${name}.${internalDomain}" (
      def.vhost
      // {
        forceSSL = true;
        useACMEHost = internalDomain;
      }
    )
  ) migratedVhosts;

  # The compatibility half: the old plaintext names, now doing nothing but
  # pointing at the new ones.
  #
  # 308, not 301. A 301 permits a client to replay the request as a GET, and
  # historically most do; 308 requires the method and body to be preserved.
  # That is irrelevant for the browser-facing vhosts and load-bearing for
  # clipboard, whose clients PUT and POST -- a 301 there would silently
  # degrade a clipboard upload into a GET.
  #
  # An explicit `return` rather than nginx's `globalRedirect`, which emits the
  # scheme of the *redirecting* server block. On these plaintext blocks that
  # yields `http://<new name>`, which the TLS vhost then has to bounce a
  # second time -- two round trips, the first still in the clear, which is
  # most of what this change exists to stop.
  #
  # WHAT THE REDIRECT DOES NOT FIX, FOR clipboard SPECIFICALLY
  #
  # A 308 only protects a client that has not sent anything yet. SyncClipboard
  # sends its HTTP Basic header preemptively rather than waiting for a 401, so a
  # client still configured with http://clipboard.sdrhub.lan puts the credential
  # on the wire in cleartext and only then reads the redirect. For that client
  # this compatibility layer removes nothing; it just makes the second attempt
  # encrypted.
  #
  # Two consequences, and neither is fixed by code in this file:
  #
  #   1. The SyncClipboard password must be treated as exposed and rotated once
  #      every client uses the HTTPS name and the `clipboard` entry's `legacy`
  #      list is emptied. Rotating before then re-exposes the new password by the
  #      same route. The value lives in the `docker/corehub/syncclipboard.env`
  #      sops secret and in each client's config.
  #   2. Deleting the legacy clipboard vhost is the actual fix, and is
  #      deliberately not done here: the mobile SyncClipboard clients are
  #      configured out-of-band and are not in this repository, so this would
  #      break them silently. Emptying `legacy` on the `clipboard` entry is the
  #      one-line change once they are migrated -- and the matching
  #      http://clipboard.sdrhub.local/ entry in
  #      modules/monitoring/master/blackbox.nix must go with it.
  #
  # HSTS is deliberately NOT the mitigation, despite being the obvious
  # suggestion. It is scoped to the host that sends it, so a header on
  # clipboard.int.fredsystems.org has no effect whatsoever on requests to
  # clipboard.sdrhub.lan -- a different name in a different, non-public zone.
  # It also cannot help here even in principle: the clients are native
  # SyncClipboard apps, not browsers, and do not implement HSTS. Meanwhile it
  # has a real cost on this host -- a failed renewal of the wildcard would leave
  # browsers unable to click through to adguard and grafana, which is exactly
  # when reaching the DNS control plane matters most. See the recovery note on
  # migratedVhosts above.
  legacyRedirectVirtualHosts = lib.mapAttrs' (
    name: def:
    lib.nameValuePair (lib.head def.legacy) (
      {
        serverAliases = lib.tail def.legacy;
        locations."/".return = "308 https://${name}.${internalDomain}$request_uri";
      }
      // lib.optionalAttrs (def.legacyDefault or false) { default = true; }
    )
    # Services with no legacy names get no plaintext server block. Filtered
    # rather than handled inside the mapper because `lib.head []` is an error,
    # and because "there is nothing to be backward-compatible with" is a
    # meaningfully different statement from "the redirect is empty".
  ) (lib.filterAttrs (_: def: def.legacy != [ ]) migratedVhosts);

  # AdGuard rewrites for the TLS names. Every migrated vhost answers on this
  # host, so they all resolve to it.
  #
  # Deliberately derived from migratedVhosts rather than emitted as a third
  # TLD by mkRewrites over lanHosts. Most of lanHosts is not served by nginx
  # at all (acarshub, fredvps, nvrhub, ... are plain DNS convenience for
  # reaching other machines), and giving those names under internalDomain
  # would advertise names that resolve but have no vhost, landing them on the
  # catch-all.
  #
  # Note the shape differs from the `.lan` names on purpose: the `sdrhub`
  # label is dropped, because `int.fredsystems.org` already says which network
  # this is and a wildcard only covers a single label level.
  tlsRewrites = lib.mapAttrsToList (name: _: {
    enabled = true;
    domain = "${name}.${internalDomain}";
    answer = "192.168.31.20";
  }) migratedVhosts;

  # TLS names under internalDomain that are served by a DIFFERENT host, so they
  # cannot come from migratedVhosts above -- that map is specifically the vhosts
  # this host's nginx terminates, and its answer is hardcoded to corehub.
  #
  # attic, ai and jellyfin live on fredhub and terminate TLS there rather than
  # being proxied through here. For attic that is the point: proxying would
  # leave the push token in cleartext on the corehub -> fredhub hop, which is the
  # whole thing it exists to prevent. ai and jellyfin had exactly that defect --
  # the client saw TLS while their logins crossed the LAN in the clear on the
  # second hop -- and the fix is to remove the hop rather than encrypt it. See
  # hosts/linux/fredhub/nginx.nix.
  #
  # nvr is the Frigate UI on nvrhub and is here for the same reason: Frigate has
  # its own login, so proxying it through this host would put those credentials
  # on the wire in the clear on the second hop. See
  # hosts/linux/nvrhub/nginx.nix.
  #
  # bluebubbles is the iMessage bridge on the Mac Studio (Plan 17), with its
  # own password and its own certificate: hosts/darwin/Freds-Mac-Studio/
  # bluebubbles.nix. It listens on :1234, so clients use
  # https://bluebubbles.int.fredsystems.org:1234. The address is the Mac
  # Studio's DHCP reservation on the router, not anything in this flake.
  externalTlsHosts = {
    attic = "192.168.31.14";
    ai = "192.168.31.14";
    jellyfin = "192.168.31.14";
    nvr = "192.168.31.179";
    bluebubbles = "192.168.31.42";
  };

  externalTlsRewrites = lib.mapAttrsToList (name: ip: {
    enabled = true;
    domain = "${name}.${internalDomain}";
    answer = ip;
  }) externalTlsHosts;

  # The plaintext `.lan` aliases for services that USED to be served here and
  # have since moved to another host.
  #
  # They still resolve to corehub (they are in lanHosts), so without these there
  # would be nothing listening for them and an old bookmark would get the
  # catch-all rather than a redirect. Same 308 the migratedVhosts entries emit,
  # pointing at whichever host now serves the name.
  relocatedLegacyVhosts =
    lib.mapAttrs'
      (
        name: legacy:
        lib.nameValuePair (lib.head legacy) {
          serverAliases = lib.tail legacy;
          locations."/".return = "308 https://${name}.${internalDomain}$request_uri";
        }
      )
      {
        ai = [
          "ai.sdrhub.lan"
          "ai.sdrhub.local"
        ];
        jellyfin = [
          "jellyfin.sdrhub.lan"
          "jellyfin.sdrhub.local"
        ];
      };
in
{
  imports = [
    ./hardware-configuration.nix
    ./acme.nix
    ../../../modules/secrets/sops.nix
    ../../../modules/services/adsb-docker-units.nix
    ../../../modules/monitoring/master
    ../../../modules/monitoring/agent
    ../../../modules/services/tailscale
    ../../../modules/data/docker-image-pins.nix
    ./home-ip-drift.nix
    ./home-automation
  ];

  deployment.role = "monitoring-master";

  sops_secrets.enable_secrets.enable = true;

  networking.hostName = "corehub";

  # Advertise the LAN subnet over Tailscale so that fredvps can reach
  # LAN-only services (Attic at 192.168.31.14, Loki at 192.168.31.20, etc.)
  # without any changes to those configs.
  # NOTE: after deploying, approve the advertised route in the Tailscale admin
  # console under Machines -> corehub -> Edit route settings.
  services.tailscale.extraUpFlags = [ "--advertise-routes=192.168.31.0/24" ];

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
  };

  ###########################################
  # Firewall
  ###########################################
  networking = {
    firewall = {
      allowedTCPPorts = [
        # DNS over TCP.
        #
        # Not optional: RFC 7766 makes TCP a required transport for every DNS
        # server, and it is how a resolver recovers when a UDP answer comes back
        # truncated (TC=1). Without it those names simply fail rather than
        # retrying, which is a silent, per-name, intermittent fault -- the worst
        # kind to notice.
        #
        # AdGuard has been listening on TCP 53 the whole time (`ss -tlnp` shows
        # AdGuardHome on `*:53`); only the firewall was dropping it, so this
        # opens an existing listener rather than exposing anything new. The
        # audience is unchanged too: UDP 53 was already open to the same LAN.
        #
        # Measured before adding, so the size of the problem is on record rather
        # than assumed. With unbound advertising `edns-buffer-size: 1232` (the
        # DNS Flag Day 2020 value), nothing in normal use truncates -- the root
        # DNSKEY, the largest realistic case, comes back at 1139 bytes. So this
        # is a correctness fix for the tail (long SPF/TXT chains, DNSSEC-heavy
        # zones, ANY queries), not a fix for anything currently failing, and it
        # is unrelated to the 2026-08-15/16 outages.
        #
        # Note there is deliberately no blackbox probe for this. The exporter
        # runs on this host, and traffic to corehub's own address arrives over
        # `lo`, which is in trustedInterfaces -- so a probe would pass whether or
        # not this rule existed, asserting something weaker than it appears to.
        #
        # Global rather than scoped to the LAN interface via
        # `networking.firewall.interfaces.<name>`, and that is a considered
        # choice rather than laziness. This host declares no interface names at
        # all -- `networking.useDHCP = true` in hardware-configuration.nix and
        # `networking.interfaces` evaluates to `{}` -- so scoping means
        # hardcoding a kernel-assigned name (`enp89s0`) that appears nowhere
        # else in the configuration. Get it wrong, or have it renamed by a NIC
        # or kernel change, and there is no rule at all: the default policy
        # drops, and the entire LAN loses DNS with a config that still builds
        # and deploys cleanly. That is the same class of silent, invisible-from-
        # reading-the-config fault as the AdGuard bind bug below.
        #
        # It would also narrow more than intended. `trustedInterfaces` on this
        # host is `[ "lo" ]` and nothing more -- verified, not assumed:
        #
        #   nix eval '.#nixosConfigurations.corehub.config.networking.firewall.trustedInterfaces'
        #
        # so `tailscale0` is NOT trusted and DNS reachable over the tailnet
        # depends on this global rule. Scoping to the LAN interface would
        # silently remove that while leaving the LAN exposure -- which is the
        # exposure -- exactly as it was.
        53
        80
        # nginx TLS, for the vhosts that have been migrated to the
        # int.fredsystems.org certificate. 80 stays open: the `.lan` vhosts
        # are still plaintext by design during the migration.
        443
        6379
        5432
      ];
      allowedUDPPorts = [ 53 ];
    };
  };

  # Hold this host back from a live `switch` whenever the DNS chain changes.
  #
  # AdGuard answers :53 for the entire LAN and Unbound is its only upstream,
  # so a restart of either takes name resolution away from every other host
  # -- including the machine running `colmena apply`, whose remaining SSH
  # connections resolve `<node>.local` and `fredclausen.com` through it. A
  # deploy that bounces DNS mid-run therefore breaks the deploys that have not
  # happened yet, and the failures surface on innocent nodes.
  #
  # Declared here rather than by hostname in the deploy script so that moving
  # DNS to another host moves this with it. See
  # modules/base/deployment-meta.nix for the mechanism.
  deployment.criticalUnits = {
    "adguardhome.service" = "the LAN's DNS server on :53";
    "unbound.service" = "AdGuard's only upstream resolver";
  };

  services = {
    ###########################################
    # Unbound DNS Resolver
    ###########################################
    unbound = {
      enable = true;

      settings = {
        remote-control = {
          control-enable = true;
        };

        server = {
          interface = [ "127.0.0.1" ];
          port = 5335;
          access-control = [ "127.0.0.1 allow" ];

          harden-glue = true;
          harden-dnssec-stripped = true;
          use-caps-for-id = false;
          prefetch = true;
          edns-buffer-size = 1232;
          tls-system-cert = true;
          tls-use-sni = true;

          # Both of these exist for the exporter in
          # modules/monitoring/master/unbound-exporter.nix, which asserts they
          # are on rather than silently producing a useless scrape.
          #
          # extended-statistics is what produces the rcode counters, including
          # num.answer.rcode.SERVFAIL. Without it unbound exposes NONE of them
          # -- verified by `unbound-control stats | grep -c rcode` returning 0 --
          # which meant the single number that would have quantified the
          # 2026-08-15 and 2026-08-16 outages was never collected. Upstream
          # notes it costs some time to track; on a home LAN's query volume that
          # is not measurable.
          #
          # statistics-cumulative makes the counters monotonic instead of being
          # cleared on read. Without it `unbound-control stats` RESETS every
          # counter, so the exporter and a human debugging by hand silently
          # destroy each other's numbers -- observed while investigating: a read
          # returned 91 queries and the next read, seconds later, returned 0.
          # Prometheus also wants counters that only go up.
          extended-statistics = true;
          statistics-cumulative = true;

          hide-identity = true;
          hide-version = true;

          # RIDING OUT AND RECOVERING FROM SHORT WAN BLIPS
          #
          # Fix for LAN-wide SERVFAIL outages on 2026-12-06 (05:39-05:51 and
          # 07:05-07:21). A brief upstream disruption -- too short to trip
          # UniFi's WAN failover probes -- killed the long-lived DoT
          # connections. Queries on the dead streams timed out, unbound marked
          # all four forward-addrs down at the maximum rto (120000), and with
          # `forward-first = false` it answered SERVFAIL instantly for every
          # name. Plain UDP `dig @1.1.1.1` worked the whole time; TLS to every
          # upstream verified fine from this host mid-outage.
          #
          # What stretched a blip into a quarter hour was infra-host-ttl, at its
          # default of 900s: unbound remembered the upstreams as down for that
          # long, and both outages lasted roughly that long.
          #
          # infra-keep-probing keeps sending probes to servers marked down
          # instead of waiting out the backoff, and the short infra-host-ttl
          # makes unbound forget a failure quickly. Together, the chain is back
          # within seconds of the WAN path working again.
          infra-keep-probing = true;
          infra-host-ttl = 60;

          # Serve answers that have expired from the cache when no upstream can
          # answer, per RFC 8767, instead of SERVFAILing names that were
          # resolved minutes ago. unbound still tries upstream first and only
          # falls back to the stale record after serve-expired-client-timeout
          # (1800ms default), so a healthy upstream always wins. A day is the
          # cut-off for how stale a record is allowed to be.
          #
          # This only covers names already in the cache; a never-seen name
          # still fails while the upstreams are down. AdGuard's
          # cache_optimistic below is the same idea one layer up.
          serve-expired = true;
          serve-expired-ttl = 86400;
        };

        forward-zone = [
          # Tailscale MagicDNS — must be listed before the catch-all "." zone
          # so Unbound routes tailnet queries to Tailscale's resolver (100.100.100.100)
          # rather than Quad9, which has no knowledge of private MagicDNS names.
          {
            name = "tailc21fc7.ts.net";
            forward-addr = [ "100.100.100.100" ];
            forward-tls-upstream = false;
          }
          {
            name = ".";

            # TWO INDEPENDENT PROVIDERS, not one provider's two addresses.
            #
            # This is the fix for a total LAN external-DNS outage on 2026-08-16
            # (29 minutes) and an identical one on 2026-08-15 (8 minutes). Every
            # address here was Quad9, so one provider becoming unreachable left
            # unbound with no working upstream at all. Combined with
            # `forward-first = false` below there was no fallback, so unbound
            # answered SERVFAIL for every external name, AdGuard passed that
            # straight through to the LAN, and every service involved stayed
            # `active (running)` the whole time.
            #
            # unbound tracks round-trip time per upstream in its infra cache and
            # marks unresponsive servers down, so it fails over across these
            # without any further configuration.
            #
            # Both are each provider's MALWARE-FILTERING variant on purpose --
            # Quad9's dns11 and Cloudflare's `security` endpoint. Mixing a
            # filtering resolver with a non-filtering one would make blocking
            # depend on which upstream happened to win the RTT race, which is
            # the kind of difference nobody notices until it matters.
            #
            # One real behavioural difference to know about: 9.9.9.11 supports
            # EDNS Client Subnet (which is why that variant was chosen, and
            # AdGuard sets edns_client_subnet.enabled) whereas Cloudflare
            # strips ECS. CDN answers may be geolocated slightly less precisely
            # when Cloudflare serves the query. That is an acceptable trade for
            # not losing the LAN's DNS.
            #
            # Verified from sdrhub before committing: all four reachable on 853,
            # and all four complete a real DoT query with certificate validation
            # against the system CA bundle
            # (`kdig +tls +tls-ca +tls-hostname=<name> @<addr>`).
            forward-addr = [
              "9.9.9.11@853#dns11.quad9.net"
              "149.112.112.11@853#dns11.quad9.net"
              "1.1.1.2@853#security.cloudflare-dns.com"
              "1.0.0.2@853#security.cloudflare-dns.com"
            ];
            forward-tls-upstream = true;

            # Deliberately still false, and this is a decision rather than an
            # oversight.
            #
            # `forward-first = true` makes unbound fall back to ordinary
            # iterative resolution when a forwarded query SERVFAILs. That would
            # have kept the LAN up on both outage dates -- but it does it
            # silently over plaintext port 53, leaking every query with no
            # signal that it happened, which removes the entire reason DoT is
            # configured here.
            #
            # The mitigation chosen instead is redundancy (above) plus detection
            # (the DNS probes in modules/monitoring/master/blackbox.nix).
            # Revisit only if an outage is ever traced to outbound 853 being
            # blocked wholesale rather than to a single provider failing --
            # redundancy cannot help with that, and the probes are what would
            # tell the difference.
            forward-first = false;
          }
        ];
      };
    };

    ###########################################
    # AdGuard Home (local upstream = Unbound)
    ###########################################
    adguardhome = {
      enable = true;

      # The admin UI binds loopback and is reached only through the nginx vhost,
      # like grafana and karma. It is a control plane for the LAN's DNS -- it can
      # rewrite any name, disable filtering, or read the full query log -- and it
      # was previously on 0.0.0.0:3000 with that port opened in the firewall and
      # no TLS, so its login crossed the LAN in cleartext.
      #
      # Before nixpkgs 26.11 this had to be the `host`/`port` options: the
      # module built its config as
      #
      #     cfg.settings // { http.address = "${cfg.host}:${toString cfg.port}"; }
      #
      # so `settings.http.address` was silently overwritten by the defaults
      # (0.0.0.0:3000), which is how the UI once ended up on the LAN while the
      # source said loopback. 26.11 made `settings.http.address` a real option
      # and deprecated `host`/`port`, so it is set there now. If the bind ever
      # looks wrong, read `address:` out of the generated AdGuardHome.yaml in
      # the closure rather than trusting this line.
      #
      # The address only covers the web UI. The DNS listener comes from
      # `settings.dns` and the explicit `allowedUDPPorts = [ 53 ]` in the
      # firewall block near the top of this file.
      settings.http.address = "127.0.0.1:3003";

      # Was true, which opened the UI port to the LAN. That is the opening that made
      # the admin UI reachable at http://192.168.31.20:3000/. nginx reaches it
      # over loopback, so nothing needs it open.
      openFirewall = false;

      settings = {
        dns = {
          upstream_dns = [ "127.0.0.1:5335" ];
          enable_dnssec = true;
          rate_limit = 0;

          # Fallback upstreams, used when the primary is NOT RESPONDING -- a
          # timeout or a network error, not an rcode.
          #
          # Read that limitation before assuming what this protects against,
          # because it is narrower than it looks. During the 2026-08-16 outage
          # unbound was responding perfectly well; it was returning SERVFAIL
          # because its own upstreams had gone away. AdGuard counts a SERVFAIL
          # as a successful exchange, so these fallbacks would NOT have engaged
          # and this would have changed nothing. The fix for that failure is the
          # second provider in unbound's forward-zone above, not this block.
          #
          # What this does cover is unbound being unavailable rather than
          # unhappy: crashed, restarting mid-deploy, or not yet listening on
          # 5335. That is currently an unmitigated single point of failure,
          # because upstream_dns has exactly one entry and it points at unbound.
          #
          # DoT rather than plain DNS, so the fallback path is no less private
          # than the primary. Hostnames rather than bare IPs so the certificate
          # can be verified by name -- that costs a bootstrap lookup, which is
          # why bootstrap_dns below is no longer single-provider either.
          fallback_dns = [
            "tls://dns11.quad9.net"
            "tls://security.cloudflare-dns.com"
          ];

          # Used only to resolve the hostnames in fallback_dns. Plain DNS by
          # necessity -- it is the chicken-and-egg step before an encrypted
          # upstream can be dialled -- so these are the providers' unfiltered
          # addresses and nothing sensitive rides on them.
          #
          # Declared here rather than left to AdGuard's default for two reasons.
          # The default was Quad9-only, which would have made the fallback
          # unable to bootstrap during exactly the outage it exists for. And the
          # default includes IPv6 addresses (2620:fe::10 and friends) on a
          # network that has no IPv6 route at all -- see the note in
          # modules/monitoring/master/blackbox.nix -- so those can only ever
          # contribute a timeout before the v4 addresses are tried.
          bootstrap_dns = [
            "9.9.9.10"
            "149.112.112.10"
            "1.1.1.1"
            "1.0.0.1"
          ];

          edns_client_subnet = {
            enabled = true;
          };

          # Answer from an expired cache entry right away and refresh it from
          # unbound in the background. During an upstream outage this keeps
          # every recently-seen name resolving instead of passing unbound's
          # SERVFAIL through to the LAN -- see the 2026-12-06 notes on unbound's
          # serve-expired above. Stale answers go out with a 30s TTL
          # (cache_optimistic_answer_ttl) and are served for at most 12h past
          # expiry (cache_optimistic_max_age); both are AdGuard's defaults.
          #
          # Known cost, accepted: dnsproxy (v0.86.0, behind AdGuard 1.0.0)
          # caches SERVFAIL for 30s, and the optimistic path reuses an expired
          # entry without looking at its rcode (proxy/cache.go,
          # proxy/proxycache.go). So a name that SERVFAILed during an outage
          # gets that SERVFAIL ONE more time after recovery, from the first
          # query, while the background refresh replaces it. That is one more
          # failure for a name that was already failing, against keeping every
          # successfully-resolved name up for the outage. No setting excludes
          # SERVFAIL from optimistic reuse.
          #
          # Both stale caches hide an outage from the blackbox DNS probes,
          # whose single name is always cached. DnsServingStaleAnswers
          # (alert-rules/unbound-alerts.yaml) is the alert that still fires.
          cache_optimistic = true;
        };

        filtering = {
          protection_enabled = true;
          filtering_enabled = true;
          parental_enabled = false;
          safe_search.enabled = false;

          rewrites = mkRewrites lanHosts ++ tlsRewrites ++ externalTlsRewrites;
        };

        user_rules = [
          "@@||mask.icloud.com^"
          "@@||mask-h2.icloud.com^"
          "@@||mask-canary.icloud.com^"
          "@@||canary.mask.apple-dns.net^"
          "@@||s.youtube.com^"
          "@@||video-stats.l.google.com^"
          "@@||facebook.com^"
          "@@||fbcdn.net^"
          "@@||instagram.c10r.instagram.com^"
          "@@||instagram.com^"
          "@@||i.instagram.com^"
          "@@||cdninstagram.com^"
          "@@||fonts.gstatic.com^$important"
          "@@||analysis.chess.com^"
          "@@||stunnel.org^"
          "@@||tailscale.com^"
          "@@||tailscale.io^"
          "@@||controlplane.tailscale.com^"
          "@@||log.tailscale.io^"
          "@@||tailc21fc7.ts.net^"
          "@@||protonvpn.net"
          "@@||protonvpn.com"
        ];

        filters =
          map
            (url: {
              enabled = true;
              inherit url;
            })
            [
              "https://adguardteam.github.io/HostlistsRegistry/assets/filter_9.txt"
              "https://adguardteam.github.io/HostlistsRegistry/assets/filter_11.txt"
              "https://github.com/ppfeufer/adguard-filter-list/blob/master/blocklist?raw=true"
            ];
      };
    };
    adsb.containers = [

      ###############################################################
      # DOZZLE (UI)
      ###############################################################
      {
        name = "dozzle";
        image = config.shared.dockerImages.dozzle;

        restart = "always";

        environmentFiles = [
          config.sops.secrets."docker/corehub/dozzle.env".path
        ];

        ports = [
          "9999:8080"
        ];

        after = [ "network-online.target" ];
      }

      ###############################################################
      # DOZZLE AGENT
      ###############################################################
      (import ../../../modules/services/mk-dozzle-agent.nix {
        image = config.shared.dockerImages.dozzle;
        port = "3939:7007";
      })

      ###############################################################
      # DEGOOG (search engine aggregator)
      ###############################################################
      {
        name = "degoog";
        image = config.shared.dockerImages.degoog;

        restart = "always";

        # 0.10.0 entrypoint starts as root, chowns /app/data, then drops
        # to PUID/PGID.  Do NOT pass --user; let the entrypoint handle it.
        environment = {
          PUID = "1000";
          PGID = "1000";
          DEGOOG_PUBLIC_INSTANCE = "false";
        };

        # DEGOOG_SETTINGS_PASSWORDS lives in the sops secret rather than here.
        # Set inline, it was interpolated into this container's unit file, and
        # a unit file is a world-readable store path: the password could be
        # read with no privilege at all, on this host and on anything that
        # substituted the closure. degoog's own documentation is blunt about
        # the stakes -- an unlocked instance lets anyone install extensions,
        # and extensions run code on the server.
        #
        # The previous value is to be treated as public knowledge; this is a
        # new one. Rotating is the point of the change, not an extra.
        environmentFiles = [
          config.sops.secrets."docker/corehub/degoog.env".path
        ];

        ports = [
          "4444:4444"
        ];

        volumes = [
          "/opt/adsb/degoog:/app/data"
        ];
      }

      ###############################################################
      # SYNCCLIPBOARD (clipboard sync + server-side history)
      ###############################################################
      {
        name = "syncclipboard";
        image = config.shared.dockerImages.syncclipboard;

        restart = "always";

        # Credentials only; the image's own appsettings.json supplies the
        # rest, including MaxSavedHistoryCount. The env vars take priority
        # over that file when both are non-empty, which is why the password
        # never has to appear in the Nix store.
        environmentFiles = [
          config.sops.secrets."docker/corehub/syncclipboard.env".path
        ];

        # Loopback-only. The server speaks plain HTTP and carries a password,
        # so it is reached exclusively through the nginx vhost below rather
        # than being published to the LAN. Same reasoning as karma/blackbox.
        ports = [
          "127.0.0.1:5033:5033"
        ];

        volumes = [
          "/opt/adsb/syncclipboard:/app/data"
        ];
      }

    ];

    ###########################################
    # NGINX Reverse Proxy
    ###########################################
    nginx = {
      enable = true;
      recommendedGzipSettings = true;
      recommendedOptimisation = true;
      recommendedProxySettings = true;
      # New here, and safe to add in the same change that introduces the
      # first TLS vhost: it only touches TLS parameters (protocol floor,
      # cipher list, session cache, stapling), and until now this host
      # terminated no TLS at all, so there is nothing it can regress.
      recommendedTlsSettings = true;

      appendHttpConfig = ''
        map $http_upgrade $connection_upgrade {
          default upgrade;
          "" close;
        }
      '';

      virtualHosts =
        tlsVirtualHosts
        // legacyRedirectVirtualHosts
        // relocatedLegacyVhosts
        // {
          # Explicit catch-all for unmatched SNI on 443.
          #
          # Without it nginx promotes whichever TLS server block sorts first
          # to be the implicit default_server, and hands that vhost's
          # certificate to clients asking for names we do not serve. That is
          # exactly the bug documented at length in
          # hosts/linux/fredvps/nginx.nix, where a typo'd domain ended up
          # being served acarshub.app's certificate.
          #
          # rejectSSL rather than a certificate, unlike fredvps: this emits
          # `ssl_reject_handshake on;`, so nginx aborts the handshake with an
          # `unrecognized_name` alert before a certificate is chosen. There is
          # therefore no certificate to declare at all. The alternative --
          # generating a throwaway self-signed pair in the derivation -- is
          # worse than it looks: `openssl req -newkey` draws fresh randomness on
          # every build, so the same store path would hold a different NAR on
          # each builder, which breaks reproducibility and the binary cache.
          #
          # An explicit `listen` rather than letting the module derive it. Without
          # rejectSSL implying onlySSL, the module would also emit a port 80
          # `default_server` line here, and the plaintext landing page above
          # already claims that -- nginx refuses to start on the duplicate. The
          # addresses come from the module's own default list so this cannot
          # drift from what the other vhosts bind.
          "_" = {
            default = true;
            serverName = "_";
            rejectSSL = true;
            listen = map (addr: {
              inherit addr;
              port = 443;
              ssl = true;
            }) config.services.nginx.defaultListenAddresses;
          };
        };
    };

  };

  # The TLS vhost above and the certificate in ./acme.nix are joined only by a
  # bare string, and the nginx module does not check that the string resolves
  # to anything. Given a name it does not recognise it silently declares a
  # *new* certificate under it, which inherits `security.acme.defaults` and so
  # has no dnsProvider -- leaving a host that builds and deploys fine and then
  # fails issuance, with the TLS vhost serving nothing.
  #
  # Any real certificate for this domain must have a dnsProvider, since DNS-01
  # is the only challenge that can work for a name with no public address
  # record. Its absence therefore means exactly one thing: the two files have
  # drifted apart.
  assertions = [
    # Grafana builds absolute URLs -- login redirects, alert links, share URLs --
    # from its own root_url, which is set in
    # modules/monitoring/master/grafana.nix and has no way to know what name
    # nginx actually serves it under. If the two drift, Grafana keeps working
    # while handing browsers links to a name that does not resolve, which is the
    # sort of fault that gets blamed on the browser for a while.
    {
      assertion =
        config.services.grafana.settings.server.root_url == "https://grafana.${internalDomain}/";
      message = ''
        corehub: services.grafana.settings.server.root_url is
        "${config.services.grafana.settings.server.root_url}", but nginx serves
        Grafana at "https://grafana.${internalDomain}/".

        Set root_url (and `domain`) in modules/monitoring/master/grafana.nix to
        match, or rename the `grafana` entry in migratedVhosts.
      '';
    }

    # Same failure as Grafana's above: Home Assistant hands its own URL to the
    # companion app and puts it in notifications.
    {
      assertion =
        config.services.home-assistant.config.homeassistant.external_url == "https://ha.${internalDomain}";
      message = ''
        corehub: services.home-assistant.config.homeassistant.external_url is
        "${config.services.home-assistant.config.homeassistant.external_url}", but
        nginx serves Home Assistant at "https://ha.${internalDomain}".
      '';
    }

    {
      assertion = config.security.acme.certs.${internalDomain}.dnsProvider != null;
      message = ''
        corehub: nginx uses useACMEHost = "${internalDomain}", but no certificate
        of that name declares a dnsProvider. Either `internalDomain` in
        configuration.nix or the `security.acme.certs.<name>` attribute in
        acme.nix was renamed without the other.
      '';
    }
  ];

  system.activationScripts.adsbDockerCompose = {
    text = ''
      # Ensure directory exists (does not touch contents if already there)
      install -d -m0755 -o fred -g users /opt/adsb
      install -d -m0755 -o fred -g users /opt/adsb/degoog
      # 0700, unlike its siblings: this one holds clipboard history, which
      # is whatever happened to be copied, passwords included. The image sets
      # no USER so the container runs as root and writes root-owned,
      # world-readable files; 0755 left them traversable by any local user.
      # Root ignores DAC, so tightening the directory does not affect it.
      install -d -m0700 -o fred -g users /opt/adsb/syncclipboard
    '';
    deps = [ ];
  };

  sops.secrets = {
    "docker/corehub/dozzle.env" = mkContainerSecret "dozzle" // {
      sopsFile = ../../../modules/secrets/services/dozzle.yaml;
    };
    "docker/corehub/syncclipboard.env" = mkContainerSecret "syncclipboard" // {
      sopsFile = ../../../modules/secrets/services/syncclipboard.yaml;
    };
    "docker/corehub/degoog.env" = mkContainerSecret "degoog" // {
      sopsFile = ../../../modules/secrets/services/degoog.yaml;
    };

    # Deliberately NOT mkContainerSecret. Declared but unconsumed: the
    # dozzle-agent container takes no environmentFiles (its secret is
    # "intentionally empty (no env vars required)"). Attaching restartUnits
    # would name a container that does not read it, which is a claim the
    # config cannot honour. If dozzle-agent ever gains real env vars,
    # convert it then.
    "docker/corehub/dozzle-agent.env" = {
      sopsFile = ../../../modules/secrets/services/dozzle.yaml;
      format = "yaml";
    };
  };
}
