# Plan 17: Homebrew audit, then iMessage on Linux

- **Status:** complete (merged 2026-12-05, #3145; activated the same
  day). Part 1 is done and
  deployed to both Macs. Part 2: 17.1-17.5 done and deployed on
  2026-12-05 (Mac Studio, corehub, maranello, Daytona; a message sent
  from the desktop client); 17.6 taken out of the plan, the owner
  handling FileVault separately. Completes ahead
  of Plans 11, 14 and 15 by the owner's decision (14 is tabled, 11 and
  15 not started).
- **Branch:** `docs/plan-16-complete`, alongside that day's Thunderbird
  and SSH fixes.
- **Depends on:** nothing.

## Goal

1. **Homebrew.** Both Macs install only what is still wanted, Homebrew
   stops warning, and what it installs is the declared list and nothing
   else.
2. **iMessage on Linux.** Read and send iMessage from Daytona and
   maranello through BlueBubbles, with the server on a Mac.

## Background

### Homebrew today

`modules/services/homebrew.nix` is imported by
`modules/base/system-darwin.nix`, so both Macs (`Freds-Mac-Studio`,
`Freds-MacBook-Pro`) get one shared list: 2 taps (one commented out), 7
brews, 25 casks and 18 Mac App Store apps.

`homebrew.onActivation` is not set, so nix-darwin's defaults apply:
`cleanup = "none"`, `autoUpdate = false`, `upgrade = false`. Anything
installed with `brew install` by hand stays installed and undeclared,
and nothing is upgraded at activation. That is the likely source of
drift.

Audit of 2026-12-05 (Homebrew 7.0.19):

- **Mac Studio** matched the list exactly, plus the `mas` formula.
- **MacBook Pro** also had the `prometheus` formula, the casks `docker`
  and `ledger-live` (old names of `docker-desktop` and `ledger-wallet`,
  both also installed), `visual-studio` and
  `mono-mdk-for-visual-studio` (Visual Studio for Mac, retired 2024),
  and the taps `homebrew/bundle` (deprecated) and `mas-cli/tap`.
