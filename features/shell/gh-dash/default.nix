{
  config,
  lib,
  pkgs,
  ...
}:
let
  allUsers = config.shared.allUsers;

  # gh-dash shells out to open the selected item in the browser. The default
  # `openGithub` builtin spawns the browser as a child that inherits gh-dash's
  # controlling TTY, so any stderr the browser (or its GTK theme parser) emits
  # is written straight into the bubbletea draw buffer and corrupts the TUI.
  # Override the `o` keybind in both views with a fully detached opener:
  # setsid + redirect both streams to /dev/null so nothing can leak back.
  #
  # FIXME(gh-dash-829-browser-stderr): This whole `keybindings` override is a
  # WORKAROUND, not a fix.
  #   - issue: https://github.com/dlvhdr/gh-dash/issues/829
  #   - https://github.com/dlvhdr/gh-dash/pull/861 (v4.25.0) did NOT fix it: we
  #     reverted this override (PR #1942, commit e385adbf) and had to restore it.
  #   - https://github.com/dlvhdr/gh-dash/pull/1002 (v4.28.1) targets the cause
  #     #861 missed, cli/browser writing to its own stdout and stderr.
  #
  # Revert: once our pin has gh-dash >= 4.28.1, delete this and confirm by hand
  # that the TUI stays clean on `o`. See
  # .github/workflows/track-upstream-fixes.yaml.
  openDetached =
    url:
    "${lib.getExe' pkgs.util-linux "setsid"} -f "
    + "${lib.getExe' pkgs.xdg-utils "xdg-open"} ${url} "
    + ">/dev/null 2>&1";
in
{
  config = {
    home-manager.users = lib.genAttrs allUsers (_: {
      programs.gh-dash = {
        enable = true;
        settings = {
          keybindings = {
            prs = [
              {
                key = "o";
                command = openDetached "https://github.com/{{.RepoName}}/pull/{{.PrNumber}}";
              }
            ];
            issues = [
              {
                key = "o";
                command = openDetached "https://github.com/{{.RepoName}}/issues/{{.IssueNumber}}";
              }
            ];
          };
          prSections = [
            {
              title = "fredsystems";
              filters = "is:pr is:open org:fredsystems";
            }
            {
              title = "sdr-enthusiasts";
              filters = "is:pr is:open org:sdr-enthusiasts";
            }
            {
              title = "fredclausen";
              filters = "is:pr is:open user:fredclausen";
            }
          ];
        };
      };

      catppuccin.gh-dash.enable = true;
    });
  };
}
