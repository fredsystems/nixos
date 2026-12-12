# VM test of fredvps's RADIUS stack (./default.nix) and its daloRADIUS UI
# (../daloradius), as configured, against a seeded database.
#
# The machine runs on America/Denver like fredvps, so the UTC pinning is
# actually exercised: on a UTC test VM it would pass by accident.
{ lib, ... }:
let
  secret = "test-nas-secret";
  operatorPass = "test-operator-pass";
in
{
  name = "fredvps-radius";

  nodes.machine =
    { config, ... }:
    {
      imports = [
        ./default.nix
        ../daloradius
      ];

      time.timeZone = "America/Denver";

      environment.systemPackages = [ config.services.freeradius.package ];

      # On fredvps the certificate comes from ACME, and nginx.nix defines the
      # probe map and rate-limit zone that nginx-harden.nix's snippet uses.
      services.nginx = {
        enable = true;
        virtualHosts."radius.zabnatca.org" = {
          forceSSL = lib.mkForce false;
          enableACME = lib.mkForce false;
        };
        appendHttpConfig = ''
          limit_req_zone $binary_remote_addr zone=general:10m rate=30r/s;
        '';
        commonHttpConfig = ''
          map $uri $blocked_probe_php {
            default 0;
            "~*^/xmlrpc\.php$" 1;
          }
        '';
      };
    };

  testScript = ''
    import re

    def sql(query):
        return machine.succeed(f"mysql -N radius -e \"{query}\"").strip()

    curl = "curl -sf -H 'Host: radius.zabnatca.org' -b /tmp/jar -c /tmp/jar"

    def php_log():
        return machine.succeed("journalctl -u phpfpm-daloradius --no-pager | tail -n 30")

    def dalo_login(password):
        machine.succeed("rm -f /tmp/jar")
        page = machine.succeed(f"{curl} http://127.0.0.1/login.php")
        match = re.search(r'name="csrf_token" type="hidden" value="([^"]+)"', page)
        assert match, f"no CSRF token on the login page: {page[-2000:]}"
        # dologin.php answers with a redirect: home on success, login on failure.
        return machine.succeed(
            f"{curl} -o /dev/null -w '%{{redirect_url}}' --data-urlencode operator_user=tester "
            f"--data-urlencode operator_pass={password} --data-urlencode csrf_token={match.group(1)} "
            "http://127.0.0.1/dologin.php"
        )

    machine.wait_for_unit("mysql.service")
    machine.wait_for_unit("freeradius.service")
    machine.wait_for_unit("phpfpm-daloradius.service")
    machine.wait_for_unit("nginx.service")

    with subtest("seed schema has no default operator"):
        assert sql("SELECT COUNT(*) FROM operators") == "0"

    with subtest("seed a NAS, a user and an operator, as the migrated data has"):
        sql("INSERT INTO nas (nasname, shortname, type, secret) VALUES ('localhost', 'test', 'other', '${secret}')")
        sql("INSERT INTO radcheck (username, attribute, op, value) VALUES ('alice', 'Cleartext-Password', ':=', 'alice-pass')")
        # daloRADIUS creates both rows for a user, and its lists join them.
        sql("INSERT INTO userinfo (username) VALUES ('alice')")
        sql(
            "INSERT INTO operators (username, password, firstname, lastname, title, department, company, "
            "phone1, phone2, email1, email2, messenger1, messenger2, notes) "
            "VALUES ('tester', '${operatorPass}', ${
              "''" + lib.concatStrings (lib.replicate 11 ", ''")
            })"
        )
        # Pages are gated per operator, keyed by script name with - as _.
        sql("INSERT INTO operators_acl (operator_id, file, access) SELECT id, 'mng_list_all', 1 FROM operators WHERE username = 'tester'")
        # Clients are read from the nas table at startup.
        machine.succeed("systemctl restart freeradius")
        machine.wait_for_unit("freeradius.service")

    with subtest("MS-CHAPv2, as the UniFi portal sends, is accepted"):
        machine.wait_until_succeeds("radtest -t mschap alice alice-pass localhost 0 ${secret} | grep -q Access-Accept")

    with subtest("PAP is accepted and a wrong password rejected"):
        machine.succeed("radtest alice alice-pass localhost 0 ${secret} | grep -q Access-Accept")
        machine.succeed("(radtest -t mschap alice wrong localhost 0 ${secret} || true) 2>&1 | grep -q 'got Access-Reject'")

    with subtest("a client with the wrong secret gets nothing"):
        machine.fail("radtest -t mschap alice alice-pass localhost 0 wrong-secret 2>&1 | grep -q Access-Accept")

    with subtest("post-auth rows are written in UTC despite the local timezone"):
        assert sql("SELECT COUNT(*) FROM radpostauth WHERE reply = 'Access-Accept'") == "2", "accepts"
        assert sql("SELECT COUNT(*) FROM radpostauth WHERE reply = 'Access-Reject'") == "1", "reject"
        skew = int(sql("SELECT MAX(ABS(TIMESTAMPDIFF(SECOND, authdate, UTC_TIMESTAMP()))) FROM radpostauth"))
        assert skew < 300, f"authdate is {skew}s off UTC"

    with subtest("accounting Start/Interim/Stop land in radacct, in UTC"):
        common = (
            'User-Name = "alice", Acct-Session-Id = "sess1", NAS-IP-Address = 127.0.0.1, '
            'Calling-Station-Id = "AA-BB-CC-DD-EE-FF", Called-Station-Id = "44-D9-E7-00-00-01:NATCA One", '
            'Framed-IP-Address = 10.0.0.5'
        )
        for status, t in (("Start", 0), ("Interim-Update", 300), ("Stop", 600)):
            machine.succeed(
                f"echo '{common}, Acct-Status-Type = {status}, Acct-Session-Time = {t}' "
                "| radclient -x localhost:1813 acct ${secret} | grep -q Accounting-Response"
            )
        row = sql("SELECT callingstationid, acctsessiontime, acctstoptime IS NOT NULL FROM radacct WHERE acctsessionid = 'sess1'")
        assert row.split("\t") == ["AA-BB-CC-DD-EE-FF", "600", "1"], row
        skew = int(sql("SELECT ABS(TIMESTAMPDIFF(SECOND, acctstarttime, UTC_TIMESTAMP())) FROM radacct WHERE acctsessionid = 'sess1'"))
        assert skew < 300, f"acctstarttime is {skew}s off UTC"

    with subtest("raw logs: accounting kept, login requests kept without MS-CHAP material"):
        machine.succeed("radtest -t mschap alice alice-pass localhost 0 ${secret} | grep -q Access-Accept")
        machine.succeed("ls /var/log/radius/radacct/127.0.0.1/detail-*")
        auth = machine.succeed("cat /var/log/radius/radacct/127.0.0.1/auth-detail-*")
        assert 'User-Name = "alice"' in auth, auth
        for attr in ("MS-CHAP-Challenge", "MS-CHAP2-Response", "User-Password"):
            assert attr not in auth, f"{attr} leaked into auth-detail"

    with subtest("UDP 1812/1813 are opened for the office address only"):
        rules = machine.succeed("iptables -S nixos-fw")
        assert re.search(r"-s 209\.181\.112\.106/32 -p udp .*--dports 1812,1813 -j nixos-fw-accept", rules), rules

    with subtest("daloRADIUS: settings seeded, login works, users come from the database"):
        owner = machine.succeed("stat -c %U /var/lib/daloradius/daloradius.conf.php").strip()
        assert owner == "daloradius", owner
        target = dalo_login("${operatorPass}")
        assert "login.php" not in target, f"login failed, redirected to {target!r}\n{php_log()}"
        users = machine.succeed(f"{curl} http://127.0.0.1/mng-list-all.php")
        if "alice" not in users:
            where = machine.succeed(f"{curl} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' http://127.0.0.1/mng-list-all.php")
            raise AssertionError(f"user list missing alice ({where}): {users[-1500:]!r}\n{php_log()}")

    with subtest("daloRADIUS: a wrong operator password does not log in"):
        target = dalo_login("wrong")
        assert "login.php" in target, f"wrong password redirected to {target!r}"
        page = machine.succeed(f"{curl} http://127.0.0.1/mng-list-all.php")
        assert "alice" not in page

    with subtest("no PHP errors"):
        machine.fail("journalctl -u phpfpm-daloradius | grep -iE 'PHP (Fatal|Warning|Parse)'")
  '';
}
