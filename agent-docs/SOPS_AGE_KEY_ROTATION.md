# sops age-key rotation

Runbook for adding, removing, and verifying age recipients for the
sops files under `modules/secrets/`. The age keys gate every other
secret in the fleet, so getting recipient changes wrong is worse than
getting most other rotations wrong: a mistake here can either silently
lock a host out of its own secrets at deploy time, or leave a removed
recipient able to decrypt long after you believe they cannot.

## Read this first

Secrets are split into **one file per concern**
(`agent-docs/plans/PLAN_11_SECRETS_SPLIT.md`): `identity/ssh-public.yaml`,
`network/tailscale.yaml`, `sdr/adsbhub.yaml`, and so on. Each file is
encrypted for the hosts that use something in it, plus Daytona and
maranello, which are recipients of every file because secrets are edited
there and `sops` can only edit a file the machine can decrypt.

`modules/secrets/.sops.yaml` declares one age key per machine under
`keys:`, each anchor **named after its configuration** (`&corehub`,
`&Daytona`, `&Freds-Mac-Studio`), and one `creation_rules` entry per
file listing its recipients. Recipients are per file, not per secret:
every recipient of a file can decrypt everything in it.

The `zwave/nvm-*.bin` rule covers raw Z-Wave controller NVM backups,
restore material that no host deploys, encrypted for Daytona, maranello
and the Mac Studio. Re-encrypting one needs
`--input-type binary --output-type binary`.

**Two checks keep this honest, and nothing used to:**

- `scripts/check-sops-recipients.sh` (flake check `sops-recipients`,
  also a pre-commit hook): every key under `keys:` is used by a rule,
  every file under `modules/secrets/` is matched by a rule, every rule
  matches a file, and each file's embedded recipients (its own
  unencrypted `sops.age[].recipient` metadata) equal its rule's list. The
  last part is what catches `.sops.yaml` being edited without
  `sops updatekeys`.
- `scripts/check-sops-least-privilege.sh` (flake check
  `sops-least-privilege`, run in `lint.yaml`): every configuration is a
  recipient of each file its `sops.secrets` use, and of no other file
  (Daytona and maranello excepted, the other way round: they must be on
  all of them). This is what catches a secret moved to a file its host
  cannot decrypt. sops-nix does not: it checks that a key exists in its
  `sopsFile`, not that the host can decrypt the file, so that mistake
  otherwise fails at activation, on the host.

Neither needs a decryption key, so both run anywhere, including CI.

**`sops updatekeys` and `sops rotate` do different things, and only one
of them actually revokes access.** This is the reason removing a
recipient needs its own procedure instead of being the reverse of
adding one:

- `sops updatekeys` reconciles *who holds a wrapped copy of the current
  data encryption key (DEK)*, against `creation_rules`. It adds a
  wrapped DEK for a new recipient and drops the wrapped DEK entry for a
  removed one. **It does not change the DEK itself.** Every value in
  the file is still encrypted with the same DEK it was encrypted with
  before.
- `sops rotate` generates a **brand-new** DEK and re-encrypts every
  value in the file with it, then wraps that new DEK for whoever is
  currently a recipient.

The distinction matters for revocation: a host that had legitimate
decrypt access could have extracted the plaintext DEK before being
removed (not just its own wrapped copy of it). Running `updatekeys`
alone drops that host's entry from the file, but the surviving
ciphertext is still encrypted with the same DEK that host already
extracted -- so if it retained an old copy of the file, or the actual
DEK value, `updatekeys` alone has not revoked anything. Only `sops
rotate`, run *after* the recipient is removed from `.sops.yaml`, puts
the remaining secrets behind a DEK that host was never given. Git
history is the other half: every old version of a file stays
decryptable by whoever could decrypt it then, so a value a removed host
could read is only safe once the value itself is changed.

**Editing `.sops.yaml` is destructive to itself if done in two steps.**
The `creation_rules` age lists reference `keys:` anchors by YAML alias
(`*name`). If you remove an anchor from `keys:` without also removing
every alias of it, the file no longer parses -- every `sops` invocation
fails immediately, for every recipient, not just the one you touched.
Add or remove the anchor and all its aliases in the same edit.

## Procedure A: add a new recipient (new host)

