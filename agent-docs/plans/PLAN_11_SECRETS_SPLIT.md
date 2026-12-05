# Plan 11: Split secrets.yaml by who uses it

- **Status:** in progress (activated 2026-12-05). Written as a stub on
  2026-12-04 from an audit of every host's `config.sops.secrets`; the
  audit was re-run against the code at activation (see "Corrections at
  activation").
- **Branch:** `feat/plan-11-secrets-split`, one PR, alongside Plan 17's
  status and the fredvps discord-bot disable.
- **Depends on:** nothing. Plans 01-10 are complete, so this plan may
  merge as soon as it is done.

## Goal

Every host can decrypt only the secrets it uses, the owner's private
SSH and GPG keys stop being deployed to servers, and editing one host's
secret stops rebuilding the whole fleet.

## Background

### State on 2026-12-05

One file, `modules/secrets/secrets.yaml`, holds 88 values and is
encrypted for all 13 age keys (11 NixOS hosts, 2 Macs). The only
narrower rule is `zwave/nvm-*.bin`, for the four workstations.
`modules/secrets/sops.nix` sets `defaultSopsFile = ./secrets.yaml` for
every host, and no declaration anywhere sets `sopsFile`.

### Private keys are on every server

`sops.nix` is enabled on every host and deploys these to
`~fred/.ssh` and `/run/secrets` on all of them:

- `fred-gpg`
- `ssh/id_rsa`, `ssh/id_ed25519`
- `ssh/yubi_github_private`, `ssh/yubi_github_private_two`

Nothing in the Nix config uses them on a server, and nothing reads
`fred-gpg` anywhere. The two `yubi_github_private*` values are
hardware-key handles and cannot work without the YubiKey anyway. This
is a bigger exposure than the shared file, and splitting the YAML does
not fix it unless `sops.nix` is split too.

### Who uses what

From `config.sops.secrets` of every configuration, 2026-12-05:

| Secret                                         | Used by                                |
| ---------------------------------------------- | -------------------------------------- |
| `ssh/*` (public), `ssh/authorized_keys`        | every host                             |
| `github_pat`                                   | every Linux host (`system-linux.nix`)  |
| `fred-gpg`, `ssh/id_*`, `ssh/yubi_*_private*`  | every host today; workstations after   |
| `openai_api`                                   | desktops, both Macs (`features/desktop/zed`) |
| `github-token`                                 | fredhub, Mac Studio (see below)        |
| `cloudflare_acme_token`                        | corehub, fredhub, nvrhub, Mac Studio   |
| `tailscale/authkey`                            | adsbhub, corehub, fredvps, Daytona     |
| `cameras/*`, Frigate/go2rtc/MQTT keys          | corehub, nvrhub                        |
| `docker/corehub/syncclipboard.env`             | corehub, desktops (client)             |

`profiles/adsb-hub.nix` declares `github-token` with `mkDefault`, so it
lands on acarshub, hfdlhub1/2, vdlmhub, nvrhub and fredvps, where
nothing reads it. It is also how fredhub gets it: fredhub uses it but
does not declare it.

Everything else is used by one server only, or by the desktops only:
the `docker/<host>/*` env files, `atticd_env`, `github_api`,
`monitoring/*`, `pushover/*`, `healthchecks.io/*`,
`github_pat_public_ro`, `github_dispatch_*`, the rest of
`home-assistant/*`, the used `email/*` values, `wifi.env`,
`attic/desktop_token`, `fred-yubi*`.

Declared by no host: `email/phone`, `email/natca/{address,server,
password}`, `email/icloud/{imap_server,smtp_server}`,
`email/gmail/password`.

### Every secret edit rebuilds every host

`secrets.yaml` is in every host's closure, so changing one adsbhub feeder
`.env` changes all 13 toplevels, and `scripts/impacted-hosts.sh`
rebuilds the fleet. Per-host files fix that as a side effect. They also
make sops-nix's `sopsFileHash` usable as a restart trigger, which
`modules/services/mk-container-secret.nix` currently rules out because
the hash covers the shared file. Switching to it is not part of this
plan.

## Decisions

Confirmed by the owner at activation (2026-12-05):

- **Daytona and maranello decrypt every file.** Any other host decrypts
  a file only if it uses something in it. A secret shared between one
  server and the desktops goes in that server's file, since the desktops
  read everything anyway.
- **The Macs are a smaller workstation tier**: common and workstation,
  plus `shared/github-runner` and `shared/acme-cloudflare` on the Mac
  Studio.
- **The MacBook stops being a recipient of the Z-Wave NVM backups.**
  They stay encrypted for Daytona, maranello and the Mac Studio.
- **Private keys come off the servers.** Nothing is done as fred from a
  server that needs them. A new `workstation.nix`, imported only by the
  desktop and Darwin profiles, deploys `fred-gpg`, `ssh/id_*` and
  `ssh/yubi_github_private*`; `sops.nix` keeps the public keys,
  `authorized_keys` and `allowed_signers`.
- **Rotation is a follow-up plan**, written once this one has merged and
  settled. See "Caveats".
- **The seven unused `email/*` values are deleted**, not carried into any
  new file. The owner keeps them in a password manager.
- **Key names do not change.** `/run/secrets/...` paths, `restartUnits`
  and `mkContainerSecret` triggers stay where they are.

Made at activation by the orchestrator:

- **`defaultSopsFile`, by tier.** `sops.nix` sets
  `lib.mkDefault ./common.yaml`. Each server with a host file sets its
  own (`hosts/<name>.yaml`) in its `configuration.nix`;
  `profiles/desktop.nix` sets `desktops.yaml`; `profiles/darwin.nix`
  sets `workstation.yaml`. vdlmhub and nvrhub keep `common.yaml`. So the
  per-host declarations in `configuration.nix` files need no `sopsFile`.
- **`sopsFile` is explicit only where a declaration can land on more
  than one tier**: `sops.nix`, `workstation.nix`, `system-linux.nix`,
  the tailscale module, the zed and clipboard features, and every
  declaration of a `shared/*` secret. Modules that only ever run on one
  host (`modules/monitoring/master/*`, `modules/services/attic/
  attic_server.nix`) rely on that host's default, so moving the role to
  another host moves the secret with it.
- **`.sops.yaml` anchors are renamed to the configuration names**
  (`&Daytona`, `&Freds-Mac-Studio`, `&Freds-MacBook-Pro`, the rest
  unchanged). The least-privilege check then maps a configuration to its
  key with no second table to drift.
- **The new files, the wiring and the deletion of `secrets.yaml` land in
  one commit.** See "Corrections at activation", item 5.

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
│   ├── acme-cloudflare.yaml   # + corehub, fredhub, nvrhub, Mac Studio
│   ├── home-automation.yaml   # + corehub, nvrhub
│   └── github-runner.yaml     # + fredhub, Mac Studio
├── hosts/
│   ├── acarshub.yaml  adsbhub.yaml  corehub.yaml  fredhub.yaml
│   └── fredvps.yaml   hfdlhub1.yaml hfdlhub2.yaml
└── zwave/nvm-*.bin        # Daytona, maranello, Mac Studio
```

### Key to file

Exact. 81 values move, 7 are dropped, 88 in total.

| File                          | Keys                                                                                                                                                                                                                              |
| ----------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `common.yaml`                 | `ssh/authorized_keys`, `ssh/id_ed25519.pub`, `ssh/id_rsa.pub`, `ssh/yubi_github_pub`, `ssh/yubi_github_pub_two`, `ssh/yubi_authorized_signing`, `github_pat`                                                                      |
| `workstation.yaml`            | `fred-gpg`, `ssh/id_ed25519`, `ssh/id_rsa`, `ssh/yubi_github_private`, `ssh/yubi_github_private_two`, `openai_api`                                                                                                                |
| `desktops.yaml`               | `attic/desktop_token`, `email/icloud/{address,caldav_server,password,signature}`, `email/natca/signature`, `fred-yubi`, `fred-yubi-maranello`, `wifi.env`                                                                         |
| `shared/tailscale.yaml`       | `tailscale/authkey`                                                                                                                                                                                                               |
| `shared/acme-cloudflare.yaml` | `cloudflare_acme_token`                                                                                                                                                                                                           |
| `shared/home-automation.yaml` | `cameras/{username,password}`, `home-assistant/{frigate_password,go2rtc_rtsp_password}`, `home-assistant/mqtt/{frigate,nvr-watchdog}`                                                                                             |
| `shared/github-runner.yaml`   | `github-token`                                                                                                                                                                                                                    |
| `hosts/acarshub.yaml`         | `docker/acarshub.env`                                                                                                                                                                                                             |
| `hosts/adsbhub.yaml`          | `docker/adsbhub/*` (16 env files)                                                                                                                                                                                                 |
| `hosts/corehub.yaml`          | `docker/corehub/{dozzle-agent,dozzle,syncclipboard}.env`, `monitoring/*`, `pushover/*`, `healthchecks.io/endpoint`, `github_pat_public_ro`, `github_dispatch_{fredsystems,sdr_enthusiasts}`, the other 11 `home-assistant/*` keys |
| `hosts/fredhub.yaml`          | `atticd_env`                                                                                                                                                                                                                      |
| `hosts/fredvps.yaml`          | `docker/fredvps/{acars_router,acarshub,fredsite,tar1090}.env`, `github_api`                                                                                                                                                       |
| `hosts/hfdlhub1.yaml`         | `docker/hfdlhub1/dumphfdl{1,2,3}.env`                                                                                                                                                                                             |
| `hosts/hfdlhub2.yaml`         | `docker/hfdlhub2.env`                                                                                                                                                                                                             |
| dropped                       | `email/phone`, `email/gmail/password`, `email/icloud/{imap_server,smtp_server}`, `email/natca/{address,server,password}`                                                                                                           |

### Who decrypts what afterwards

| Host                 | Files                                                             |
| -------------------- | ----------------------------------------------------------------- |
| Daytona, maranello   | all                                                               |
| MacBook              | common, workstation                                               |
| Mac Studio           | common, workstation, acme-cloudflare, github-runner, zwave        |
| corehub              | common, tailscale, acme-cloudflare, home-automation, hosts/corehub |
| nvrhub               | common, acme-cloudflare, home-automation                          |
| fredhub              | common, acme-cloudflare, github-runner, hosts/fredhub             |
| fredvps              | common, tailscale, hosts/fredvps                                  |
| adsbhub              | common, tailscale, hosts/adsbhub                                  |
| acarshub, hfdlhub1/2 | common, hosts/self                                                |
| vdlmhub              | common only                                                       |

The Macs are recipients of `common.yaml` but do not use `github_pat`,
which is Linux-only. Accepted: the check works per file, and a
Mac-specific copy of the common file would buy little.

## Corrections at activation

The stub was checked against the code on 2026-12-05. It was wrong or
silent on these:

1. **nvrhub has no host-only secret.** Everything it uses is shared, so
   there is no `hosts/nvrhub.yaml`; it keeps `common.yaml` as default.
2. **The Mac Studio uses `cloudflare_acme_token`** since Plan 17
   (`hosts/darwin/Freds-Mac-Studio/bluebubbles.nix`), so it is a
   recipient of `shared/acme-cloudflare.yaml`.
3. **fredhub gets `github-token` only through `profiles/adsb-hub.nix`.**
   Dropping the profile's declaration needs a declaration on fredhub.
4. **The pre-commit exclude must not hide `.sops.yaml`.** The stub's
   `^modules/secrets/.*\.yaml$` matches it. The exclude is
   `^modules/secrets/(hosts/|shared/)?[^./][^/]*\.yaml$`.
5. **`secrets.yaml` cannot outlive the wiring by a commit.** Once no
   configuration references it, every host is a recipient of a file it
   does not use and the least-privilege check fails, so the stub's
   "deploy, then delete" order cannot leave the tree green. It is also
   not needed: a host decrypts only the files in its own closure, and
   git keeps `secrets.yaml` for a revert. So the new files, the wiring
   and the deletion are one commit, and the deploy follows it.
6. **The least-privilege check cannot be a pre-commit hook.** The dev
   shell is built from the pre-commit check, so a hook that evaluates
   all 13 configurations would make `nix develop` do it too. It is a
   flake check built by name in `lint.yaml`; its script's tests are the
   hook.

## Guard rails

- **sops-nix does not catch a missing recipient at build time.** Its
  build-time validation checks that each key exists in its `sopsFile`,
  not that the host can decrypt the file. A secret placed in a file the
  host is not a recipient of fails at activation, on the host. The
  least-privilege check is what catches it in CI.
- **Plaintext never touches the repo.** The split is done on maranello,
  decrypting into `/dev/shm` and encrypting with
  `sops encrypt --filename-override`, so each file goes through its own
  creation rule. No value is ever printed.
- **sops-nix may leave dangling `path` symlinks.** The private keys in
  `~fred/.ssh` on servers are symlinks into `/run/secrets`. After the
  deploy the targets are gone; 11.7 checks for and removes what is left.

## Subtasks

Strictly sequential: 11.1-11.3 each edit `flake/dev/checks.nix` or the
same profiles, and 11.4-11.5 depend on all three. 11.1-11.3 and 11.6 are
IMPLEMENTATION sub-agent tasks, each reviewed before the next starts.
11.4 and 11.5 are done by the orchestrator, because 11.4 handles
plaintext. 11.7 needs the owner's go-ahead, as any fleet-wide deploy
does.

### 11.1 -- Generalise the recipient check

Scope: `modules/secrets/.sops.yaml` (anchor names only),
`scripts/check-sops-recipients.sh`,
`scripts/tests/check-sops-recipients-test.sh` (new),
`scripts/tests/fixtures/sops-recipients/` (new), `flake/dev/checks.nix`.

What:

- Rename the anchors to configuration names: `&Daytona`,
  `&Freds-MacBook-Pro`, `&Freds-Mac-Studio`; the other ten are already
  their configuration's name. Update the aliases to match. No key
  changes.
- `check-sops-recipients.sh` takes an optional root directory (default
  the repo root) and checks, for `modules/secrets/` under it:
  1. every anchor is used by at least one creation rule;
  2. every rule references only declared anchors;
  3. every file under `modules/secrets/` other than `.sops.yaml` and
     `*.nix` is matched by a rule. The rule is the **first** whose
     `path_regex` matches the path relative to `modules/secrets/`, as
     sops does;
  4. each such file's embedded recipients (`sops.age[].recipient`; YAML
     for `*.yaml`, JSON for anything else) equal its rule's keys, with
     the existing four messages generalised to name the file;
  5. every rule matches at least one file.
- Hermetic tests in the style of `scripts/tests/check-owned-nixpkgs-test.sh`:
  one fixture directory per case, holding a `.sops.yaml` and files with
  only sops metadata (no real ciphertext). Cases: all consistent;
  unused anchor; rule with an unknown alias; unmatched file; missing and
  extra embedded recipient; first-match wins over a later rule; rule with
  no file; a binary (JSON) file. Also run against the real tree.
- In `checks.nix`: the `sops-recipients` hook's `files` becomes
  `^modules/secrets/`, its name drops `/ secrets.yaml`; add a
  `sops-recipients-tests` hook running the test script, fired by the
  script, the test or the fixtures. Update the comment above
  `sopsRecipientsCheck`.

Verification: `bash scripts/check-sops-recipients.sh`,
`bash scripts/tests/check-sops-recipients-test.sh`,
`nix build .#checks.x86_64-linux.sops-recipients`, pre-commit on commit.

Prohibitions: no change to any key or recipient set; do not decrypt
anything.

### 11.2 -- Least-privilege check

Scope: `scripts/check-sops-least-privilege.sh` (new),
`scripts/tests/check-sops-least-privilege-test.sh` (new),
`scripts/tests/fixtures/sops-least-privilege/` (new),
`flake/dev/checks.nix`, `.github/workflows/lint.yaml`.

What:

- The script takes a root directory and a usage JSON:
  `{"fullAccess": ["Daytona", "maranello"], "configs": {"<name>":
  ["modules/secrets/...", ...]}}`. Deployable files are the `*.yaml`
  files under `modules/secrets/` other than `.sops.yaml`. Recipients
  come from each file's embedded metadata, mapped to names through the
  `.sops.yaml` anchors. It fails when:
  1. a configuration uses a file it is not a recipient of;
  2. a configuration outside `fullAccess` is a recipient of a
     deployable file it does not use;
  3. a `fullAccess` configuration is not a recipient of every
     deployable file;
  4. a configuration has no anchor, or an anchor has no configuration;
  5. a used file does not exist or is outside `modules/secrets/`.
- Flake check `sops-least-privilege` in `checks.nix`. The usage JSON is
  built at evaluation from `self.nixosConfigurations //
  self.darwinConfigurations`: per configuration, the unique
  `toString secret.sopsFile` of every `config.sops.secrets` entry with
  the `"${self}/"` prefix removed (a path that keeps the prefix fails
  rule 5). `fullAccess` is written in the check. Run with
  `cd ${self}`, as `sops-recipients` is.
- Add `.#checks.x86_64-linux.sops-least-privilege` to the list of
  checks `lint.yaml` builds, so the "every flake check runs in CI" hook
  passes.
- Hermetic tests as in 11.1, one fixture per rule above plus a passing
  case; hook `sops-least-privilege-tests`.

Verification: the test script;
`nix build .#checks.x86_64-linux.sops-least-privilege` passes against
today's single file (every configuration uses `secrets.yaml` and is a
recipient of it).

Prohibitions: not a pre-commit hook itself (correction 6); no change to
any secret, recipient or module.

### 11.3 -- `workstation.nix`, and `github-token` off the SDR hosts

Scope: `modules/secrets/sops.nix`, `modules/secrets/workstation.nix`
(new), `profiles/desktop.nix`, `profiles/darwin.nix`,
`profiles/adsb-hub.nix`, `hosts/linux/fredhub/configuration.nix`.

What:

- Move `fred-gpg`, `ssh/id_ed25519`, `ssh/id_rsa`,
  `ssh/yubi_github_private` and `ssh/yubi_github_private_two`, with
  their paths, owners and modes unchanged, from `sops.nix` to
  `workstation.nix`, under
  `lib.mkIf config.sops_secrets.enable_secrets.enable`. It computes
  `homeDir` as `sops.nix` does.
- Import it from `profiles/desktop.nix` and `profiles/darwin.nix`.
- Delete `sops.secrets."github-token"` from `profiles/adsb-hub.nix`;
  declare `sops.secrets."github-token" = { };` in fredhub's
  `configuration.nix`.
- Still `secrets.yaml` for everything.

Verification: each configuration's `attrNames config.sops.secrets`
afterwards equals today's minus the five private keys on the nine
servers, minus `github-token` on acarshub, fredvps, hfdlhub1/2, nvrhub
and vdlmhub; unchanged on desktops and Macs.
`scripts/impacted-hosts.sh --os linux origin/main --eval` and
`--os darwin`; `nix build .#checks.x86_64-linux.sops-least-privilege`.

### 11.4 -- Create the new files (orchestrator, on maranello)

Scope: `modules/secrets/.sops.yaml`, the new files in "Layout",
`modules/secrets/zwave/nvm-*.bin`.

What:

- Add one creation rule per new file, `path_regex` anchored at the end
  and including the directory (`hosts/corehub\.yaml$`), with the
  recipients in "Who decrypts what afterwards". Drop the MacBook from
  the zwave rule and `sops updatekeys` the `.bin`.
- Decrypt `secrets.yaml` into a `0700` directory under `/dev/shm`;
  select each file's keys per "Key to file" with `yq`; encrypt each with
  `sops encrypt --filename-override modules/secrets/<file>`.
- Check, without printing values: the union of the new files' keys is
  the old key set minus the seven dropped; every value hashes equal to
  the old one; no key is in two files. Then remove the `/dev/shm`
  directory.

Not committed alone (correction 5); 11.5 completes the commit.

### 11.5 -- Wire the files and delete `secrets.yaml` (orchestrator)

Scope: `modules/secrets/{sops,workstation}.nix`,
`modules/secrets/.sops.yaml`, `modules/secrets/secrets.yaml` (deleted),
`modules/base/system-linux.nix`, `modules/services/tailscale/default.nix`,
`features/desktop/{zed,clipboard}`, `profiles/{desktop,darwin}.nix`,
the seven servers' `configuration.nix`,
`hosts/linux/corehub/{acme.nix,home-automation/{home-assistant,mosquitto,reolink}.nix}`,
`hosts/linux/nvrhub/{nginx,frigate,frigate-users,go2rtc,house-mode}.nix`,
`hosts/linux/fredhub/{nginx,configuration}.nix`,
`hosts/darwin/Freds-Mac-Studio/{configuration,bluebubbles}.nix`,
`flake/dev/checks.nix`.

What: `defaultSopsFile` and the explicit `sopsFile`s per "Decisions";
delete `secrets.yaml` and its creation rule; change the pre-commit
exclude per correction 4. Committed together with 11.4.

Verification: `sops-recipients` and `sops-least-privilege` pass;
`scripts/impacted-hosts.sh --eval` for both OSes (expect every host);
`attrNames config.sops.secrets` per configuration equals 11.3's result;
CI builds every host, which runs sops-nix's key-exists validation.

### 11.6 -- Documentation and comments

Scope: `agent-docs/SOPS_AGE_KEY_ROTATION.md`,
`agent-docs/ATTIC_OPERATIONS.md`,
`agent-docs/GRAFANA_SECRET_KEY_ROTATION.md`, `BACKUP-DESIGN.md`
(the key-material table), the runbook comment at the end of
`modules/secrets/sops.nix`, `modules/services/mk-container-secret.nix`,
`modules/services/adsb-docker-units.nix`,
`modules/services/tailscale/default.nix`,
`hosts/linux/nvrhub/nginx.nix`, `.coderabbit.yaml`, and the tailscale
alert's description in
`modules/monitoring/master/alert-rules/system-alerts.yaml` with its
test.

What: every reference to `secrets.yaml` names the file that now holds
the value. The rotation runbook covers adding a recipient to the right
rules, the per-file `updatekeys`, and the per-host decrypt check
against that host's own files. `.coderabbit.yaml` describes the split.
`AUDIT-2026-08-04.md` is a dated record and is not edited.

Verification: pre-commit (markdownlint, promtool tests) and the 11.5
checks.

### 11.7 -- Deploy and confirm (owner's go-ahead)

From the branch once CI is green. Every server through Colmena, both
desktops, both Macs. On each host, `/run/secrets` holds exactly its
configuration's `sops.secrets` names, and on the servers `~fred/.ssh`
holds no private key and no dangling symlink (remove any, with the
owner's approval). Then merge, and mark this plan complete in the
merge-recording commit.

## Caveats

- **Splitting revokes nothing already exposed.** Every server key can
  still decrypt `secrets.yaml` from git history, and the MacBook the
  NVM backups. Real isolation needs the values that matter rotated
  afterwards: the SSH and GPG private keys, email passwords, the OpenAI
  key, the GitHub PATs and dispatch tokens, the cloud and Home
  Assistant credentials, the Tailscale auth key and the Cloudflare
  token. That is the follow-up plan.
- **The split is irreversible in effect** once old values are rotated.
  Before that it is a revert.
