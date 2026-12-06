# The owner's private SSH keys and GPG key. Imported only by the desktop and
# Darwin profiles: nothing on a server uses them, and a server that holds
# them is one compromise away from leaking them
# (agent-docs/plans/PLAN_11_SECRETS_SPLIT.md). The public halves, and
# authorized_keys, stay in sops.nix for every host.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  username = config.shared.user.name;

  homeDir = import ../lib/home-dir.nix {
    inherit username;
    isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  };
in
{
  config = lib.mkIf config.sops_secrets.enable_secrets.enable {
    sops.secrets = lib.mapAttrs (_: secret: secret // { sopsFile = ./identity/private-keys.yaml; }) {
      "fred-gpg" = {
        owner = username;
        mode = "0600";
      };

      # Hardware-key handles: useless without the YubiKey itself.
      "ssh/yubi_github_private" = {
        path = "${homeDir}/.ssh/id_ed25519_sk";
        owner = username;
        mode = "0600";
      };

      "ssh/yubi_github_private_two" = {
        path = "${homeDir}/.ssh/id_ed25519_sk_github";
        owner = username;
        mode = "0600";
      };

      "ssh/id_ed25519" = {
        path = "${homeDir}/.ssh/id_ed25519";
        owner = username;
        mode = "0600";
      };

      "ssh/id_rsa" = {
        path = "${homeDir}/.ssh/id_rsa";
        owner = username;
        mode = "0600";
      };
    };
  };
}
