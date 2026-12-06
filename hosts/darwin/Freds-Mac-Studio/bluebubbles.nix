# TLS for the BlueBubbles server on this Mac (Plan 17, 17.2).
#
# BlueBubbles has its own password, so it terminates TLS here rather than
# behind corehub's nginx: proxying would put that password on the LAN in the
# clear on the second hop, the defect that moved ai, jellyfin and nvr off
# corehub (see externalTlsHosts in hosts/linux/corehub/configuration.nix).
#
# Like corehub, fredhub and nvrhub, this host issues its own certificate by
# DNS-01 at Cloudflare. nix-darwin has no security.acme, so a launchd agent
# runs lego daily. When the certificate changes it is copied to the two paths
# BlueBubbles reads with "Use Custom Certificate" on, and the app is restarted
# to load it.
#
# The BlueBubbles app itself is not declared: its Homebrew cask is disabled
# (fails Gatekeeper), and it needs Full Disk Access, Accessibility and
# Automation granted by hand, which TCC ties to the installed app. It is
# installed from GitHub releases and updates itself.
{
  config,
  pkgs,
  ...
}:
let
  user = config.shared.user.name;
  domain = "bluebubbles.int.fredsystems.org";

  renew = pkgs.writeShellApplication {
    name = "bluebubbles-cert";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.lego
      pkgs.openssl
    ];
    text = ''
      state="$HOME/Library/Application Support/bluebubbles-cert"
      certs="$HOME/Library/Application Support/bluebubbles-server/Certs"
      mkdir -p "$state" "$certs"

      crt="$state/certificates/${domain}.crt"
      key="$state/certificates/${domain}.key"

      # RSA, not lego's default EC256. On every start BlueBubbles parses
      # server.pem with node-forge, which reads only RSA certificates; on an
      # EC one the parse throws, and BlueBubbles takes that as a damaged
      # certificate and overwrites both files with a self-signed one
      # (certificateService/index.ts, refreshCertificate). A stored EC
      # certificate is dropped so the next run issues an RSA one. Checked on
      # the certificate: lego writes every key as PKCS#8 "PRIVATE KEY", so
      # the key file's header does not say which kind it is.
      if [ -f "$crt" ] &&
        ! openssl x509 -in "$crt" -noout -text | grep -q "Public Key Algorithm: rsaEncryption"; then
        rm -f "$state/certificates/${domain}".*
      fi

      # run obtains on first use and renews only when due, so a daily call
      # is cheap. Resolver 1.1.1.1 for the propagation check, as in
      # hosts/linux/corehub/acme.nix: the LAN resolver is AdGuard, whose
      # caching can fail the check.
      CF_DNS_API_TOKEN_FILE="${config.sops.secrets.cloudflare_acme_token.path}" \
        lego run \
          --accept-tos \
          --email clausen.fred@me.com \
          --path "$state" \
          --key-type RSA2048 \
          --dns cloudflare \
          --dns.resolvers 1.1.1.1:53 \
          --domains "${domain}"

      # Set while a restart is owed, and cleared only once BlueBubbles is
      # running again. Without it, a run that installed the files but failed
      # to restart the app would leave every later run seeing matching files
      # and exiting, with BlueBubbles stopped or still on the old certificate.
      pending="$state/restart-pending"

      # BlueBubbles also replaces the files with a self-signed certificate
      # when its password changes. Comparing rather than trusting lego's
      # "renewed" signal puts the real one back on the next run.
      if ! cmp -s "$crt" "$certs/server.pem" || ! cmp -s "$key" "$certs/server.key"; then
        install -m 0644 "$crt" "$certs/server.pem"
        install -m 0600 "$key" "$certs/server.key"
        echo "installed a new certificate for ${domain}"
        # A stopped app reads the new files when it next starts.
        if /usr/bin/pgrep -xq BlueBubbles; then
          touch "$pending"
        fi
      fi

      [ -f "$pending" ] || exit 0

      if /usr/bin/pgrep -xq BlueBubbles; then
        /usr/bin/osascript -e 'quit app "BlueBubbles"'
        for _ in $(seq 30); do
          /usr/bin/pgrep -xq BlueBubbles || break
          sleep 1
        done
        if /usr/bin/pgrep -xq BlueBubbles; then
          echo "BlueBubbles did not quit; restart left pending" >&2
          exit 1
        fi
      fi
      /usr/bin/open -a BlueBubbles
      rm -f "$pending"
      echo "restarted BlueBubbles"
    '';
  };
in
{
  # Scoped to Zone:Read + DNS:Edit on fredsystems.org; see
  # hosts/linux/corehub/acme.nix. Owned by the user because the agent below
  # runs in the user's session, where BlueBubbles and its Certs directory are.
  sops.secrets.cloudflare_acme_token = {
    sopsFile = ../../../modules/secrets/network/acme-cloudflare.yaml;
    owner = user;
  };

  launchd.user.agents.bluebubbles-cert.serviceConfig = {
    ProgramArguments = [ "${renew}/bin/bluebubbles-cert" ];
    RunAtLoad = true;
    StartCalendarInterval = [
      {
        Hour = 4;
        Minute = 23;
      }
    ];
    StandardOutPath = "/Users/${user}/Library/Logs/bluebubbles-cert.log";
    StandardErrorPath = "/Users/${user}/Library/Logs/bluebubbles-cert.log";
  };
}
