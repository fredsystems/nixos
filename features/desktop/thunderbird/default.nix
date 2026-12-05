{
  lib,
  config,
  pkgs,
  ...
}:

let
  allUsers = config.shared.allUsers;
  cfg = config.desktop.thunderbird;

  tbSignatures = {
    natca = {
      email = "fclausen@natca.org";
      secret = config.sops.secrets."email/natca/signature".path;
    };
    iCloud = {
      email = "clausen.fred@icloud.com";
      secret = config.sops.secrets."email/icloud/signature".path;
    };

    gMail = {
      email = "clausen.fred@gmail.com";
      secret = config.sops.secrets."email/icloud/signature".path;
    };

    ZABNATCATech = {
      email = "zabnatca.tech@gmail.com";
      secret = config.sops.secrets."email/icloud/signature".path;
    };
  };
in
{
  options.desktop.thunderbird = {
    enable = lib.mkEnableOption "Thunderbird email client";
  };

  config = lib.mkIf cfg.enable {
    home-manager.users = lib.genAttrs allUsers (_: {
      programs.thunderbird = {
        enable = true;

        settings = {
        };

        profiles."default" = {
          isDefault = true;
          settings = {
          };

          accountsOrder = [
            "iCloud"
            "NATCA"
            "gMail"
            # "ZAB NATCA Tech"
          ];
        };
      };

      accounts = {
        contact.accounts = {
          "NATCA Personal" = {
            remote = {
              url = "https://mail.natca.org/SOGo/dav/fclausen@natca.org/Contacts/personal/";
              type = "carddav";
              userName = "fclausen@natca.org";
            };

            thunderbird = {
              enable = true;
              profiles = [ "default" ];
            };
          };

          "NATCA Directory" = {
            remote = {
              url = "https://mail.natca.org/SOGo/dav/fclausen@natca.org/Contacts/natca.org/";
              type = "carddav";
              userName = "fclausen@natca.org";
            };

            thunderbird = {
              enable = true;
              profiles = [ "default" ];
            };
          };
        };

        calendar.accounts = {
          NATCA = {
            remote = {
              url = "https://mail.natca.org/SOGo/dav/fclausen@natca.org/Calendar/personal/";
              type = "caldav";
              userName = "fclausen@natca.org";
            };

            thunderbird = {
              enable = true;
              profiles = [ "default" ];
            };
          };
        };

        email.accounts = {
          NATCA = {
            primary = false;
            realName = "Fred Clausen";
            address = "fclausen@natca.org";
            userName = "fclausen@natca.org";

            imap = {
              host = "mail.natca.org";
              port = 993;
              tls.enable = true;
            };

            smtp = {
              host = "mail.natca.org";
              port = 587;
              authentication = "login";
              tls = {
                enable = true;
                useStartTls = true;
              };
            };

            signature = {
              showSignature = "append";
            };

            thunderbird = {
              enable = true; # generate thunderbird config for this account
              profiles = [ "default" ]; # attach to that profile
              # Junk moves to this account's own Junk folder, not the pre-migration server's.
              settings = id: {
                "mail.server.server_${id}.spamActionTargetAccount" = "imap://fclausen%40natca.org@mail.natca.org";
                "mail.server.server_${id}.spamActionTargetFolder" =
                  "imap://fclausen%40natca.org@mail.natca.org/Junk";
              };
            };
          };

          gMail = {
            primary = false;
            realName = "Fred Clausen";
            address = "clausen.fred@gmail.com";
            userName = "clausen.fred@gmail.com";

            imap = {
              host = "imap.gmail.com";
              port = 993;
              tls.enable = true;
            };

            smtp = {
              host = "smtp.gmail.com";
              port = 587;
              authentication = "login";
              tls = {
                enable = true;
                useStartTls = true;
              };
            };

            signature = {
              showSignature = "append";
            };

            thunderbird = {
              enable = true; # generate thunderbird config for this account
              profiles = [ "default" ]; # attach to that profile
            };
          };

          # "ZAB NATCA Tech" = {
          #   primary = false;
          #   realName = "Fred Clausen";
          #   address = "zabnatca.tech@gmail.com";
          #   userName = "zabnatca.tech@gmail.com";

          #   imap = {
          #     host = "imap.gmail.com";
          #     port = 993;
          #     tls.enable = true;
          #   };

          #   smtp = {
          #     host = "smtp.gmail.com";
          #     port = 587;
          #     tls = {
          #       enable = true;
          #     };
          #   };

          #   signature = {
          #     showSignature = "append";
          #   };

          #   thunderbird = {
          #     enable = true; # generate thunderbird config for this account
          #     profiles = [ "default" ]; # attach to that profile
          #   };
          # };

          iCloud = {
            primary = true;
            realName = "Fred Clausen";
            address = "clausen.fred@icloud.com";
            userName = "clausen.fred@icloud.com";

            imap = {
              host = "imap.mail.me.com";
              port = 993;
              tls.enable = true;
            };

            smtp = {
              host = "smtp.mail.me.com";
              port = 587;
              authentication = "login";
              tls = {
                enable = true;
                useStartTls = true;
              };
            };

            signature = {
              showSignature = "append";
            };

            thunderbird = {
              enable = true; # generate thunderbird config for this account
              profiles = [ "default" ]; # attach to that profile
            };
          };
        };
      };

      # Catppuccin theme integration
      catppuccin.thunderbird.enable = true;

      home = {
        packages = with pkgs; [
          birdtray
        ];

        activation = {
          thunderbirdSignatureFiles = lib.mkAfter ''
            sigdir="$HOME/.thunderbird/signatures"
            mkdir -p "$sigdir"

            ${lib.concatStringsSep "\n" (
              lib.mapAttrsToList (name: v: ''
                cp ${v.secret} "$sigdir/${name}.txt"
                chmod 600 "$sigdir/${name}.txt"
              '') tbSignatures
            )}
          '';

          thunderbirdSignaturePrefs = lib.mkAfter ''
            profile="$HOME/.thunderbird/default"
            sig_path="$HOME/.thunderbird/signatures"
            prefs="$profile/prefs.js"

            # If Thunderbird has never been run, bail safely
            [ -f "$prefs" ] || exit 0

            ${lib.concatStringsSep "\n" (
              lib.mapAttrsToList (name: v: ''
                id="$(
                  ${pkgs.ripgrep}/bin/rg -m1 \
                    "user_pref\\(\"mail.identity.id_[^.]+\\.useremail\", \"${v.email}\"" \
                    "$prefs" 2>/dev/null || true \
                  | sed -E 's/.*mail.identity.id_([^.]+)\.useremail.*/\1/' \
                  | tr -d '\n'
                )"

                if [ -n "$id" ]; then
                  tmp="$(mktemp)"

                  ${pkgs.gawk}/bin/awk -v id="$id" '
                    $0 ~ "^user_pref\\(\"mail.identity.id_" id "\\.(sig_|htmlSigText|attach_signature)" {
                      next
                    }
                    { print }
                  ' "$prefs" > "$tmp"

                  mv "$tmp" "$prefs"

                  printf '%s\n' \
                    "user_pref(\"mail.identity.id_$id.attach_signature\", true);" \
                    "user_pref(\"mail.identity.id_$id.sig_file\", \"$sig_path/${name}.txt\");" \
                    "user_pref(\"mail.identity.id_$id.sig_file-rel\", \"[ProfD]../signatures/${name}.txt\");" \
                    >> "$prefs"
                fi

              '') tbSignatures
            )}
          '';
        };
      };
    });
  };
}
