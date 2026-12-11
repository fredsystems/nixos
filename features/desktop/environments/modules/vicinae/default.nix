{
  lib,
  config,
  ...
}:
let
  allUsers = config.shared.allUsers;
  cfg = config.desktop.environments.modules.vicinae;
in
{
  options.desktop.environments.modules.vicinae = {
    enable = lib.mkEnableOption "vicinae";
  };

  config = lib.mkIf cfg.enable {
    home-manager.users = lib.genAttrs allUsers (_: {
      programs.vicinae = {
        enable = true;
        systemd = {
          enable = true;
        };
        # The file indexer rescans all of $HOME every few minutes and
        # re-inserts every row, so its FTS5 indexes grow without bound
        # (~500 GB for ~300k files, ~110 MB/s of sustained writes).
        settings.providers.files.preferences.autoIndexing = false;
      };
      catppuccin.vicinae.enable = true;
    });
  };
}
