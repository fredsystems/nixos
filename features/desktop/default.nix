{
  lib,
  config,
  ...
}:
let
  cfg = config.desktop;
  allUsers = config.shared.allUsers;
in
{
  options.desktop = {
    enable = lib.mkEnableOption "desktop environment";

    enable_extra = lib.mkEnableOption "extra desktop applications (packages that do not work on arm64)";

    enable_games = lib.mkEnableOption "games";

    enable_streaming = lib.mkEnableOption "streaming applications";
  };

  imports = [
    ./environments

    ./1password
    ./airframes
    ./alacritty
    ./appimage
    ./audio
    ./bluebubbles
    ./brave
    ./chatgpt
    ./clipboard
    ./discord
    ./firefox
    ./flatpak
    ./fonts
    ./freminal
    ./freminal/linux-xdg.nix
    ./frext
    ./g5a
    ./ghostty
    ./githubdesktop
    ./kitty
    ./ladybird
    ./lan-mouse
    ./lan-mouse/linux.nix
    ./ledger-live
    ./libreoffice
    ./missioncenter
    ./multiviewer
    ./music
    ./nix-ld
    ./obs
    ./photocraft
    ./pinta
    ./print
    ./sqlitebrowser
    ./steam
    ./stockfish
    ./thunderbird
    ./tmog
    ./tradingview
    ./trezor
    ./ventoy
    ./vlc
    ./vscode
    ./wezterm
    ./wireshark
    ./yubikey
    ./yubikey/linux.nix
    ./zed
  ];

  config = lib.mkIf cfg.enable {
    desktop = {
      # The Linux build is x86_64 only.
      airframes.enable = lib.mkDefault cfg.enable_extra;
      alacritty.enable = lib.mkDefault true;
      appimage.enable = lib.mkDefault cfg.enable_extra;
      audio.enable = lib.mkDefault true;
      bluebubbles.enable = lib.mkDefault true;
      brave.enable = lib.mkDefault true;
      chatgpt.enable = lib.mkDefault true;
      clipboard.enable = lib.mkDefault true;
      discord.enable = lib.mkDefault cfg.enable_extra;
      environments.enable = lib.mkDefault true;
      firefox.enable = lib.mkDefault true;
      flatpak.enable = lib.mkDefault true;
      fonts.enable = lib.mkDefault true;
      freminal.enable = lib.mkDefault true;
      frext.enable = lib.mkDefault true;
      g5a.enable = lib.mkDefault true;
      ghostty.enable = lib.mkDefault true;
      githubdesktop.enable = lib.mkDefault true;
      kitty.enable = lib.mkDefault true;
      # FIXME(nixpkgs-ladybird-rust-1-100-rustffi): WORKAROUND, not a fix.
      # The nixpkgs bump to rustc 1.100.1 (1.99.1 before it) breaks
      # ladybird 0-unstable-2026-11-01: its generated Rust FFI header is
      # no longer where the build expects it ("Failed to find RustFFI.h in
      # Cargo build output for libtextcodec_rust", Meta/CMake/
      # sync_rust_ffi_header.cmake), which fails both desktops'
      # user-environment. Confirmed to be the toolchain and not our
      # config: the ladybird derivation here is byte-identical to plain
      # nixpkgs at this revision, and the same ladybird builds on the
      # previous pin, whose only relevant difference is rustc 1.99.1.
      # Unlike nodejs there is no older rustc attribute to pin, so the
      # browser is disabled until upstream catches up. Not reported
      # upstream yet. Restore this line to `lib.mkDefault true` once
      # ladybird builds again; tracked in
      # .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      ladybird.enable = lib.mkDefault false;
      # No `lan-mouse.enable` line here on purpose, unlike every other entry
      # in this block. It pairs one specific machine with one specific peer
      # sitting at one specific edge of that machine's monitor layout, so
      # there is no fleet-wide default that would be correct -- enabling it
      # here would put a phantom screen edge on Daytona, whose desk has no
      # second computer beyond it. Hosts opt in individually; see
      # hosts/linux/maranello/configuration.nix.
      ledger.enable = lib.mkDefault cfg.enable_extra;
      libreoffice.enable = lib.mkDefault true;
      # FIXME(nixpkgs-607214-mission-center): WORKAROUND, not a fix.
      # mission-center 1.2.0 no longer builds: its magpie-platform-linux
      # build script resolves a hostname, which a build sandbox refuses
      # ("failed to lookup address information"), so both desktops'
      # user-environment fails. Reproduced on Hydra, reported upstream as
      # https://github.com/NixOS/nixpkgs/issues/607214. Disabled rather
      # than patched: it is a GUI task manager, and nothing else needs it.
      # Restore this line to `lib.mkDefault true` once #607214 is fixed in
      # our pin; tracked in .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      missioncenter.enable = lib.mkDefault false;
      multiviewer.enable = lib.mkDefault true;
      music.enable = lib.mkDefault cfg.enable_extra;
      nix-ld.enable = lib.mkDefault true;
      obs.enable = lib.mkDefault cfg.enable_streaming;
      onepassword.enable = lib.mkDefault true;
      photocraft.enable = lib.mkDefault true;
      pinta.enable = lib.mkDefault true;
      print.enable = lib.mkDefault true;
      sqlitebrowser.enable = lib.mkDefault true;
      steam.enable = lib.mkDefault cfg.enable_games;
      stockfish.enable = lib.mkDefault true;
      thunderbird.enable = lib.mkDefault true;
      # The Linux build is pinned x86_64 only (see overlays/tmog.nix).
      tmog.enable = lib.mkDefault cfg.enable_extra;
      tradingview.enable = lib.mkDefault cfg.enable_extra;
      trezor.enable = lib.mkDefault cfg.enable_extra;
      ventoy.enable = lib.mkDefault true;
      vlc.enable = lib.mkDefault true;
      vscode.enable = lib.mkDefault true;
      wezterm.enable = lib.mkDefault true;
      wireshark.enable = lib.mkDefault true;
      yubikey.enable = lib.mkDefault true;
      zed.enable = lib.mkDefault true;
    };

    home-manager.users = lib.genAttrs allUsers (_: {
      catppuccin.cursors.enable = true;
      # The catppuccin cursors module sets `home.pointerCursor` (name/package)
      # but not `home.pointerCursor.enable`, so home-manager falls back to its
      # deprecated "non-null implies enabled" path and emits an
      # `evaluation warning:` that fails our CI. home-manager expects this key
      # to be set explicitly, so we do so here regardless of upstream.
      home.pointerCursor.enable = true;
    });
  };
}
