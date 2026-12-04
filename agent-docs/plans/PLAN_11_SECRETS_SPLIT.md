# Plan 11: Split secrets.yaml by who uses it

- **Status:** stub, written 2026-12-04 from an audit of every host's
  `config.sops.secrets`. Decompose at activation, once the open
  questions are answered.
- **Depends on:** nothing.

## Goal

Every host can decrypt only the secrets it uses, the owner's private
SSH and GPG keys stop being deployed to servers, and editing one host's
secret stops rebuilding the whole fleet.

## Background

### State on 2026-12-04

One file, `modules/secrets/secrets.yaml`, holds 89 values and is
encrypted for all 13 age keys (11 NixOS hosts, 2 Macs). The only
narrower rule is `zwave/nvm-*.bin`, for the four workstations.
`modules/secrets/sops.nix` sets `defaultSopsFile = ./secrets.yaml` for
every host.

### Private keys are on every server

`sops.nix` is enabled on every host and deploys these to
`~fred/.ssh` and `/run/secrets` on all of them:

- `fred-gpg`
- `ssh/id_rsa`, `ssh/id_ed25519`
- `ssh/yubi_github_private`, `ssh/yubi_github_private_two`

Nothing in the Nix config uses them on a server, and nothing reads
`fred-gpg` anywhere. This is a bigger exposure than the shared file,
and splitting the YAML does not fix it unless `sops.nix` is split too.

### Secrets shared wider than they are used

| Secret                                        | Used by                           |
| --------------------------------------------- | --------------------------------- |
| `ssh/*.pub`, `ssh/authorized_keys`, `github_pat` | every host                     |
| `github-token`                                | fredhub, Mac Studio               |
| `cloudflare_acme_token`                       | corehub, fredhub, nvrhub          |
| `tailscale/authkey`                           | adsbhub, corehub, fredvps, Daytona |
| `cameras/*`, Frigate/go2rtc/MQTT keys         | corehub, nvrhub                   |
| `openai_api`                                  | desktops, both Macs               |
| `docker/corehub/syncclipboard.env`            | corehub, desktops (client)        |

`profiles/adsb-hub.nix` also declares `github-token` with `mkDefault`,
so it lands on acarshub, hfdlhub1/2, vdlmhub, nvrhub and fredvps, where
nothing reads it.

Everything else is used by one server only, or by the desktops only:
the `docker/<host>/*` env files, `atticd_env`, `github_api`,
`monitoring/*`, `pushover/*`, `healthchecks.io/*`, the rest of
`home-assistant/*`, `email/*`, `wifi.env`, `attic/desktop_token`.

`github_dispatch_fredsystems` and `github_dispatch_sdr_enthusiasts`
were unused when the audit started. Since 2026-12-03 corehub's
github-ci-exporter scheduler uses them
(`modules/monitoring/master/github-ci-exporter.nix`), so they belong to
corehub.

Still declared by no host: `email/phone`, `email/natca/{address,server,
password}`, `email/icloud/{imap_server,smtp_server}`,
`email/gmail/password`. They look like reference copies read by hand.

### Every secret edit rebuilds every host

`secrets.yaml` is in every host's closure, so changing one adsbhub feeder
`.env` changes all 13 toplevels, and `scripts/impacted-hosts.sh`
rebuilds the fleet. Per-host files fix that as a side effect. They also
make sops-nix's `sopsFileHash` usable as a restart trigger, which
`modules/services/mk-container-secret.nix` currently rules out because
the hash covers the shared file.

## Decisions

These are proposed. The owner confirms them, or answers the open
questions, at activation.

- **Daytona and maranello decrypt every file.** Any other host decrypts
  a file only if it uses something in it. A secret shared between one
  server and the desktops goes in that server's file, since the desktops
  read everything anyway.
- **Key names do not change.** `/run/secrets/...` paths, `restartUnits`
  and `mkContainerSecret` triggers stay where they are.
- **Each host's `sops.defaultSopsFile` is its own file**
  (`hosts/<name>.yaml`; vdlmhub, which has none, uses `common.yaml`), so
  the ~60 per-host declarations in `configuration.nix` files need no
  `sopsFile`. Shared modules set `sopsFile` explicitly.
- **Private keys move to a workstation-only module.** `sops.nix` keeps
  the public keys, `authorized_keys` and `allowed_signers`; a new
  `workstation.nix`, imported only by the desktop and Darwin profiles,
  deploys `fred-gpg`, `ssh/id_*` and `ssh/yubi_github_private*`.

### Layout

```text
modules/secrets/
├── .sops.yaml
├── sops.nix               # common: pubkeys, authorized_keys, allowed_signers
├── workstation.nix        # new: private SSH keys and GPG
├── common.yaml            # all 13 hosts
├── workstation.yaml       # desktops and both Macs
├── desktops.yaml          # desktops only
├── shared/
│   ├── tailscale.yaml         # + adsbhub, corehub, fredvps
│   ├── acme-cloudflare.yaml   # + corehub, fredhub, nvrhub
│   ├── home-automation.yaml   # + corehub, nvrhub
│   └── github-runner.yaml     # + fredhub, macstudio
├── hosts/
│   ├── acarshub.yaml  adsbhub.yaml  corehub.yaml  fredhub.yaml
│   └── fredvps.yaml   hfdlhub1.yaml hfdlhub2.yaml nvrhub.yaml
└── zwave/nvm-*.bin        # unchanged
```

