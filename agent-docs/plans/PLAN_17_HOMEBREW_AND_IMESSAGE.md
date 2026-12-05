# Plan 17: Homebrew audit, then iMessage on Linux

- **Status:** in progress (part 1 activated 2026-12-05). Part 2 is
  decomposed once part 1 is merged. Completes ahead of Plans 11, 14 and
  15 by the owner's decision (14 is tabled, 11 and 15 not started).
- **Branch:** `docs/plan-16-complete` for part 1, alongside that day's
  Thunderbird and SSH fixes.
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
plus `mas` so `mas upgrade` still works. `gcc` stays in Homebrew. Mac
App Store apps are still only upgraded by `mas upgrade`.

### BlueBubbles

- **Server:** macOS only. It drives Messages.app through AppleScript
  and reads `chat.db`, so it needs a Mac that stays on, signed in to
  iMessage, with Full Disk Access. Default port 1234, REST plus
  WebSocket.
- **Private API (optional):** typing indicators, tapbacks, inline
  replies, edit and unsend. Needs SIP and library validation partly
  disabled on the server Mac. Without it: send and receive, read
  receipts, attachments. Reports in 2026 have edit broken on macOS 26.
- **Desktop client:** `pkgs.bluebubbles` 2.1.1 in nixpkgs, Linux only.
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
- **Part 2 (proposed):** the BlueBubbles server is published on the LAN
  and the tailnet only, no public tunnel.

## Open questions

1. **Server Mac.** The Mac Studio is the natural always-on host. Does it
   stay on and logged in, and is it signed in to the same Apple ID?
2. **Private API.** Accept disabling parts of SIP on the server Mac for
   tapbacks and typing, or live without them?
