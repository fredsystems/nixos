# VM test of fredvps's RADIUS stack (./default.nix) and its daloRADIUS UI
# (../daloradius), as configured.
#
#   fresh     A new install: empty database seeded from the schemas.
#   upgraded  fredvps as it was before daloRADIUS 2.4: the 2.2-era schema
#             holding a plain-text operator, and the old settings file, which
#             lacks 2.4's keys and points its templates into the store.
#             Booting it is the upgrade.
#
# Both run on America/Denver like fredvps, so the UTC pinning is actually
# exercised: on a UTC test VM it would pass by accident.
{ lib, ... }:
let
  secret = "test-nas-secret";
  operatorPass = "test-operator-pass";

  # MS-CHAPv2 as UniFi's portal sends it: the RFC 2759 section 9.2 test
  # vector, so the expected NT-Response comes from the RFC, not from this
  # server. radtest -t mschap would not do: it sends MS-CHAP v1.
  mschapv2 = {
    user = "User";
    password = "clientPass";
    challenge = "5B5D7C7D7B3F2F3E3C2C602132262628";
    # Ident, Flags, Peer-Challenge, 8 reserved bytes, then the NT-Response.
    response = "0100" + "21402324255E262A28295F2B3A337C7E" + "0000000000000000";
    ntResponse = "82309ECD8D708B5EA08FAA3981CD83544233114A3D85D6DF";
  };

  common =
    { config, ... }:
    {
      imports = [
        ./default.nix
        ../daloradius
        # shared.homePublicIPv4, one of the firewall's allowed sources.
        ../../../../modules/data/home-network.nix
      ];

      time.timeZone = "America/Denver";
      virtualisation.memorySize = 1536;

      environment.systemPackages = [ config.services.freeradius.package ];

      # ACME as on fredvps, against a server that is not there: the
      # certificate unit puts NixOS's self-signed stand-in in place, so EAP
      # gets a certificate through the same group and path as in production.
      # nginx.nix sets these on fredvps.
      security.acme = {
        acceptTerms = true;
        defaults = {
          email = "test@example.invalid";
          server = "https://127.0.0.1:1/directory";
        };
      };

      # nginx.nix defines the probe map and rate-limit zone that
      # nginx-harden.nix's snippet uses.
      services.nginx = {
        enable = true;
        virtualHosts."radius.zabnatca.org".forceSSL = lib.mkForce false;
        appendHttpConfig = ''
          limit_req_zone $binary_remote_addr zone=general:10m rate=30r/s;
        '';
        commonHttpConfig = ''
          map $uri $blocked_probe_php {
            default 0;
            "~*^/xmlrpc\.php(/|$)" 1;
          }
        '';
      };
    };