1. Generate an age keypair on the new host, if `add_new_system_sop.sh`
   has not already been run there:

   ```sh
   nix shell nixpkgs#age -c age-keygen -o ~/.config/sops/age/keys.txt
   ```

   The command prints the public key (`age1...`) — copy it.

2. On maranello or Daytona, add the new host as an anchor under `keys:`,
   named exactly as its `nixosConfigurations` / `darwinConfigurations`
   attribute, and add its alias to the rule of every file it will use:
   `identity/ssh-public.yaml` always, `nix/github-pat.yaml` on Linux,
   then one per concern (`network/tailscale.yaml` if it joins the
   tailnet, its own `sdr/<host>.yaml`, ...). If the host has secrets of
   its own, add a rule and create the file through it:

   ```sh
   cd ~/GitHub/nixos/modules/secrets
   "$EDITOR" .sops.yaml
   sops sdr/newhost.yaml        # creates it with the new rule's recipients
   ```

3. Re-encrypt every existing file whose rule changed. sops shows a diff
   of who is being added/removed and asks for confirmation; `-y` skips
   the prompt:

   ```sh
   sops updatekeys identity/ssh-public.yaml
   sops updatekeys nix/github-pat.yaml
   # ... one per file whose rule now lists the new host
   ```

4. Give each of the host's `sops.secrets` declarations its `sopsFile`.
   There is no `defaultSopsFile`; a declaration without one fails at
   evaluation.

5. Verify, from the repo root:

   ```sh
   bash scripts/check-sops-recipients.sh
   nix build .#checks.x86_64-linux.sops-least-privilege
   ```

6. Commit `.sops.yaml` and every file it re-encrypted together — a
   commit touching only one side is exactly the drift the first check
   exists to catch.

