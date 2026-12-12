# The Freminal project's Discord bot (github:fredsystems/freminal-bot).
#
# It mirrors fredsystems/freminal's issues, pull requests and releases into
# the Freminal Discord, and grants contributor roles to members who link their
# GitHub account. GitHub delivers webhooks to https://bot.freminal.com/github/webhook,
# which nginx.nix proxies to the loopback listener below; nothing else on that
# vhost is exposed.
#
# SECRETS
#
# All of it lives in modules/secrets/services/freminal-bot.yaml, including the
# non-secret Discord and GitHub IDs (the `environment` key, a KEY=value file
# loaded as the unit's EnvironmentFile), so the bot's whole configuration can
# be changed without a Nix edit. The three real secrets are handed to the unit
# with LoadCredential by the bot's own module: it runs with DynamicUser, so
# there is no stable uid to give a sops file to, and systemd reads the
# root-owned paths before dropping privileges.
#
# STATE
#
# /var/lib/freminal-bot/freminal-bot.sqlite maps every issue, pull request and
# release to its Discord message, and holds account links and role grants.
# Losing it makes the bot post every open item and the latest releases again.
{ config, inputs, ... }:
let
  secret = {
    sopsFile = ../../../modules/secrets/services/freminal-bot.yaml;
    restartUnits = [ "freminal-bot.service" ];
  };
in
{
  imports = [ inputs.freminal-bot.nixosModules.default ];

  sops.secrets = {
    "freminal-bot/discord_token" = secret // {
      key = "discord_token";
    };
    "freminal-bot/github_app_private_key" = secret // {
      key = "github_app_private_key";
    };
    "freminal-bot/github_webhook_secret" = secret // {
      key = "github_webhook_secret";
    };
    "freminal-bot/environment" = secret // {
      key = "environment";
    };
  };

  services.freminal-bot = {
    enable = true;
    # Must match the proxyPass target of the bot.freminal.com vhost.
    listenAddress = "127.0.0.1:8787";
    environmentFile = config.sops.secrets."freminal-bot/environment".path;
    discordTokenFile = config.sops.secrets."freminal-bot/discord_token".path;
    githubAppPrivateKeyFile = config.sops.secrets."freminal-bot/github_app_private_key".path;
    githubWebhookSecretFile = config.sops.secrets."freminal-bot/github_webhook_secret".path;
  };
}
