{
  config,
  lib,
  ...
}:

let
  allUsers = config.shared.allUsers;
in
{
  config = {
    home-manager.users = lib.genAttrs allUsers (
      _: {
        programs.nushell = {
          enable = true;
          # Its default depends on home.stateVersion and it warns (fatal in
          # CI) until set explicitly. Hosts on older stateVersions never get
          # the new default, so this stays.
          loadSessionVariables = true;
        };

        catppuccin.nushell.enable = true;
      }
    );
  };
}
