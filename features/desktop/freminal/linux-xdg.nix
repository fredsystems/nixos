{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.desktop.freminal;
  allUsers = config.shared.allUsers;
  desktopId = "freminal.desktop";
in
{
  # Make freminal the terminal every launcher and tool reaches for when it
  # opens a Terminal=true desktop entry (btop, yazi, nvim, ...). Each lookup
  # mechanism in use gets its own entry, because no two tools agree on one.
  config = lib.mkIf cfg.enable {
    # Noctalia (and most CLI tools) try $TERMINAL first, then an
    # `x-terminal-emulator` binary, then a hard-coded list that starts with
    # ghostty. Both are invoked as `<terminal> -e <command>`.
    environment.sessionVariables.TERMINAL = "freminal";
    environment.systemPackages = [
      (pkgs.runCommand "x-terminal-emulator" { } ''
        mkdir -p $out/bin
        ln -s ${pkgs.freminal}/bin/freminal $out/bin/x-terminal-emulator
      '')
    ];

    # xdg-terminal-exec: read by vicinae and by GLib (g_desktop_app_info_launch
    # runs xdg-terminal-exec first), writes /etc/xdg/xdg-terminals.list.
    xdg.terminal-exec = {
      enable = true;
      settings.default = [ desktopId ];
    };

    # The older MIME-based lookup: vicinae's fallback when no
    # xdg-terminals.list matches, and COSMIC's "default terminal" setting.
    home-manager.users = lib.genAttrs allUsers (_: {
      xdg.mimeApps = {
        associations.added."x-scheme-handler/terminal" = [ desktopId ];
        defaultApplications."x-scheme-handler/terminal" = [ desktopId ];
      };
    });
  };
}