- **`brew doctor`, both:** `angry-ip-scanner` disabled (fails
  Gatekeeper), `macupdater` deprecated (discontinued), the
  `pothosware/pothos` tap untrusted with nothing from it installed,
  `openssl@4` unlinked, `/opt/homebrew/sbin` not on PATH (it held only
  Homebrew openssh's `sshd`), and on the Mac Studio Xcode 26.6 too old.

Part 1 as done: `onActivation` cleanup `uninstall`, `autoUpdate` and
`upgrade` on; the pothos tap, `angry-ip-scanner` and `macupdater`
removed; `telnet`, `vttest`, `trunk`, `cargo-make`, `diesel` and
`openssh` moved to nixpkgs in `profiles/darwin.nix` (telnet alone out of
`inetutils`, whose `ping`, `ifconfig` and others would shadow macOS's),
plus `mas` so `mas upgrade` still works. `gcc` stays in Homebrew. With
`upgrade` on, `brew bundle` also runs `mas upgrade` on outdated
`masApps` at activation (Homebrew's `bundle/extensions/mac_app_store.rb`).

### BlueBubbles

- **Server:** macOS only. It drives Messages.app through AppleScript
  and reads `chat.db`, so it needs a Mac that stays on, signed in to
  iMessage, with Full Disk Access. Default port 1234, REST plus
  WebSocket.
- **Private API (optional):** typing indicators, tapbacks, inline
  replies, edit and unsend. Needs SIP disabled (`csrutil disable`) and
  library validation off on the server Mac
  (<https://docs.bluebubbles.app/private-api/installation>). Without it:
  send and receive, read receipts, attachments. Reports in 2026 have
  edit broken on macOS 26.
- **Install:** the `bluebubbles` Homebrew cask is disabled (fails
  Gatekeeper, 2026-09-01). Releases are on GitHub
  (`BlueBubblesApp/bluebubbles-server`, 1.9.12 on 2026-10-27).
- **TLS:** with "Use Custom Certificate" the server reads
  `~/Library/Application Support/bluebubbles-server/Certs/server.pem`
  and `server.key`.
- **Desktop client:** `pkgs.bluebubbles` 2.1.1 in nixpkgs (upstream is
  at 2.1.6), Linux only. Unfree in nixpkgs because of its bundled
  ObjectBox library (`objectbox-linux`).
- **Notifications:** desktop clients hold the WebSocket open, so
  Firebase (FCM) matters only for the mobile clients. Whether the
  server can run without a Firebase project is to be confirmed.
- **Reachability:** BlueBubbles' docs default to a Cloudflare tunnel or
  ngrok. Here the LAN and Tailscale are enough, as for Home Assistant.

## Decisions

- **Part 1 (confirmed 2026-12-05):** cleanup `uninstall`, with
  `autoUpdate` and `upgrade` at activation; one shared list for both
  Macs; `openssh` leaves Homebrew; `gcc` stays.
- Anything available and working from nixpkgs moves out of Homebrew,
  with the reason recorded where it stays in Homebrew.
- **Part 2 (confirmed 2026-12-05):** the server is the Mac Studio,
  which stays on and logged in to the owner's Apple ID. Private API on;
  SIP and library validation disabled by the owner on 2026-12-05,
  accepting that the Mac also runs the GitHub Actions runners. Reached
  on the LAN and the tailnet only, no public tunnel.
- **TLS on the Mac, not through corehub.** BlueBubbles has its own
  password, so proxying it through corehub's nginx would put the
  password on the LAN in the clear on the second hop (the reason ai,
  jellyfin and nvr serve TLS themselves). The Mac issues its own
  certificate by DNS-01, like corehub, fredhub and nvrhub, and corehub
  only answers DNS for the name (`externalTlsHosts`). Clients use
  `https://bluebubbles.int.fredsystems.org:1234`.
- **The server app is installed by hand**, not declared: the cask is
  disabled, and TCC's grants are tied to the installed app. It updates
  itself.

## Part 2 subtasks

- **17.1 Install and set up the server (owner, by hand).** Install
  BlueBubbles Server from GitHub releases, sign it in to Messages, grant
  Full Disk Access, Accessibility and Automation, set a server password,
  set Proxy Service to Dynamic DNS with the URL above, turn on start at
  login and the Private API, and skip Firebase if setup allows it.
  Done when the Private API status shows connected.
  - The setup wizard defaults to a Cloudflare tunnel: on 2026-12-05 it
    ran `cloudflared` from 10:15 to 10:28, until Proxy Service was set
    to Dynamic DNS. On a reinstall, set Dynamic DNS first.
  - On macOS 27.3 with server 1.9.12 the helper injects and connects,
    but marking a chat read and fetching an attachment that Messages in
    iCloud has not downloaded to the Mac both fail with "Selector not
    found": the bundled helper calls Messages methods 27.3 no longer
    has. Upstream; similar to BlueBubblesApp/bluebubbles-server#898.
    Untested workaround: open the conversation in Messages on the Mac,
    which should download its attachments.
- **17.2 Certificate (agent).** `hosts/darwin/Freds-Mac-Studio/
  bluebubbles.nix`: a launchd user agent runs lego daily (DNS-01,
  Cloudflare token from sops, resolver 1.1.1.1), copies a changed
  certificate to the two paths above and restarts the app. Owner then
  turns on "Use Custom Certificate". Done when
  `openssl s_client -connect bluebubbles.int.fredsystems.org:1234`
  shows a Let's Encrypt certificate for that name. The certificate must
  be RSA: BlueBubbles parses `server.pem` with node-forge on every
  start, and on lego's default EC certificate the parse fails and it
  overwrites both files with a self-signed one.
- **17.3 Name (agent).** `bluebubbles` in corehub's `externalTlsHosts`,
  pointing at 192.168.31.42, which must be a DHCP reservation on the
  router. Done when the name resolves to it on the LAN and the tailnet.
- **17.4 Desktop clients (agent).** `features/desktop/bluebubbles`,
  enabled by default on the desktops. Done when the client on Daytona
  and maranello connects with the URL and password and sends a message.
  nixpkgs' 2.1.1 neither built (re-uploaded ffmpeg-kit archive) nor ran
  (literal `$out` in the wrapper's library path), so the client is
  2.1.6, vendored from NixOS/nixpkgs#590129 under
  `overlays/bluebubbles/` and tracked as
  `nixpkgs-590129-bluebubbles-2.1.6`. It builds with nixpkgs' Flutter
  3.47.4, not upstream's 3.47.8, whose security fix
  (GHSA-frr6-h895-5pxp) does not reach Linux hosts whose CA bundle has
  dropped emSign ECC Root CA - G3, as ours has.
- **17.5 Monitoring (agent).** A blackbox probe of the server URL,
  added only after its unauthenticated answer is verified (the probe
  file's rule), so certificate expiry and the server being down alert.
  Job `blackbox-https-internal-owncert`, primary so the certificate's
  expiry rules select it.
- **17.6 Restarts (owner; out of this plan since 2026-12-05, handled
  separately).** FileVault is on, so after any reboot the
  Mac waits at the disk-unlock screen and BlueBubbles stays down until
  someone types the password. Planned reboots use
  `sudo fdesetup authrestart`; an unplanned one (power cut) needs a
  person. Accepted, or FileVault off: owner's call.
