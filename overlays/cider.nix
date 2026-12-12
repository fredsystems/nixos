# Cider (https://cider.sh/) -- Apple Music client built on castlabs'
# Electron (Widevine). Closed source and not in nixpkgs.
#
# Built from the .deb in Cider's apt pool (https://repo.cider.sh/apt/pool/main/)
# rather than an AppImage: the pool keeps every versioned artifact online, so
# a pinned URL keeps working after a release. The .deb is a stock
# electron-builder layout, so it is patched the way nixpkgs patches its own
# Electron binaries (pkgs/development/tools/electron/binary/generic.nix):
# interpreter + rpath on the main binary and crashpad handler, rpath on the
# bundled ANGLE libraries, and nixpkgs' vulkan-loader in place of the bundled
# one.
#
# The pin lives in cider.json.
#
# Usage in overlays/default.nix:
#   cider3 = final.callPackage ./cider.nix { };
{
  lib,
  stdenv,
  fetchurl,
  dpkg,
  makeShellWrapper,
  wrapGAppsHook3,
  xdg-utils,
  alsa-lib,
  at-spi2-atk,
  cairo,
  cups,
  dbus,
  expat,
  gdk-pixbuf,
  glib,
  gtk3,
  gtk4,
  libdrm,
  libgbm,
  libGL,
  libnotify,
  libpulseaudio,
  libsecret,
  libx11,
  libxcb,
  libxcomposite,
  libxdamage,
  libxext,
  libxfixes,
  libxkbcommon,
  libxkbfile,
  libxrandr,
  libxshmfence,
  nspr,
  nss,
  pango,
  pciutils,
  pipewire,
  speechd-minimal,
  systemd,
  vulkan-loader,
}:
let
  pin = lib.importJSON ./cider.json;
  pname = "cider3";
  appDir = "share/cider";

  electronLibPath = lib.makeLibraryPath [
    alsa-lib
    at-spi2-atk
    cairo
    cups
    dbus
    expat
    gdk-pixbuf
    glib
    gtk3
    gtk4
    libdrm
    libgbm
    libGL
    libnotify
    libpulseaudio
    libsecret
    libx11
    libxcb
    libxcomposite
    libxdamage
    libxext
    libxfixes
    libxkbcommon
    libxkbfile
    libxrandr
    libxshmfence
    nspr
    nss
    pango
    pciutils
    pipewire
    speechd-minimal
    stdenv.cc.cc
    systemd
    vulkan-loader
  ];
in
stdenv.mkDerivation {
  inherit pname;
  inherit (pin) version;

  src = fetchurl {
    inherit (pin) url hash;
  };

  nativeBuildInputs = [
    dpkg
    makeShellWrapper
    wrapGAppsHook3
  ];

  buildInputs = [
    glib
    gtk3
    gtk4
  ];

  dontConfigure = true;
  dontBuild = true;
  dontWrapGApps = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/share
    cp -r usr/lib/cider $out/${appDir}
    # setuid helper; useless in the store and Electron falls back to the
    # user-namespace sandbox without it.
    rm $out/${appDir}/chrome-sandbox

    install -Dm644 usr/share/pixmaps/cider.png -t $out/share/pixmaps
    install -Dm644 usr/share/applications/cider.desktop \
      $out/share/applications/${pname}.desktop
    substituteInPlace $out/share/applications/${pname}.desktop \
      --replace-fail 'Exec=cider %U' "Exec=$out/bin/${pname} %U"

    runHook postInstall
  '';

  postFixup = ''
    patchelf \
      --set-interpreter "$(cat $NIX_CC/nix-support/dynamic-linker)" \
      --set-rpath "${electronLibPath}:$out/${appDir}" \
      $out/${appDir}/Cider \
      $out/${appDir}/chrome_crashpad_handler

    patchelf \
      --set-rpath "${
        lib.makeLibraryPath [
          libGL
          libx11
          libxcb
          libxext
          pciutils
          vulkan-loader
        ]
      }" \
      $out/${appDir}/lib*GL*

    rm $out/${appDir}/libvulkan.so.1
    ln -s -t $out/${appDir} ${lib.getLib vulkan-loader}/lib/libvulkan.so.1

    makeShellWrapper $out/${appDir}/Cider $out/bin/${pname} \
      --prefix PATH : ${lib.makeBinPath [ xdg-utils ]} \
      --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform-hint=auto --enable-features=WaylandWindowDecorations}}" \
      "''${gappsWrapperArgs[@]}"
  '';

  meta = {
    description = "Cross-platform Apple Music client";
    homepage = "https://cider.sh/";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = pname;
  };
}
