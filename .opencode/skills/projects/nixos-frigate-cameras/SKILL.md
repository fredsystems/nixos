---
name: nixos-frigate-cameras
description: Use ONLY in the fred/nixos flake repo when adding, replacing, renaming or removing a camera on nvrhub (the `cameras` inventory in hosts/linux/nvrhub/frigate.nix), when changing a camera's encoder settings (H.264+/SmartCodec, bitrate, resolution, codec), when replacing the `nvr-media` disk, or when the "has no dailyGB" eval error or the continuous-retention assertion fires. Covers how continuous retention is computed from each camera's measured `dailyGB`, how to measure it, the provisional-then-re-measure rule, why a replaced camera keeps its key, what a rename or removal does to existing footage, and how to verify the resulting retention.
---

# NixOS: changing nvrhub's Frigate cameras

Frigate 0.17 can only expire recordings by age, never by size. nvrhub
therefore computes the continuous-recording age from the camera
inventory, so the number of days follows the cameras automatically. The
inventory only stays correct if every camera's `dailyGB` is a
measurement.

## How retention is derived

Everything lives in `hosts/linux/nvrhub/frigate.nix`:

- Every entry in `cameras` carries `dailyGB`: one full day of that
  camera's continuous recording on disk, measured and rounded up. There
  is no default. A camera without one fails evaluation with
  `camera ... has no dailyGB`.
- `storage` holds the disk size, the 75% target (below the 80%
  `NodeDiskWarning`), the fixed overheads (XFS metadata, clips and
  database, 30 days of event footage) and a 10% headroom factor.
- `continuousDays` = (disk x 75% - fixed) / (sum of `dailyGB` x 1.1),
  integer and floored. It feeds `record.continuous.days`.
- An assertion fails the build if that comes out below
  `storage.minContinuousDays` (5).

The alert and detection tiers (30 and 14 days) are fixed.
`storage.eventFootageGB` assumes them, so raising either means
re-measuring event-only days and updating that figure too.

## Measuring a camera's dailyGB

Only days that reflect the camera as it is now count. A day qualifies
when it is after the day of the change (the deploy that added or
replaced the camera, or the encoder change), before today, and inside
the continuous window, excluding the window's oldest day, which is
partly expired. Older days hold only event clips. The camera must have
recorded all 24 hours of it. The mean needs at least three such days.

The script below applies all of that. Set `CAMERA` to the Frigate key
and `CHANGED` to the change date (`YYYY-MM-DD`; that day itself is
excluded). It fails instead of averaging when a qualifying day is
missing hours or there are fewer than three days:

```bash
ssh nvrhub "sudo bash -s CAMERA CHANGED" <<'EOF'
cam=$1; after=$2; today=$(date +%F); n=0; sum=0
cd /var/lib/frigate/recordings || exit 1
win=$(curl -s http://127.0.0.1:5000/api/config | jq -r .record.continuous.days | cut -d. -f1)
for d in $(ls | tail -n "$win" | tail -n +2); do
  [[ $d > $after && $d < $today ]] || continue
  hours=$(ls -d "$d"/*/"$cam" 2>/dev/null | wc -l)
  [ "$hours" -eq 24 ] || { echo "$d: $cam recorded $hours of 24 hours; not a full day" >&2; exit 1; }
  mb=$(du -scm "$d"/*/"$cam" | tail -1 | cut -f1) || exit 1
  echo "$d $mb MiB"; n=$((n + 1)); sum=$((sum + mb))
done
[ "$n" -ge 3 ] || { echo "only $n full days after $after inside the window; wait" >&2; exit 1; }
echo "$cam: mean of $n days, $((sum * 1048576 / n / 1000000000 + 1)) GB/day rounded up"
EOF
```

Put the result in the inventory with a comment giving the dates it came
from.

Do not size from a short `ffprobe` or bitrate sample of the live
stream. The cameras are VBR, and a 20-second sample once overestimated
the fleet by about 2.6x (539 GB/day estimated, about 207 GB/day
measured).

## Adding a camera

