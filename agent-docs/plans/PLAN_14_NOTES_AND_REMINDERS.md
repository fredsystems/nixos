# Plan 14: Self-hosted notes and reminders

- **Status:** tabled (owner's decision, 2026-12-05) while he weighs
  the options; see "Tabled". Not complete, so the plans after it that
  complete do so ahead of it by that decision.
- **Depends on:** nothing.

## Tabled

Findings from 2026-12-05 that any reactivation starts from:

- **Reminders over CalDAV.** The desktop client would be Thunderbird's
  Tasks, declared through home-manager like the NATCA calendar in
  `features/desktop/thunderbird/default.nix`, so the server needs no
  web interface and Radicale becomes the lightest fit. iCloud's own
  CalDAV is no route: since iOS 13 the Reminders app keeps its lists
  outside it, and Thunderbird's old iCloud task lists were frozen
  copies (removed from both desktops on 2026-12-05).
- **What a non-iCloud list loses** in Apple's Reminders app, whatever
  the server: location alerts (arriving, leaving, getting in the car),
  subtasks, tags, flags, sections, custom smart lists, attachments,
  sharing with other iCloud users and "when messaging". Location alerts
  are the blocker. Splitting lists into "iCloud for location, the
  server for the rest" was rejected. Home Assistant (presence, plus its
  CalDAV integration exposing task lists) could cover arrival at known
  zones only.
- **Notes are not CalDAV.** VJOURNAL exists, but Thunderbird has no UI
  for it and Apple Notes does not speak it. Notes stay a separate
  choice, from the candidates below.

The Goal, Background and Recommendation below are the 2026-12-04 stub,
written before these findings, and are superseded where they differ:
their "web interface for the desktops" requirement, and the
Nextcloud-for-reminders recommendation that follows from it, are not
confirmed. Whether a desktop web interface is still wanted is the first
question at reactivation. It decides the reminders server: without one,
Radicale (Thunderbird as the desktop client); with one, Nextcloud Tasks
or Vikunja as below.

## Goal

Notes and reminders that work from the owner's iPhone and from his Linux
desktops without icloud.com: self-hosted on corehub, with a web
interface for the desktops and an iOS app for the phone.

## Background

Today both live in Apple Notes and Apple Reminders. From Linux they are
only reachable through icloud.com.

corehub already has what a new web service needs: nginx terminating
`*.int.fredsystems.org` with TLS (the `migratedVhosts` pattern Home
Assistant used), AdGuard rewrites, and Tailscale as subnet router, so
the phone reaches it away from home the same way it reaches Home
Assistant.

### iOS Reminders speaks CalDAV

iOS's own Reminders app syncs with any CalDAV server (Settings,
Calendar, Accounts, Add Account, Other, CalDAV). A list on that account
can be the default list, so "Hey Siri, remind me..." lands on the
self-hosted server. That makes a CalDAV server with a web interface
the natural shape for reminders, with Apple's app as the iOS client.

Over a third-party CalDAV account, these sync: title, notes, due date
and time, alerts, priority, completion, basic recurrence. These do
**not**, because they are Apple-only and not stored in CalDAV:
subtasks, location alerts, tags, flags, sections. Losing them is the
cost of the move.

### Candidates

Researched 2026-12-04; versions are corehub's nixpkgs. Re-check at
activation, since several of these move fast.

Notes:

| Candidate         | Web editor in the server      | iOS app                       | nixpkgs                            |
| ----------------- | ----------------------------- | ----------------------------- | ---------------------------------- |
| TriliumNext       | yes, the server is the app    | third party (Trinote), native | `services.trilium-server`, 0.107.0 |
| Nextcloud Notes   | yes, basic Markdown           | official, weak reviews        | `services.nextcloud`, 35.0.3       |
| Joplin Server     | no, web app hosted separately | official, mature              | package 3.7.1, no module           |
| Standard Notes    | no, web app hosted separately | official                      | none                               |
| Notesnook         | self-hosting is alpha         | official, custom server       | client only                        |
| Memos             | yes, short-form memos only    | none official                 | `services.memos`, 0.31.0           |

Reminders:

| Candidate         | Web UI                     | iOS client                         | nixpkgs                          |
| ----------------- | -------------------------- | ---------------------------------- | -------------------------------- |
| Nextcloud Tasks   | yes                        | Apple Reminders (CalDAV), solid    | `services.nextcloud`, 35.0.3     |
| Vikunja           | yes, lists, Kanban, Gantt  | own app; CalDAV labelled alpha     | `services.vikunja`, 2.8.0        |
| Radicale / Baïkal | no task UI                 | Apple Reminders (CalDAV)           | `services.radicale`, `baikal`    |

No candidate imports Apple Notes directly; an export from a Mac
(Notes' "Export as..." or a third-party exporter to Markdown/HTML) is
the route for any of them. Reminders move by sharing nothing: the
CalDAV list is new, and existing reminders are recreated or moved by
hand.

## Recommendation

- **Notes: TriliumNext.** The only candidate whose self-hosted server
  is the whole product, web editor included, with a native iOS client.
  Sync is not end-to-end encrypted; on the LAN and the tailnet, behind
  TLS, that is acceptable. Runner-up: Joplin Server, if end-to-end
  encryption matters more than having a web editor without extra work.
- **Reminders: Nextcloud, with only the Tasks app (and Calendar, which
  Tasks needs).** The iOS client is Apple's own Reminders app, with
  Siri, so CalDAV fidelity matters more than the web UI, and
  Nextcloud's CalDAV is the most proven. Runner-up: Vikunja, lighter
  and with the better web UI, but its CalDAV is self-described alpha
  with iOS sync bugs through 2026.
- **One stack instead:** Nextcloud for both (Notes and Tasks) is one
  login and one service, at the cost of the weakest notes editor of the
  three. Worth it only if Nextcloud's other apps (Files, Calendar,
  Contacts) are wanted too.

## Decisions

Proposed, confirmed at activation:

- On corehub, native NixOS modules, no containers, as Plan 06 did.
- Published on `*.int.fredsystems.org` through corehub's nginx only,
  reached remotely over Tailscale. Nothing exposed beyond the LAN and
  the tailnet.
- Secrets (admin passwords, database credentials) in sops, in
  corehub's file once Plan 11 has split it.
- Data directories added to what the NAS pulls from corehub, and a
  freshness alert in the style of Home Assistant's backups.
- Monitoring: a blackbox probe per vhost and a unit-down alert.

## Open questions

1. **Software.** TriliumNext plus Nextcloud (Tasks), Nextcloud for
   both, or TriliumNext plus Vikunja? A one-week trial of the reminders
   side against the iPhone (Siri, alerts, recurrence) is cheap and
   settles it.
2. **Contacts and calendar.** If Nextcloud is in, should it also take
   calendars and contacts off iCloud, or stay limited to tasks?
3. **Migration.** Move existing Apple Notes over, or start fresh and
   leave the old ones in iCloud?
4. **Notes on the Macs.** TriliumNext has a desktop app; is the web UI
   enough on the Macs too?
