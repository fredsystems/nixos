# Plan 17: Homebrew audit, then iMessage on Linux

- **Status:** stub, written 2026-12-05. Part 1 is next; part 2 is
  decomposed once part 1 is merged. Completes ahead of Plans 11, 14 and
  15 by the owner's decision (14 is tabled, 11 and 15 not started).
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

Not yet gathered (needs a shell on each Mac): `brew doctor`,
`brew list --installed-on-request`, `brew list --cask`, `brew outdated`,
`mas list`, and the warnings the owner sees.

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

Proposed, confirmed at activation:

- Part 1 sets `homebrew.onActivation.cleanup` so undeclared formulae
  and casks are removed (`uninstall` or `zap`), after the audit has put
  everything wanted into the list. Without it the audit decays.
- Anything available and working from nixpkgs moves out of Homebrew,
  with the reason recorded where it stays in Homebrew.
- Part 2 publishes the BlueBubbles server on the LAN and the tailnet
  only, no public tunnel.

## Open questions

1. **Per-Mac lists.** Should the two Macs keep one shared list, or does
   either need its own extras?
2. **Server Mac.** The Mac Studio is the natural always-on host. Does it
   stay on and logged in, and is it signed in to the same Apple ID?
3. **Private API.** Accept disabling parts of SIP on the server Mac for
   tapbacks and typing, or live without them?
4. **Agent access.** A shell on each Mac (an SSH key for the agent) to
   gather part 1's evidence, or the owner pastes the output?