1. Prepare the camera itself. A Reolink ships with RTSP off; enable it
   in the Reolink app. On a Hikvision, leave H.264+ (`SmartCodec`) on:
   HomeKit and Home Assistant play the substreams, so the mainstream
   does not need to be plain H.264. Turning it off is what took the
   indoor cameras from about 1.5 Mbps to their 16 Mbps cap on
   2026-11-27 and pushed the disk to 85%.
2. Add the entry to `cameras` with a **provisional** `dailyGB` that
   errs high. Take it from a camera of the same model and similar
   scene already in the inventory, or, failing that, record about an
   hour of the mainstream with `ffmpeg -c copy` and multiply up. Mark
   it provisional in a comment.
3. Evaluate and check the new retention before deploying:

   ```bash
   nix eval .#nixosConfigurations.nvrhub.config.services.frigate.settings.record.continuous.days
   ```

   If it dropped, Frigate deletes the now-too-old continuous footage
   at its next hourly cleanup after the deploy. That footage is gone;
   say so when proposing the change.

4. After three full days, measure the real `dailyGB` with the deploy
   date as `CHANGED`, replace the provisional value and redeploy.

## Replacing a camera in the same place

Keep the camera's key (its name). Change `brand`, `codec`, `host`,
`detect` and anything else that differs, set a provisional `dailyGB`,
and re-measure after three days as for a new camera. `CHANGED` must be
the day of the swap: the same key's older days are the old camera's
footage, and averaging them in gives the old camera's rate. Keeping the key
keeps the existing history attached to the camera and avoids the
rename costs below.

## Renaming a camera

Frigate treats the old key as a deleted camera. It expires that
camera's recordings after the continuous window, **ignoring alert
retention**, so alert clips older than the window are lost. To keep
them, relabel the database **before** deploying the rename:

1. Stop Frigate (`systemctl stop frigate`) and copy
   `/var/lib/frigate/frigate.db` aside.
2. Update the camera column from the old name to the new one in the
   `recordings`, `reviewsegment`, `event`, `timeline` and `previews`
   tables.
3. Deploy the rename; Frigate starts on the relabelled database.

This was done for `office` to `server_room` on 2026-11-28, too late to
save the older office alerts.

## Removing a camera

Delete the key; do not set `enabled = false`. A disabled camera keeps
publishing `frigate_camera_fps == 0` and `FrigateCameraNoFrames` fires
forever (the `garage_door` comment in the inventory has the code
references). The removed camera's footage ages out on the continuous
window. Retention rises on the next deploy because its `dailyGB` leaves
the sum, so the disk grows for that many days before settling.

## Encoder changes and disk replacement

- Any change to a camera's encoder (H.264+, bitrate cap, quality,
  resolution, frame rate, codec) invalidates its `dailyGB`, even though
  it is made on the camera and nothing in the repo changes. Handle it
  in this order:

  1. **Before** touching the camera, set a provisional `dailyGB` that
     errs high for the new settings and deploy it, so retention shrinks
     first. A camera at its cap costs its cap all day: 16 Mbps is about
     173 GB/day. Without this step a bitrate increase runs against
     retention sized for the old rate until someone re-measures, which
     is how the H.264+ change in November reached 85%.
  2. Make the encoder change on the camera.
  3. After three full days, measure with the change date as `CHANGED`
     and replace the provisional value.

  A change that lowers the bitrate is safe in either order; skipping
  step 1 only costs retention you could have had.
- A replacement `nvr-media` disk of a different size needs
  `storage.diskGB` updated, from `node_filesystem_size_bytes` for
  `/var/lib/frigate`.

## Verifying after deploy

```bash
ssh nvrhub "curl -s http://127.0.0.1:5000/api/config | jq -c .record"
```

Then watch used space for `/var/lib/frigate` in Prometheus
(`node_filesystem_size_bytes - node_filesystem_avail_bytes`, hostname
`nvrhub`). Once a full window has passed it should settle near
`sum(dailyGB) x days + ~185 GB`. A steady climb past that means a
camera's real rate has drifted from its `dailyGB`. Find which with the
measuring command above, comparing cameras, before touching retention.