in
{
  name = "fredvps-radius";

  nodes = {
    fresh =
      { pkgs, ... }:
      {
        imports = [
          common
          ../fail2ban-ban-action.nix
        ];
        # An 802.1X client that talks to RADIUS directly, as an AP would on a
        # device's behalf, and checks the server's certificate as the device
        # does. nixpkgs builds wpa_supplicant without it.
        environment.systemPackages = [
          (pkgs.wpa_supplicant.overrideAttrs (old: {
            pname = "eapol_test";
            extraConfig = old.extraConfig + "CONFIG_EAPOL_TEST=y\n";
            buildFlags = [ "eapol_test" ];
            # The eapol_test target builds with -Werror, which this compiler's
            # const-qualifier warnings in hostapd and ctrl_iface code trip.
            env = (old.env or { }) // {
              NIX_CFLAGS_COMPILE = "-Wno-error=discarded-qualifiers";
            };
            installPhase = "install -Dm755 eapol_test $out/bin/eapol_test";
          }))
        ];
        # Only here: upgraded doubles as an outside prober of fresh, and the
        # radius-probe jail should ban it. With fredvps's ban action, since
        # the jail's protocol setting is about what that action generates.
        services.fail2ban = {
          enable = true;
          banaction = "iptables-ipset-allports-drop";
          banaction-allports = "iptables-ipset-allports-drop";
          extraPackages = [ pkgs.ipset ];
        };
      };

    upgraded =
      { config, pkgs, ... }:
      let
        # The release fredvps ran before 2.4.
        oldSource = pkgs.fetchFromGitHub {
          owner = "lirantal";
          repo = "daloradius";
          rev = "5d001a1179eef80660212ef6c20eb942a0e5ba53";
          hash = "sha256-Rt+TEMlpuKD74lofCWHs9krtkeAABf+n1C8Q4ukvdls=";
        };

        # What the migrated data looks like: an operator with a plain-text
        # password and one page grant, a user, a NAS.
        oldData = pkgs.writeText "old-data.sql" ''
          INSERT INTO operators (username, password, firstname, lastname, title, department, company,
            phone1, phone2, email1, email2, messenger1, messenger2, notes)
            VALUES ('tester', '${operatorPass}', ${"''" + lib.concatStrings (lib.replicate 11 ", ''")});
          INSERT INTO operators_acl (operator_id, file, access)
            SELECT id, 'mng_list_all', 1 FROM operators WHERE username = 'tester';
          INSERT INTO radcheck (username, attribute, op, value) VALUES ('alice', 'Cleartext-Password', ':=', 'alice-pass');
          INSERT INTO radcheck (username, attribute, op, value) VALUES ('${mschapv2.user}', 'Cleartext-Password', ':=', '${mschapv2.password}');
          INSERT INTO userinfo (username) VALUES ('alice');
          INSERT INTO nas (nasname, shortname, type, secret) VALUES ('localhost', 'test', 'other', '${secret}');
        '';
      in
      {
        imports = [ common ];

        services.mysql.initialDatabases = lib.mkForce [
          {
            name = "radius";
            schema = pkgs.runCommand "radius-schema-2.2.sql" { } ''
              cat ${config.services.freeradius.package}/etc/raddb/mods-config/sql/main/mysql/schema.sql > $out
              grep -v "^INSERT INTO \`operators\` VALUES" ${oldSource}/contrib/db/mariadb-daloradius.sql >> $out
              cat ${oldData} >> $out
            '';
          }
        ];

        # The settings file as the 2.2 deployment seeded it.
        systemd.services.preseed-old-config = {
          wantedBy = [ "daloradius-config.service" ];
          before = [ "daloradius-config.service" ];
          after = [ "systemd-tmpfiles-setup.service" ];
          unitConfig.ConditionPathExists = "!/var/lib/daloradius/daloradius.conf.php";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.coreutils}/bin/install -m 0640 -o daloradius -g daloradius ${./fixtures/daloradius-2.2.conf.php} /var/lib/daloradius/daloradius.conf.php";
          };
        };
      };
  };

  testScript =
    { nodes, ... }:
    let
      migrationsDir = nodes.fresh.systemd.services.daloradius-migrate.environment.MIGRATIONS_DIR;
    in
    ''
      import re

      def sql(node, query):
          return node.succeed(f"mariadb -N radius -e \"{query}\"").strip()

      curl = "curl -sf -H 'Host: radius.zabnatca.org' -b /tmp/jar -c /tmp/jar"

      def php_log(node):
          return node.succeed("journalctl -u phpfpm-daloradius --no-pager | tail -n 30")

      def dalo_login(node, password):
          node.succeed("rm -f /tmp/jar")
          page = node.succeed(f"{curl} http://127.0.0.1/login.php")
          match = re.search(r'name="csrf_token" type="hidden" value="([^"]+)"', page)
          assert match, f"no CSRF token on the login page: {page[-2000:]}"
          # dologin.php answers with a redirect: index on success, login on failure.
          return node.succeed(
              f"{curl} -o /dev/null -w '%{{redirect_url}}' --data-urlencode operator_user=tester "
              f"--data-urlencode operator_pass={password} --data-urlencode csrf_token={match.group(1)} "
              "http://127.0.0.1/dologin.php"
          )

      def user_list_shows_alice(node):
          users = node.succeed(f"{curl} http://127.0.0.1/mng-list-all.php")
          if "alice" not in users:
              where = node.succeed(f"{curl} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' http://127.0.0.1/mng-list-all.php")
              raise AssertionError(f"user list missing alice ({where}): {users[-1500:]!r}\n{php_log(node)}")

      def mschapv2(node, nt_response, called="44-D9-E7-00-00-01:NATCA One"):
          request = (
              'User-Name = "${mschapv2.user}", NAS-IP-Address = 127.0.0.1, '
              f'Calling-Station-Id = "AA-BB-CC-DD-EE-01", Called-Station-Id = "{called}", '
              'MS-CHAP-Challenge = 0x${mschapv2.challenge}, '
              f"MS-CHAP2-Response = 0x${mschapv2.response}{nt_response}"
          )
          return node.succeed(f"(echo '{request}' | radclient -x localhost:1812 auth ${secret} || true) 2>&1")

      def mschapv2_accepted(node):
          reply = mschapv2(node, "${mschapv2.ntResponse}")
          return "Access-Accept" in reply and "MS-CHAP2-Success" in reply

      # The vector's NT-Response with its last byte changed.
      wrong_nt_response = "${builtins.substring 0 46 mschapv2.ntResponse}00"

      migrations = int(fresh.succeed("ls ${migrationsDir}/*.sql | wc -l").strip())

      start_all()
      for node in (fresh, upgraded):
          node.wait_for_unit("mysql.service")
          node.wait_for_unit("freeradius.service")
          node.wait_for_unit("phpfpm-daloradius.service")
          node.wait_for_unit("nginx.service")

      # ---- fresh install -----------------------------------------------------

      with subtest("fresh: seed schema has no default operator, nor its grants"):
          assert sql(fresh, "SELECT COUNT(*) FROM operators") == "0"
          assert sql(fresh, "SELECT COUNT(*) FROM operators_acl") == "0"

      with subtest("fresh: daloRADIUS seeds its tables, recording its migrations; only the index script ran"):
          fresh.succeed("journalctl -u daloradius-migrate | grep -q 'no daloRADIUS tables; seeding'")
          assert sql(fresh, "SELECT COUNT(*) FROM daloradius_migrations") == str(migrations + 1)
          fresh.succeed("journalctl -u daloradius-migrate | grep -q 'applied 1 migration'")

      with subtest("MariaDB's unit holds nothing from daloRADIUS"):
          # Otherwise every daloRADIUS release restarts MariaDB, and FreeRADIUS
          # with it, on deploy.
          assert "${
            lib.boolToString (lib.hasInfix "daloradius" nodes.fresh.systemd.units."mysql.service".text)
          }" == "false"

      with subtest("fresh: seed a NAS, a user and an operator, as the migrated data has"):
          sql(fresh, "INSERT INTO nas (nasname, shortname, type, secret) VALUES ('localhost', 'test', 'other', '${secret}')")
          sql(fresh, "INSERT INTO radcheck (username, attribute, op, value) VALUES ('alice', 'Cleartext-Password', ':=', 'alice-pass')")
          sql(fresh, "INSERT INTO radcheck (username, attribute, op, value) VALUES ('${mschapv2.user}', 'Cleartext-Password', ':=', '${mschapv2.password}')")
          # daloRADIUS creates both rows for a user, and its lists join them.
          sql(fresh, "INSERT INTO userinfo (username) VALUES ('alice')")
          sql(
              fresh,
              "INSERT INTO operators (username, password, firstname, lastname, title, department, company, "
              "phone1, phone2, email1, email2, messenger1, messenger2, notes) "
              "VALUES ('tester', '${operatorPass}', ${
                "''" + lib.concatStrings (lib.replicate 11 ", ''")
              })",
          )
          # Pages are gated per operator, keyed by script name with - as _.
          sql(fresh, "INSERT INTO operators_acl (operator_id, file, access) SELECT id, 'mng_list_all', 1 FROM operators WHERE username = 'tester'")
          # Clients are read from the nas table at startup.
          fresh.succeed("systemctl restart freeradius")
          fresh.wait_for_unit("freeradius.service")

      with subtest("MS-CHAPv2, as the UniFi portal sends, is accepted; a wrong response is rejected"):
          retry(lambda _: mschapv2_accepted(fresh))
          reply = mschapv2(fresh, wrong_nt_response)
          assert "Access-Reject" in reply, reply

      with subtest("PAP is accepted"):
          fresh.succeed("radtest alice alice-pass localhost 0 ${secret} | grep -q Access-Accept")

      with subtest("a client with the wrong secret gets nothing"):
          fresh.fail("radtest alice alice-pass localhost 0 wrong-secret 2>&1 | grep -q Access-Accept")

      with subtest("post-auth rows are written in UTC despite the local timezone"):
          assert sql(fresh, "SELECT COUNT(*) FROM radpostauth WHERE reply = 'Access-Accept'") == "2", "accepts"
          assert sql(fresh, "SELECT COUNT(*) FROM radpostauth WHERE reply = 'Access-Reject'") == "1", "reject"
          skew = int(sql(fresh, "SELECT MAX(ABS(TIMESTAMPDIFF(SECOND, authdate, UTC_TIMESTAMP()))) FROM radpostauth"))
          assert skew < 300, f"authdate is {skew}s off UTC"

      with subtest("post-auth rows record the device and access point, and never a password"):
          row = sql(fresh, "SELECT callingstationid, calledstationid FROM radpostauth WHERE username = '${mschapv2.user}' AND reply = 'Access-Accept' LIMIT 1")
          assert row.split("\t") == ["AA-BB-CC-DD-EE-01", "44-D9-E7-00-00-01:NATCA One"], row
          # The PAP login above is the kind that used to store its password.
          assert sql(fresh, "SELECT COUNT(*) FROM radpostauth WHERE pass <> '''") == "0"

      with subtest("a login from the longest SSID there can be is still accepted and recorded"):
          # 32 octets, every one escaped to three by FreeRADIUS: 114 characters
          # stored, against radacct's 50.
          ssid = "#" * 32
          reply = mschapv2(fresh, "${mschapv2.ntResponse}", called=f"44-D9-E7-00-00-03:{ssid}")
          assert "Access-Accept" in reply, reply
          stored = sql(fresh, "SELECT calledstationid FROM radpostauth WHERE calledstationid LIKE '44-D9-E7-00-00-03:%'")
          assert len(stored) == 18 + 3 * 32, stored

      with subtest("radius-schema reruns cleanly and leaves every row's authdate alone"):
          before = sql(fresh, "SELECT GROUP_CONCAT(authdate ORDER BY id) FROM radpostauth")
          fresh.succeed("systemctl restart radius-schema")
          assert sql(fresh, "SELECT GROUP_CONCAT(authdate ORDER BY id) FROM radpostauth") == before

      # 802.1X as the AP relays it. The stand-in certificate is issued for
      # radius.zabnatca.org by the host's own little CA, which plays Let's
      # Encrypt's part: the client trusts it and checks the name, as members'
      # devices will.
      def eap(method, identity="${mschapv2.user}", password="${mschapv2.password}", anonymous=None, name="radius.zabnatca.org", mac="02-00-00-00-00-01"):
          phase2 = {"PEAP": "auth=MSCHAPV2", "TTLS": "auth=PAP"}[method]
          conf = "\n".join([
              "network={",
              '  key_mgmt=WPA-EAP',
              f'  eap={method}',
              f'  identity="{identity}"',
              f'  password="{password}"',
              f'  phase2="{phase2}"',
              '  ca_cert="/var/lib/acme/.minica/cert.pem"',
              f'  domain_match="{name}"',
              *([f'  anonymous_identity="{anonymous}"'] if anonymous else []),
              "}",
          ])
          fresh.succeed(f"cat > /tmp/eap.conf <<'EOF'\n{conf}\nEOF")
          status, out = fresh.execute(f"eapol_test -c /tmp/eap.conf -a 127.0.0.1 -s ${secret} -M {mac.replace('-', ':')} -t 10 2>&1")
          return status == 0 and "SUCCESS" in out, out

      def newest_login():
          return sql(fresh, "SELECT username, reply, callingstationid FROM radpostauth ORDER BY id DESC LIMIT 1").split("\t")

      with subtest("EAP's certificate is Let's Encrypt's for the host, shared through a group of its own"):
          for f in ("key.pem", "fullchain.pem"):
              mode = fresh.succeed(f"stat -c '%G %a' /var/lib/acme/radius.zabnatca.org/{f}").strip()
              assert mode == "radius-tls 640", (f, mode)
          for user in ("radius", "nginx"):
              assert "radius-tls" in fresh.succeed(f"id -nG {user}").split(), user
          assert "nginx" not in fresh.succeed("id -nG radius").split()

      with subtest("802.1X PEAP-MSCHAPv2 is accepted, and only from a server with the right name"):
          ok, out = eap("PEAP")
          assert ok, out
          assert newest_login() == ["${mschapv2.user}", "Access-Accept", "02-00-00-00-00-01"], newest_login()
          ok, out = eap("PEAP", name="wrong.example")
          assert not ok, "a client checking for another name accepted the server"

      with subtest("802.1X: a wrong password is rejected and logged"):
          ok, out = eap("PEAP", password="wrong", mac="02-00-00-00-00-0A")
          assert not ok, out
          assert newest_login() == ["${mschapv2.user}", "Access-Reject", "02-00-00-00-00-0A"], newest_login()

      with subtest("802.1X TTLS-PAP is accepted, under the real user behind an anonymous identity"):
          # TTLS hands the inner user back by a different path from PEAP's
          # MSCHAPv2 (PAP inside the tunnel).
          ok, out = eap("TTLS", anonymous="anon-ttls", mac="02-00-00-00-00-03")
          assert ok, out
          assert newest_login() == ["${mschapv2.user}", "Access-Accept", "02-00-00-00-00-03"], newest_login()

      with subtest("an anonymous outer identity: logged and accounted under the real user"):
          ok, out = eap("PEAP", anonymous="anon-once", mac="02-00-00-00-00-02")
          assert ok, out
          # The post-auth query takes the reply's User-Name, which is also what
          # the AP accounts the session under.
          assert newest_login() == ["${mschapv2.user}", "Access-Accept", "02-00-00-00-00-02"], newest_login()

      with subtest("an 802.1X login is one auth_log entry, without its EAP payload"):
          auth = fresh.succeed("cat /var/log/radius/radacct/127.0.0.1/auth-detail-*")
          # PEAP and TTLS accepted, and a PEAP login rejected in the tunnel:
          # each device made exactly one login above.
          for mac in ("02-00-00-00-00-02", "02-00-00-00-00-03", "02-00-00-00-00-0A"):
              entries = auth.count(f'Calling-Station-Id = "{mac}"')
              assert entries == 1, (mac, entries)
          assert "EAP-Message" not in auth

      with subtest("a user disabled in daloRADIUS is refused over 802.1X too, whatever the outer identity"):
          # What daloRADIUS's disable does: a group whose check item rejects.
          sql(fresh, "INSERT INTO radgroupcheck (groupname, attribute, op, value) SELECT 'daloRADIUS-Disabled-Users', 'Auth-Type', ':=', 'Reject' "
                     "FROM DUAL WHERE NOT EXISTS (SELECT 1 FROM radgroupcheck WHERE groupname = 'daloRADIUS-Disabled-Users')")
          sql(fresh, "INSERT INTO radusergroup (username, groupname, priority) VALUES ('${mschapv2.user}', 'daloRADIUS-Disabled-Users', -1)")
          attempts = [
              ("PEAP", None, "02-00-00-00-00-11"),
              ("PEAP", "anonymous", "02-00-00-00-00-12"),
              ("TTLS", None, "02-00-00-00-00-13"),
              ("TTLS", "anonymous", "02-00-00-00-00-14"),
          ]
          for method, anonymous, mac in attempts:
              ok, out = eap(method, anonymous=anonymous, mac=mac)
              assert not ok, (method, anonymous, out[-2000:])
              # Refused by policy, not by a failed handshake: a TLS error also
              # ends in a reject, and its log line names it.
              fresh.wait_until_succeeds(f"grep -q 'Login incorrect.* cli {mac})' /var/log/radius/radius.log")
              lines = fresh.succeed(f"grep ' cli {mac})' /var/log/radius/radius.log")
              assert "(TLS)" not in lines, (method, anonymous, lines)
          assert not mschapv2_accepted(fresh), "the portal let a disabled user in"
          sql(fresh, "DELETE FROM radusergroup WHERE username = '${mschapv2.user}'")
          ok, out = eap("PEAP")
          assert ok, out

      with subtest("accounting Start/Interim/Stop land in radacct, in UTC"):
          common = (
              'User-Name = "alice", Acct-Session-Id = "sess1", NAS-IP-Address = 127.0.0.1, '
              'Calling-Station-Id = "AA-BB-CC-DD-EE-FF", Called-Station-Id = "44-D9-E7-00-00-01:NATCA One", '
              'Framed-IP-Address = 10.0.0.5'
          )
          for status, t in (("Start", 0), ("Interim-Update", 300), ("Stop", 600)):
              fresh.succeed(
                  f"echo '{common}, Acct-Status-Type = {status}, Acct-Session-Time = {t}' "
                  "| radclient -x localhost:1813 acct ${secret} | grep -q Accounting-Response"
              )
          row = sql(fresh, "SELECT callingstationid, acctsessiontime, acctstoptime IS NOT NULL FROM radacct WHERE acctsessionid = 'sess1'")
          assert row.split("\t") == ["AA-BB-CC-DD-EE-FF", "600", "1"], row
          skew = int(sql(fresh, "SELECT ABS(TIMESTAMPDIFF(SECOND, acctstarttime, UTC_TIMESTAMP())) FROM radacct WHERE acctsessionid = 'sess1'"))
          assert skew < 300, f"acctstarttime is {skew}s off UTC"

      def acct(session, status, mac="AA-BB-CC-DD-EE-FF", user="alice", extra=""):
          fresh.succeed(
              f"echo 'User-Name = \"{user}\", Acct-Session-Id = \"{session}\", NAS-IP-Address = 127.0.0.1, "
              f"Calling-Station-Id = \"{mac}\", Called-Station-Id = \"44-D9-E7-00-00-02:NATCA One\", "
              f"Acct-Status-Type = {status}, Acct-Session-Time = 60{extra}' "
              "| radclient -x localhost:1813 acct ${secret} | grep -q Accounting-Response"
          )

      with subtest("sessions UniFi stops updating are closed at their last update, and reopened if it resumes"):
          fresh.succeed("systemctl list-timers --all | grep -q radius-close-stale")
          # alice on the device User logs in from: a device two users share.
          acct("sess-stale", "Start", mac="AA-BB-CC-DD-EE-01")
          acct("sess-live", "Start")
          sql(fresh, "UPDATE radacct SET acctstarttime = UTC_TIMESTAMP() - INTERVAL 2 HOUR, acctupdatetime = UTC_TIMESTAMP() - INTERVAL 1 HOUR WHERE acctsessionid = 'sess-stale'")
          fresh.succeed("systemctl start radius-close-stale")
          fresh.succeed("journalctl -u radius-close-stale | grep -q 'closed 1 session'")
          row = sql(fresh, "SELECT acctstoptime = acctupdatetime, acctterminatecause FROM radacct WHERE acctsessionid = 'sess-stale'")
          assert row.split("\t") == ["1", "Stale-Session"], row
          assert sql(fresh, "SELECT acctstoptime IS NULL FROM radacct WHERE acctsessionid = 'sess-live'") == "1"

          acct("sess-stale", "Interim-Update", mac="AA-BB-CC-DD-EE-01")
          row = sql(fresh, "SELECT CONCAT(acctstoptime IS NULL, '/', acctterminatecause, '/') FROM radacct WHERE acctsessionid = 'sess-stale'")
          assert row == "1//", row

      with subtest("UniFi resuming a session after its Stop reopens it; an older update does not"):
          # sess1 was stopped above. UniFi sends a Stop on disconnect and
          # resumes the same session when the device returns.
          stop = int(sql(fresh, "SELECT UNIX_TIMESTAMP(acctstoptime) FROM radacct WHERE acctsessionid = 'sess1'"))
          acct("sess1", "Interim-Update", extra=f", Event-Timestamp = {stop - 100}")
          assert sql(fresh, "SELECT acctstoptime IS NOT NULL FROM radacct WHERE acctsessionid = 'sess1'") == "1", "a late update reopened it"
          acct("sess1", "Interim-Update", extra=f", Event-Timestamp = {stop + 100}")
          row = sql(fresh, "SELECT CONCAT(acctstoptime IS NULL, '/', acctterminatecause, '/') FROM radacct WHERE acctsessionid = 'sess1'")
          assert row == "1//", row

      with subtest("a late update does not move a session's last update back"):
          latest = sql(fresh, "SELECT UNIX_TIMESTAMP(acctupdatetime) FROM radacct WHERE acctsessionid = 'sess1'")
          acct("sess1", "Interim-Update", extra=f", Event-Timestamp = {int(latest) - 3600}")
          assert sql(fresh, "SELECT UNIX_TIMESTAMP(acctupdatetime) FROM radacct WHERE acctsessionid = 'sess1'") == latest
          fresh.succeed("systemctl start radius-close-stale")
          assert sql(fresh, "SELECT acctstoptime IS NULL FROM radacct WHERE acctsessionid = 'sess1'") == "1"

      with subtest("raw logs: accounting kept, login requests kept without MS-CHAP material"):
          assert mschapv2_accepted(fresh)
          fresh.succeed("ls /var/log/radius/radacct/127.0.0.1/detail-*")
          auth = fresh.succeed("cat /var/log/radius/radacct/127.0.0.1/auth-detail-*")
          assert 'User-Name = "${mschapv2.user}"' in auth, auth
          assert 'Calling-Station-Id = "AA-BB-CC-DD-EE-01"' in auth, auth
          for attr in ("MS-CHAP-Challenge", "MS-CHAP2-Response", "User-Password"):
              assert attr not in auth, f"{attr} leaked into auth-detail"

      with subtest("daloRADIUS's log files: logins with their device, no passwords, not world-readable"):
          fresh.wait_until_succeeds("grep -q 'Login OK: .${mschapv2.user}' /var/log/radius/radius.log")
          radius_log = fresh.succeed("cat /var/log/radius/radius.log")
          assert "Login incorrect" in radius_log, radius_log[-2000:]
          assert "cli AA-BB-CC-DD-EE-01" in radius_log, radius_log[-2000:]
          for password in ("alice-pass", "${mschapv2.password}"):
              assert password not in radius_log, "a password reached radius.log"
          fresh.wait_until_succeeds("grep -q 'Ready to process requests' /var/log/radius/services.log")
          services_log = fresh.succeed("cat /var/log/radius/services.log")
          assert "mysql" in services_log, services_log[-2000:]
          for name in ("radius.log", "services.log"):
              mode = fresh.succeed(f"stat -c '%U:%G %a' /var/log/radius/{name}").strip()
              assert mode == "radius:daloradius 640", (name, mode)

      with subtest("a restarted log copier carries on without repeating lines"):
          def ready():
              return int(fresh.succeed("grep -c 'Ready to process requests' /var/log/radius/radius.log"))
          before = ready()
          fresh.succeed("systemctl restart radius-log-export-radius")
          fresh.succeed("systemctl restart freeradius")
          fresh.wait_for_unit("freeradius.service")
          fresh.wait_until_succeeds(f"[ $(grep -c 'Ready to process requests' /var/log/radius/radius.log) -gt {before} ]")
          assert ready() == before + 1, (before, ready())

      with subtest("UDP 1812/1813 are opened for the office, home and the tailnet only"):
          rules = fresh.succeed("iptables -S nixos-fw")
          for src in ("209.181.112.106/32", "${nodes.fresh.shared.homePublicIPv4}/32", "100.64.0.0/10"):
              assert re.search(rf"-s {re.escape(src)} -p udp .*--dports 1812,1813 -j nixos-fw-accept", rules), (src, rules)
          accepts = re.findall(r"--dports 1812,1813 -j nixos-fw-accept", rules)
          assert len(accepts) == 3, rules

      with subtest("anyone else probing RADIUS is logged, never reaches FreeRADIUS, and is banned"):
          prober = "${nodes.upgraded.networking.primaryIPAddress}"
          target = "${nodes.fresh.networking.primaryIPAddress}"
          probe = (
              "(echo 'User-Name = \"alice\", User-Password = \"alice-pass\"' "
              f"| radclient -r 1 -t 2 {target}:1812 auth probe-secret || true) 2>&1"
          )
          # A registered NAS, so that a probe the firewall let through would be
          # answered and logged: otherwise FreeRADIUS drops an unknown sender
          # itself and this check could not fail.
          sql(fresh, f"INSERT INTO nas (nasname, shortname, type, secret) VALUES ('{prober}', 'prober', 'other', 'probe-secret')")
          fresh.succeed("systemctl restart freeradius")
          fresh.wait_for_unit("freeradius.service")
          fresh.wait_until_succeeds("radtest alice alice-pass localhost 0 ${secret} | grep -q Access-Accept")

          reply = upgraded.succeed(probe)
          assert "Access-Accept" not in reply, reply
          fresh.wait_until_succeeds(f"journalctl -k | grep -q 'radius-probe: .*SRC={prober} .*DPT=1812'")
          fresh.wait_until_succeeds(f"fail2ban-client status radius-probe | grep -q '{prober}'")
          fresh.fail(f"ls /var/log/radius/radacct/{prober}")

      with subtest("the ban drops all of the prober's traffic, not just TCP"):
          rule = fresh.succeed("iptables -S INPUT | grep -- '--match-set f2b-radius-probe'").strip()
          assert "-p tcp" not in rule, rule

      with subtest("control: once let through, the same probe is answered"):
          fresh.succeed(f"fail2ban-client set radius-probe unbanip {prober}")
          fresh.succeed(f"iptables -I nixos-fw -p udp -s {prober} --dport 1812 -j nixos-fw-accept")
          reply = upgraded.succeed(probe)
          assert "Access-Accept" in reply, reply
          fresh.succeed(f"ls /var/log/radius/radacct/{prober}")
          fresh.succeed(f"iptables -D nixos-fw -p udp -s {prober} --dport 1812 -j nixos-fw-accept")

      with subtest("fresh: daloRADIUS login works and the user list comes from the database"):
          owner = fresh.succeed("stat -c %U /var/lib/daloradius/daloradius.conf.php").strip()
          assert owner == "daloradius", owner
          target = dalo_login(fresh, "${operatorPass}")
          assert "login.php" not in target, f"login failed, redirected to {target!r}\n{php_log(fresh)}"
          user_list_shows_alice(fresh)

      def grant(page):
          sql(fresh, f"INSERT INTO operators_acl (operator_id, file, access) SELECT id, '{page}', 1 FROM operators WHERE username = 'tester'")

      with subtest("daloRADIUS's log pages show the RADIUS stack's logs, and no boot log"):
          for page in ("rep_logs_radius", "rep_logs_system", "rep_logs_boot"):
              grant(page)
          page = fresh.succeed(f"{curl} 'http://127.0.0.1/rep-logs-radius.php?count=500'")
          assert "Login OK" in page, f"{page[-2000:]}\n{php_log(fresh)}"
          page = fresh.succeed(f"{curl} 'http://127.0.0.1/rep-logs-system.php?count=500'")
          assert "Ready to process requests" in page, page[-2000:]
          page = fresh.succeed(f"{curl} http://127.0.0.1/rep-logs-boot.php")
          assert "find it" in page, page[-2000:]

      with subtest("the Devices page pairs users with devices, for operators who may see online users"):
          where = fresh.succeed(f"{curl} -o /dev/null -w '%{{redirect_url}}' http://127.0.0.1/rep-devices.php")
          assert "home-error.php" in where, f"no permission, yet not refused: {where!r}"
          grant("rep_online")
          page = fresh.succeed(f"{curl} 'http://127.0.0.1/rep-devices.php?username=${mschapv2.user}&days=0'")
          assert "aa:bb:cc:dd:ee:01" in page, f"{page[-3000:]}\n{php_log(fresh)}"
          # The device alice's stale session was on: both users, flagged as shared.
          page = fresh.succeed(f"{curl} 'http://127.0.0.1/rep-devices.php?mac=AA-BB-CC-DD-EE-01&days=0'")
          assert ">alice<" in page and ">${mschapv2.user}<" in page, page[-3000:]
          assert "text-bg-warning" in page, page[-3000:]
          # The period asked for is the one shown selected, including all time.
          for days in ("7", "30", "90", "365", "0"):
              page = fresh.succeed(f"{curl} 'http://127.0.0.1/rep-devices.php?days={days}'")
              selected = re.findall(r'<option value="([0-9]+)" selected>', page)
              assert selected == [days], (days, selected)
          # Linked from the Reports sidebar.
          assert 'href="rep-devices.php"' in fresh.succeed(f"{curl} http://127.0.0.1/rep-online.php")

      with subtest("daloRADIUS's heartbeat endpoint is not served"):
          code = fresh.succeed(f"{curl} -o /dev/null -w '%{{http_code}}' 'http://127.0.0.1/heartbeat.php?secret_key=sillykey' || true")
          assert code == "404", code

      with subtest("fresh: a wrong operator password does not log in"):
          target = dalo_login(fresh, "wrong")
          assert "login.php" in target, f"wrong password redirected to {target!r}"

      # ---- upgrade from the 2.2-era state ------------------------------------

      with subtest("upgraded: every migration and the index script ran, after a dump"):
          assert sql(upgraded, "SELECT COUNT(*) FROM daloradius_migrations") == str(migrations + 1)
          upgraded.succeed(f"journalctl -u daloradius-migrate | grep -q 'applied {migrations + 1} migration'")
          upgraded.succeed("ls /var/lib/daloradius/backups/radius-*-pre-migrate.sql.gz")
          upgraded.succeed("zgrep -q 'INSERT INTO `operators`' /var/lib/daloradius/backups/radius-*-pre-migrate.sql.gz")
          assert sql(upgraded, "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema='radius' AND table_name='operators' AND column_name IN ('totp_enabled','auth_source')") == "2"
          assert sql(upgraded, "SELECT COUNT(*) FROM information_schema.statistics WHERE table_schema='radius' AND index_name='idx_radacct_username_time'") != "0"

      with subtest("upgraded: settings keep their values, gain 2.4's keys, templates leave the store"):
          conf = upgraded.succeed("cat /var/lib/daloradius/daloradius.conf.php")
          assert "$configValues['CONFIG_DB_USER'] = 'daloradius';" in conf
          assert "CONFIG_OPERATOR_AUTH_LOCAL_ENABLED" in conf
          assert "$configValues['CONFIG_PATH_DALO_TEMPLATES_DIR'] = '/var/lib/daloradius/templates';" in conf
          assert "$configValues['CONFIG_SYSLOG_FILE'] = '/var/log/radius/services.log';" in conf
          assert "$configValues['CONFIG_BOOTLOG_FILE'] = ''';" in conf
          assert "/nix/store/" not in conf
          upgraded.succeed("ls /var/lib/daloradius/daloradius.conf.php.*.bak")
          upgraded.succeed("test -f /var/lib/daloradius/templates/user-welcome.html")
          owner = upgraded.succeed("stat -c %U /var/lib/daloradius/daloradius.conf.php").strip()
          assert owner == "daloradius", owner

      with subtest("upgraded: the existing plain-text operator logs in and is re-hashed"):
          target = dalo_login(upgraded, "${operatorPass}")
          assert "login.php" not in target, f"login failed, redirected to {target!r}\n{php_log(upgraded)}"
          user_list_shows_alice(upgraded)
          stored = sql(upgraded, "SELECT password FROM operators WHERE username = 'tester'")
          assert stored != "${operatorPass}" and stored.startswith("$"), f"operator password not hashed: {stored!r}"
          target = dalo_login(upgraded, "${operatorPass}")
          assert "login.php" not in target, "login with the re-hashed password failed"

      with subtest("upgraded: RADIUS still authenticates against the upgraded database"):
          retry(lambda _: mschapv2_accepted(upgraded))
          assert sql(upgraded, "SELECT callingstationid FROM radpostauth WHERE reply = 'Access-Accept' ORDER BY id DESC LIMIT 1") == "AA-BB-CC-DD-EE-01"

      with subtest("upgraded: a second run changes nothing"):
          dumps = upgraded.succeed("ls /var/lib/daloradius/backups/").split()
          upgraded.succeed("systemctl restart daloradius-config daloradius-migrate")
          upgraded.succeed("journalctl -u daloradius-migrate | tail -n 3 | grep -q 'nothing to apply'")
          upgraded.succeed("journalctl -u daloradius-config | tail -n 3 | grep -q 'nothing to add'")
          assert upgraded.succeed("ls /var/lib/daloradius/backups/").split() == dumps

      with subtest("upgraded: with MariaDB unreachable, the migration service fails without seeding or applying"):
          dumps = upgraded.succeed("ls /var/lib/daloradius/backups/").split()
          upgraded.succeed("systemctl stop mysql")
          out = upgraded.fail(
              "runuser -u daloradius -- env ${
                lib.concatStringsSep " " (
                  lib.mapAttrsToList (
                    k: v: "${k}=${v}"
                  ) nodes.upgraded.systemd.services.daloradius-migrate.environment
                )
              } "
              "${nodes.upgraded.systemd.services.daloradius-migrate.serviceConfig.ExecStart} 2>&1"
          )
          assert "seeding" not in out and "applying" not in out, out
          upgraded.succeed("systemctl start mysql freeradius")
          upgraded.wait_for_unit("freeradius.service")
          assert sql(upgraded, "SELECT COUNT(*) FROM operators") == "1"
          assert sql(upgraded, "SELECT COUNT(*) FROM daloradius_migrations") == str(migrations + 1)
          assert upgraded.succeed("ls /var/lib/daloradius/backups/").split() == dumps

      with subtest("no PHP errors on either"):
          for node in (fresh, upgraded):
              node.fail("journalctl -u phpfpm-daloradius | grep -iE 'PHP (Fatal|Warning|Parse)'")
    '';
}
