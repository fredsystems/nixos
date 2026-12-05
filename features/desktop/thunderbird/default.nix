{
  lib,
  config,
  pkgs,
  ...
}:

let
  allUsers = config.shared.allUsers;
  cfg = config.desktop.thunderbird;

  # Signature name -> sops secret holding its text. The secrets are copied
  # into ~/.thunderbird/signatures at activation; the text cannot go into
  # user.js because that file lives in the Nix store.
  tbSignatures = {
    natca = config.sops.secrets."email/natca/signature".path;
    iCloud = config.sops.secrets."email/icloud/signature".path;
    gMail = config.sops.secrets."email/icloud/signature".path;
    ZABNATCATech = config.sops.secrets."email/icloud/signature".path;
  };

  # Thunderbird prefs pointing an account's identity at a signature file.
  signatureSettings = user: name: id: {
    "mail.identity.id_${id}.attach_signature" = true;
    "mail.identity.id_${id}.sig_file" = "${
      config.users.users.${user}.home
    }/.thunderbird/signatures/${name}.txt";
    "mail.identity.id_${id}.sig_file-rel" = "[ProfD]../signatures/${name}.txt";
  };
in
{
  options.desktop.thunderbird = {
    enable = lib.mkEnableOption "Thunderbird email client";
  };

  config = lib.mkIf cfg.enable {
    home-manager.users = lib.genAttrs allUsers (user: {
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

          iCloud = {
            remote = {
              url = "https://p162-contacts.icloud.com/1011807819/carddavhome/card/";
              type = "carddav";
              userName = "clausen.fred@icloud.com";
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
          Fred = {
            primary = true;

            remote = {
              url = "https://p46-caldav.icloud.com/1011807819/calendars/065BEDFB-A42E-4927-9D2B-ECF01504A979/";
              type = "caldav";
              userName = "clausen.fred@icloud.com";
            };

            thunderbird = {
              enable = true;
              profiles = [ "default" ];
              color = "#000000";
            };
          };

          "Random Data" = {
            remote = {
              url = "https://p46-caldav.icloud.com/1011807819/calendars/01C49603-6F90-4404-838F-DF74491A3AF0/";
              type = "caldav";
              userName = "clausen.fred@icloud.com";
            };

            thunderbird = {
              enable = true;
              profiles = [ "default" ];
              color = "#804000";
            };
          };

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
              settings =
                id:
                {
                  "mail.server.server_${id}.spamActionTargetAccount" = "imap://fclausen%40natca.org@mail.natca.org";
                  "mail.server.server_${id}.spamActionTargetFolder" =
                    "imap://fclausen%40natca.org@mail.natca.org/Junk";
                }
                // signatureSettings user "natca" id;
            };
          };

          gMail = {
            primary = false;
            realName = "Fred Clausen";
            address = "clausen.fred@gmail.com";
            userName = "clausen.fred@gmail.com";
            # Google rejects account passwords from mail clients; with no
            # explicit authentication, this flavor makes Thunderbird use OAuth2.
            flavor = "gmail.com";

            imap = {
              host = "imap.gmail.com";
              port = 993;
              tls.enable = true;
            };

            smtp = {
              host = "smtp.gmail.com";
              port = 587;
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
              settings = signatureSettings user "gMail";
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
              settings = signatureSettings user "iCloud";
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
              lib.mapAttrsToList (name: secret: ''
                cp ${secret} "$sigdir/${name}.txt"
                chmod 600 "$sigdir/${name}.txt"
              '') tbSignatures
            )}
          '';
        };
      };
    });
  };
}