7. Deploy the new host and confirm it actually decrypted (the checks in
   step 5 prove sops *intends* the host to be able to decrypt; they do
   not prove the host's own key file matches). Every host gets
   `ssh/authorized_keys` from `identity/ssh-public.yaml`:

   - **Linux**:

     ```sh
     ssh <newhost> 'test -s /run/secrets/ssh/authorized_keys && echo OK'
     ```

   - **Darwin**: decrypt directly on the host to prove its key file
     works:

     ```sh
     ssh <newdarwinhost> \
       'sops -d ~/GitHub/nixos/modules/secrets/identity/ssh-public.yaml >/dev/null && echo OK'
     ```

## Procedure B: remove a compromised recipient

Use when a host's age private key is suspected leaked. This is the
crisis response — the one to reach for, not the add-in-reverse.

Everything in every file the host was a recipient of must be treated as
already seen by whoever has the compromised key — and, through git
history, everything it was ever a recipient of. Before the split
(December 2026) every host could decrypt every secret. This procedure
stops *future* exposure; it does not undo the past one. Any secret whose
value may have been read must itself be rotated — see
`GRAFANA_SECRET_KEY_ROTATION.md` and `ATTIC_OPERATIONS.md`'s Procedure B
for the two that have their own runbooks; anything else needs the same
treatment case by case.

1. List the files the host can decrypt, from their metadata:

   ```sh
   cd ~/GitHub/nixos/modules/secrets
   key=$(yq '.keys[] | select(anchor == "<host>")' .sops.yaml)
   grep -rl "$key" --include='*.yaml' --include='*.bin' . | grep -v '^./.sops.yaml$'
   ```

2. Remove the host's anchor from `keys:` **and** every alias of it, in
   the same edit (see "Read this first" — leaving these out of sync
   breaks the file for everyone). If the host had files of its own and
   is being decommissioned, delete those files and their rules too.

3. For each file from step 1 that still exists, drop the host's wrapped
   DEK, then **rotate the DEK itself.** The rotate is the step that
   actually revokes access:

   ```sh
   sops updatekeys -y <file>
   sops rotate --in-place <file>
   ```

4. Verify the files are wrapped for exactly the remaining recipients,
   and that every configuration still decrypts what it uses:

   ```sh
   cd ~/GitHub/nixos
   bash scripts/check-sops-recipients.sh
   nix build .#checks.x86_64-linux.sops-least-privilege
   ```

   If the host is still a configuration, `sops-least-privilege` fails
   here on its missing anchor, as it should: re-key it (Procedure A
   with a fresh keypair) or remove the configuration.

5. Commit `.sops.yaml` and the re-encrypted files together.

6. Redeploy every remaining host that is a recipient of a rotated file.
   A rotated file changes ciphertext only, so its consumers re-decrypt
   it on their next activation:

   ```sh
   colmena apply --on <hosts>                       # servers
   sudo nixos-rebuild switch --flake .#maranello    # desktops, locally
   sudo nixos-rebuild switch --flake .#Daytona
   darwin-rebuild switch --flake .#Freds-MacBook-Pro   # Darwin, locally
   darwin-rebuild switch --flake .#Freds-Mac-Studio
   ```

7. If the compromised host is being decommissioned rather than
   re-keyed, that is a separate exercise (remove it from
   `flake/hosts/servers.nix`, the colmena topology, monitoring targets,
   etc.) — out of scope here.

If you need to re-admit the same physical host later, treat it as a
brand-new host: generate a fresh age keypair (Procedure A, step 1) and
add it back. Never re-add the compromised public key.

## Verifying every current recipient can still decrypt

The automated checks only prove the *metadata* is consistent — that
sops *intends* exactly the current recipients to decrypt exactly the
files they use. They cannot prove a given host's key file on disk still
matches, so both steps below are required after any recipient change.

1. Run both checks:

   ```sh
   bash scripts/check-sops-recipients.sh
   nix build .#checks.x86_64-linux.sops-least-privilege
   ```

   A non-zero exit means stop here — do not redeploy the fleet with
   files that do not match `.sops.yaml`.

2. Confirm actual decryption on every host, against the files **that
   host** is a recipient of, from the deployed commit. Hosts are no
   longer recipients of every file, so `sops -d` of a file a server does
   not use is expected to fail. On NixOS the simplest proof is the
   activation itself: sops-nix decrypts every secret the host uses into
   `/run/secrets` and fails the activation if it cannot, so a clean
   deploy followed by this is the check. `REV` is the commit that was
   deployed -- the branch head while a change is unmerged, not
   `origin/main`, which may not have the files yet:

   ```sh
   REV=<deployed commit>
   host=<host>
   names=$(nix eval --raw "github:fredsystems/nixos/$REV#nixosConfigurations.$host.config.sops.secrets" \
     --apply 's: toString (builtins.attrNames s)') || { echo "eval failed"; exit 1; }
   fail=0
   for s in $names; do
     ssh "$host" "sudo test -s /run/secrets/$s" || { echo "missing: $s"; fail=1; }
   done
   [ "$fail" -eq 0 ] && echo "$host OK" || { echo "$host FAILED"; exit 1; }
   ```

   To test a key without
   deploying, decrypt a file the host is a recipient of on the host
   itself, at that same revision, with the identity set explicitly so
   `sops` cannot fall back to another key:

   ```sh
   ssh fred@<host> "
     cd ~/GitHub/nixos && git fetch -q && git checkout -q $REV &&
     SOPS_AGE_KEY_FILE=/home/fred/.config/sops/age/keys.txt \
       sops -d modules/secrets/identity/ssh-public.yaml >/dev/null" &&
     echo OK || echo FAILED
   ```

   fredvps uses a non-standard SSH port and target (see
   `flake/hosts/servers.nix`). The Darwin hosts use
   `SOPS_AGE_KEY_FILE=/Users/fred/.config/sops/age/keys.txt`; run it
   locally on each the next time it is available rather than skipping
   it. Do not consider a recipient-set change fully verified until every
   current recipient has reported `OK` at least once since the change,
   and any host you just removed has been confirmed to FAIL.

## Invariants

- **One file per concern, one recipient list per file.** A file holds
  the secrets of one purpose used by one set of hosts. If its keys are
  used by different sets of hosts, it is two files.
- **No `defaultSopsFile`.** Every `sops.secrets` declaration names its
  file, so a secret cannot land in a file by accident.
- **`.sops.yaml` and the files it re-encrypts change together, in the
  same commit.**
- **Removing a recipient means rotating the DEK, not just editing the
  recipient list.** `sops updatekeys` alone does not revoke anything —
  see "Read this first".
- **The checks are necessary but not sufficient.** They prove the
  metadata is self-consistent; only an actual per-host decrypt proves
  the corresponding private key still works.