| File                      | Contents                                                                                     |
| ------------------------- | -------------------------------------------------------------------------------------------- |
| `common.yaml`             | `ssh/*.pub`, `ssh/authorized_keys`, `ssh/yubi_authorized_signing`, `github_pat`              |
| `workstation.yaml`        | `fred-gpg`, `ssh/id_rsa`, `ssh/id_ed25519`, `ssh/yubi_github_private*`, `openai_api`         |
| `desktops.yaml`           | `email/*`, `wifi.env`, `attic/desktop_token`, `fred-yubi*`                                   |
| `shared/tailscale`        | `tailscale/authkey`                                                                          |
| `shared/acme-cloudflare`  | `cloudflare_acme_token`                                                                      |
| `shared/home-automation`  | `cameras/*`, HA `frigate_password`, `go2rtc_rtsp_password`, `mqtt/{frigate,nvr-watchdog}`    |
| `shared/github-runner`    | `github-token`                                                                               |
| `hosts/corehub`           | `monitoring/*`, `pushover/*`, `healthchecks.io/*`, `github_pat_public_ro`, `github_dispatch_*`, `docker/corehub/*`, the rest of `home-assistant/*` |
| `hosts/fredhub`           | `atticd_env`                                                                                 |
| `hosts/fredvps`           | `docker/fredvps/*`, `github_api`                                                             |
| `hosts/<sdr host>`        | that host's `docker/*` env files                                                             |

### Who decrypts what afterwards

| Host                | Files                                                     |
| ------------------- | --------------------------------------------------------- |
| Daytona, maranello  | all                                                       |
| MacBook             | common, workstation                                       |
| Mac Studio          | common, workstation, github-runner                        |
| corehub             | common, tailscale, acme, home-automation, hosts/corehub   |
| nvrhub              | common, acme, home-automation, hosts/nvrhub               |
| fredhub             | common, acme, github-runner, hosts/fredhub                |
| fredvps             | common, tailscale, hosts/fredvps                          |
| adsbhub             | common, tailscale, hosts/adsbhub                          |
| acarshub, hfdlhub1/2 | common, hosts/self                                       |
| vdlmhub             | common only                                               |

## Guard rails

- **sops-nix does not catch a missing recipient at build time.** Its
  build-time validation checks that each key exists in its `sopsFile`,
  not that the host can decrypt the file. A secret placed in a file the
  host is not a recipient of fails at activation, on the host. The
  least-privilege check below is what catches it in CI.
- **Recipient check, generalised.** `scripts/check-sops-recipients.sh`
  hard-codes `secrets.yaml$`. It loops over every `creation_rule` and
  every file it matches instead.
- **Least-privilege check, new.** For each configuration, compare the
  set of files its `config.sops.secrets.*.sopsFile` reference against
  the files encrypted for its key. Fail if it needs a file it is not a
  recipient of, and fail if it is a recipient of a file it does not use
  (Daytona and maranello excepted), so recipients cannot creep back.
- **Pre-commit exclude.** `flake/dev/checks.nix` excludes
  `"secrets.yaml"` from the hooks. `common.yaml` and the rest would be
  reformatted by the YAML hooks, which breaks sops' MAC. The exclude
  becomes `^modules/secrets/.*\.yaml$`.
- **Plaintext never touches the repo.** The split is done on a desktop,
  decrypting into tmpfs and re-encrypting through the new creation
  rules.
- **Order.** The new files are deployed to every host before
  `secrets.yaml` is deleted. Removing it first loses the hosts' secrets
  on their next activation.

## Caveats

- **Splitting revokes nothing already exposed.** Every server key can
  still decrypt `secrets.yaml` from git history. Real isolation needs
  the values that matter rotated afterwards: the SSH and GPG private
  keys, email passwords, the OpenAI key, the GitHub PATs and dispatch
  tokens, the cloud and Home Assistant credentials, the Tailscale auth
  key and the Cloudflare token.
- **The split is irreversible in effect** once old values are rotated.
  Before that it is a revert.

## Open questions

1. **The Macs.** Treated here as a smaller "workstation" tier (common,
   workstation, and the runner token on the Mac Studio). Should they
   have full access like the desktops instead? And should the MacBook
   stay a recipient of the Z-Wave NVM backups?
2. **Private keys on servers.** Is anything done as fred from a server:
   `git push`, SSH out, signing? If not, `workstation.nix` removes them
   from all nine servers. The agent recommends this; it is the main win.
3. **Rotation.** Part of this plan (as its last phase) or a follow-up
   plan? The agent recommends a follow-up, so the split can merge and
   settle first.
4. **The unused `email/*` values.** Keep them in `desktops.yaml` as
   reference copies, or move them to a password manager and delete them?

## Outline

Decomposed at activation. Expected shape:

1. The two checks (generalised recipients, least-privilege), written
   first and passing against today's single file.
2. `workstation.nix` and the `sops.nix` split, still pointing at
   `secrets.yaml`; drop `github-token` from `profiles/adsb-hub.nix`.
3. Create the new files on a desktop through the new creation rules,
   wire `defaultSopsFile` and the explicit `sopsFile`s, change the
   pre-commit exclude. `scripts/impacted-hosts.sh --eval` on all hosts.
4. Deploy every host (the owner's go-ahead, as for any fleet-wide
   deploy), confirm `/run/secrets` on each.
5. Delete `secrets.yaml` and its creation rule; update
   `agent-docs/SOPS_AGE_KEY_ROTATION.md` and the comments in `sops.nix`
   and `mk-container-secret.nix`.
6. Rotation, per open question 3.
