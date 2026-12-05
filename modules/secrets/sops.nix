{
  config,
  options,
  pkgs,
  lib,
  ...
}:
let
  cfg = config.sops_secrets.enable_secrets;
  user = config.shared.user.name;
  username = user;

  homeDir = import ../lib/home-dir.nix {
    inherit username;
    isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
  };
in
{
  options.sops_secrets.enable_secrets = {
    enable = lib.mkEnableOption "SOPS-encrypted secrets (SSH keys, GPG key, sops-nix module wiring)";
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      pkgs.sops
    ];

    sops = {
      package = lib.mkIf pkgs.stdenv.hostPlatform.isLinux (
        # sops-nix's own default package, from whichever sops-nix the builder
        # wired in (stable or unstable), rather than re-importing the input.
        options.sops.package.default.overrideAttrs (old: {
          # Only change the go-modules FOD (fixed-output derivation) environment.
          # Do NOT set env.GOPROXY / env.GONOSUMDB here: overrideAttrs does a
          # shallow merge, so writing env.X = "..." replaces the entire `env`
          # attr and drops GOFLAGS = "-mod=vendor -trimpath" from the original
          # package — causing the binary to embed the Go store path and fail
          # Nix's disallowedReferences check.
          # The configurePhase already exports GOPROXY=off for the main build
          # (it uses the vendor directory), so those vars are not needed here.
          # GOPROXY is a fallback list. `|` (not `,`) makes Go move to the next
          # entry on ANY error, not just 404/410, so a 5xx or timeout from one
          # mirror still reaches the rest. The aliyun mirror alone has gaps (it
          # 404'd smithy-go v1.27.4 while listing newer versions), which broke
          # the vendor fetch on #2686/#2689. Quote it in shell: `|` is a pipe.
          passthru =
            let
              goproxy = "https://mirrors.aliyun.com/goproxy/|https://goproxy.cn|https://proxy.golang.org|direct";
            in
            (old.passthru or { })
            // {
              overrideModAttrs = _: _: {
                GOPROXY = goproxy;
                GONOSUMDB = "*";
                preBuild = ''
                  export GOPROXY="${goproxy}"
                  export GONOSUMDB="*"
                '';
              };
            };
        })
      );

      defaultSopsFile = ./secrets.yaml;
      defaultSopsFormat = "yaml";
      age.keyFile = "${homeDir}/.config/sops/age/keys.txt";

      # SSH
      secrets = {
        "fred-gpg" = {
          owner = user;
          mode = "0600";
        };

        "ssh/yubi_authorized_signing" = {
          path = "${homeDir}/.config/git/allowed_signers";
          owner = username;
          mode = "0644";
        };

        "ssh/yubi_github_pub" = {
          path = "${homeDir}/.ssh/id_ed25519_sk.pub";
          owner = username;
        };

        "ssh/yubi_github_pub_two" = {
          path = "${homeDir}/.ssh/id_ed25519_sk_github.pub";
          owner = username;
        };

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
        "ssh/id_ed25519.pub" = {
          path = "${homeDir}/.ssh/id_ed25519.pub";
          owner = username;
        };
        "ssh/id_rsa.pub" = {
          path = "${homeDir}/.ssh/id_rsa.pub";
          owner = username;
        };
        "ssh/id_rsa" = {
          path = "${homeDir}/.ssh/id_rsa";
          owner = username;
          mode = "0600";
        };
        "ssh/authorized_keys" = {
          path = "${homeDir}/.ssh/authorized_keys";
          owner = username;
          mode = "0600";
        };
      };
    };

    # The key text itself, not paths: this option takes keys. These are the
    # same keys as the ssh/authorized_keys secret. That secret is a symlink
    # into /run/secrets, which macOS's sshd refuses ("bad ownership or modes
    # for directory /private/var/run"), so on the Macs this list is the only
    # one sshd reads.
    users.users.${username} = {
      openssh.authorizedKeys.keys = [
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQDZ1KTI7CgLDh2fr0v/H9Dv+Trgqd8O+HqAJvg3h6UELfm4shD0qwx9mGRcR+CTXfNZD0VYhFhaIhjVBSQl2I0Zv2sGsn8xYHSSi/Sp16j63FxILTBZ5UOs5IRZENtZQMXhNQohShiqZKomkmy2W2VcmmreEHYiCbjW4fq88ZIVXKmA3Phqo3D3nR/E2e/eEYl8QrrLgKJhToB/7QOS8488qgPLIkBcHnFYgoPsvJTKebBsuGHSiRuAVC2HyBCqe8pC7ibnBX9wlLaIukHmsFmho+wYcZWcH7txVfhPzmPbVaDOl9dK0T7qvzflAjINgK42hRwXZ3yDXvbgJmaUhMPzeTHsDOHS8VNsPaKQgpTEuua7mQRaYg28E//pSQKGQmSmQlhyAU6AyfC088DPu6mb2yVUfFBUM0hMZtlf10Q9QCgInUiU7bYPWazD2ZGIhI3bw3Xnc1ek50f2XeNNO4l/x2p31+sekaHfeOTn2yMompvWQrhwnhRzuZWpcKU2ATk= fred@iMac-Pro.local"
        "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDf4ZFpEet+dIofZKF5eABBwB+potk08gRAQiAXGSFWu10vJlUw5DRq62TcTsXWm0Wq8uAET5U6dW0fUVG7AbACXmzyQp4Jy1tx5USFQHxoMGxCp490PiAZ3W713Pgvj8jD7rOoUdxnPRMIFVUML2bUkWfiX+QZbJeZtgpCyOErvHRr8HM8KtGMNvKNRbSuB0MdVaTy2oBgEAXdWguy2Mi1ryJSCN7jVLHBWUQ3UFinENuTSCbnp4790CmDVYPunNs5s1R0mGCUeXToti/jKz+XbrwiRuAAQNrNjqFI3hHqVQ7DTAnZIp2Ooz3YlUDnSAp39TbWSru4EDCW8c10nH+N fredclausen@Rackstation"
        "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIPHxSJKwLvCORgGpJK0PttCCDsCp9tjepORbFmij/MtaAAAABHNzaDo= 43556888+fredclausen@users.noreply.github.com"
      ];
    };
  };
}

## This is the flow for adding a new system:
# 1. Clone this repository to the new system.
# 2. Run `add_new_system_sop.sh` to generate new age keys and SSH keys ON THE NEW SYSTEM. This is safe for a new system.
# 3. Add the new age public key to `.sops.yaml`. This needs to be done on a system that already has access to the secrets.
# 4. Re-encrypt the secrets with the updated keys `sops updatekeys secrets.yaml`
# 5. Commit the updated `.sops.yaml` and `secrets.yaml` files.
# 6. Push the changes to the repository.
# 7. On the new system, pull the latest changes from the repository.
# 8. On the new system pamu2fcfg -u fred | tee ~/test.txt, copy the key to sops secrets.yaml....this is if you want yubikey
# 8. Rebuild the NixOS configuration to apply the changes and decrypt the secrets.
#
# For the full runbook -- adding a recipient, revoking a compromised one
# (including why `sops updatekeys` alone does not revoke access and
# `sops rotate` is also required), and verifying all recipients can still
# decrypt -- see agent-docs/SOPS_AGE_KEY_ROTATION.md.
