# Frigate NVR — 7 cameras: 5 Hikvision + 2 Reolink.
#
# WHY FRIGATE AND NOT SHINOBI
#
# Shinobi was the original intent. It was rejected on three findings:
#
#   * The `master` branch everyone installs is under a proprietary
#     source-available EULA, not GPL, and a 2025-02-13 commit added a
#     SOFTWARE-ENFORCED camera cap to unactivated installs. Free use also
#     requires displaying "shinobi.video" branding.
#   * ShinobiCE, the genuinely GPLv3 version, has been dead since 2021-02.
#   * Fatal to the actual requirement: Shinobi stores monitors/cameras and
#     users as DATABASE ROWS, creatable only through the web UI or authenticated
#     HTTP calls against a running instance. Only conf.json/super.json are
#     file-configurable, so "declarative cameras" would have meant a bespoke
#     imperative bootstrap script poking an HTTP API.
#
# Frigate is already packaged in nixpkgs with a NixOS module, is genuinely open
# source with no camera cap, and expresses cameras in its own config file —
# which the module exposes as `settings`, so the whole fleet's cameras are
# declared here and nowhere else.
#
# CREDENTIALS
#
# Camera credentials are NOT in this file, and must never be. `settings` is
# rendered to YAML in the Nix store, which is world-readable. Frigate resolves
# `{FRIGATE_*}` placeholders at runtime from either FRIGATE_-prefixed
# environment variables or FRIGATE_-prefixed FILES in $CREDENTIALS_DIRECTORY
# (see frigate/config/env.py). systemd LoadCredential= supplies the latter from
# sops, which is the same mechanism alertmanager and github-ci-exporter already
# use on corehub.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # YOLOv9-s exported to ONNX at 640x640, plus the matching 80-class COCO
  # labelmap. Both are produced by ./frigate-model.nix from hash-pinned
  # upstream weights; see that file for why the export runs in a derivation
  # rather than being fetched as a prebuilt binary.
  detectorModel = pkgs.callPackage ./frigate-model.nix { };

  # ── Camera inventory ──────────────────────────────────────────────────────
  #
  # Five Hikvision, verified 2026-08-10 by querying /ISAPI/System/deviceInfo
  # and /ISAPI/Streaming/channels on each, and by ffprobing both RTSP channels
  # of each over TCP.
  #
  #   5x DS-2CD2342WD-I (firmware V5.5.0)
  #     channel 101: 2688x1520 H.264 @20fps  (record)
  #     channel 102:  640x360  H.264 @15fps  (detect)
  #
  # A sixth DS-2CD2342WD-I covered the garage door at 192.168.31.35 and is
  # TEMPORARILY REMOVED (2026-08-18) while the camera is offline — see the
  # note where its block used to be, below.
  #
  # One Reolink doorbell, which REPLACED the Hikvision DB1 that used to sit at
  # 192.168.31.122. Verified 2026-08-17 against the device itself via its
  # /cgi-bin/api.cgi GetDevInfo + GetEnc endpoints and by ffprobing both RTSP
  # paths over TCP:
  #
  #   1x Reolink D340W "Video Doorbell WiFi", 192.168.31.27
  #     hardVer DB_566128M5MP_W, firmware v3.0.0.4662_2508071282
  #     h264Preview_01_main: 2560x1920 H.264 High @20fps + AAC LC 16 kHz mono
  #     h264Preview_01_sub:   640x480  H.264 High @10fps + AAC LC 16 kHz mono
  #
  # Strictly better than the DB1 it replaced on every axis that matters here:
  # 4.9 MP vs 2.1 MP recorded, 20fps vs 12fps recorded, and a substream that
  # delivers a real 10fps (101 frames in 10.1s, measured) against the DB1's
  # ~3fps. It is the only 4:3 substream in the fleet, so like the DB1 it keeps
  # its own detect block rather than sharing the 640x360 one.
  #
  # NOTE FOR THE NEXT REOLINK: this camera was unreachable on first contact
  # because current Reolink firmware ships with HTTP, HTTPS, RTSP, RTMP and
  # ONVIF all DISABLED — only the proprietary port 9000 answers, and it resets
  # non-Reolink clients. RTSP must be switched on by hand in the Reolink app
  # (Device Settings -> Network -> Advanced -> Port Settings) before Frigate can
  # see anything. There is no way to do that declaratively from here.
  #
  # Names are the Frigate camera keys and appear in the UI, in MQTT topics and
  # in alert labels, so they are the snake_case form of the physical location
  # rather than the mangled BlueIris identifiers (`insidegaragemoti`) that the
  # previous NVR left on the disk.
  #
  # `dailyGB` is what one full day of this camera's continuous recording
  # takes on disk, MEASURED (du of its directory under recordings/<day>/*/
  # on full days), rounded up. It has no default: the continuous retention
  # below is computed from the sum, so a camera without one is an eval
  # error, not a silent zero. Current values are the mean of 2026-12-05..10,
  # with H.264+ on for the Hikvisions. See the `nixos-frigate-cameras` skill
  # for how to measure a new or replaced camera.
  cameras = {
    # Reolink E1 Outdoor SE PoE, which REPLACED the Hikvision DS-2CD2342WD-I
    # that used to sit at 192.168.31.237. Verified 2026-08-18 against the device
    # via /cgi-bin/api.cgi GetDevInfo + GetEnc and by ffprobing its RTSP paths
    # over TCP:
    #
    #   192.168.31.38, hardVer IPC_NT2NA48MPSD8V3
    #   firmware v3.1.0.5223_2510172104
    #   h265Preview_01_main: 3840x2160 HEVC Main @25fps + AAC LC 16 kHz mono
    #   h264Preview_01_sub:   640x360  H.264 High @10fps + AAC LC 16 kHz mono
    #
    # This is the only H.265 camera in the fleet, hence `codec = "h265"` — see
    # the streamPaths comment for why that is a separate dimension from `brand`.
    #
    # Its substream is a conventional 640x360, so unlike the 4:3 doorbell it
    # uses the same detect geometry as the Hikvisions. detect.fps stays at the
    # fleet's 5 even though the substream delivers 10, for the same
    # shared-CPU-detector reason documented on the doorbell.
    #
    # Only camera in the fleet with PTZ — see `ptz` below.
    front_door = {
      brand = "reolink";
      codec = "h265";
      host = "192.168.31.38";
      dailyGB = 54;

      # ── Manual pan/tilt over ONVIF ──────────────────────────────────────
      #
      # Presence of `ptz` is what enables the ONVIF block; the port is carried
      # here rather than as a separate bool so there is no way to enable PTZ
      # without stating which port it speaks on. 8000 is verified open on this
      # camera and is also Frigate's OnvifConfig default, but Hikvision ONVIF
      # answers on 80, so the next PTZ camera must state its own.
      #
      # WHAT WORKS: pan and tilt from the UI. Frigate derives its feature list
      # from the PTZ node's supported spaces (ptz/onvif.py:347-430), and this
      # camera advertises ContinuousPanTiltVelocitySpace, which is what yields
      # the `pt` feature.
      #
      # WHAT DOES NOT, and why autotracking is deliberately left OFF (it
      # defaults to false; this is documentation, not configuration). Read off
      # the camera's own PTZ node via GetNodes, verified 2026-08-18:
      #
      #   ContinuousPanTiltVelocitySpace : yes  -> feature "pt"
      #   RelativePanTiltTranslationSpace: no   -> NO feature "pt-r-fov"
      #   AbsolutePanTiltPositionSpace   : no
      #   ContinuousZoomVelocitySpace    : no   -> NO feature "zoom"
      #   HomeSupported                  : False
      #   GetStatus -> Position          : None
      #
      # ptz/onvif.py:419-424 only appends "pt-r-fov" when
      # DefaultRelativePanTiltTranslationSpace exists, and autotrack.py:274-279
      # then does:
      #
      #   if "pt-r-fov" not in features:
      #       "Disabling autotracking for {camera}: FOV relative movement
      #        not supported"
      #       camera_config.onvif.autotracking.enabled = False
      #
      # So setting autotracking.enabled = true here would log a warning on every
      # start and turn itself straight back off. `Position: None` and
      # `HomeSupported: False` rule it out independently — autotracking needs
      # position feedback to know where it is and a home preset to return to.
      #
      # Zoom is absent over ONVIF despite Reolink's own API reporting
      # `supportZoom`, because on an E1 Outdoor SE the zoom is DIGITAL. Nothing
      # to configure; the UI simply will not offer a zoom control.
      #
      # Preset recall is wired up but close to useless until presets are created
      # in the Reolink app: GetPresets returns exactly one (token '000', name
      # '0') against a MaximumNumberOfPresets of 64. `return_preset` is
      # untouched for the same reason — its default is "home", which this camera
      # does not have.
      #
      # `ignore_time_mismatch` is deliberately NOT set. ONVIF auth is
      # timestamp-sensitive, so it was measured rather than guessed: the camera
      # reports DateTimeType NTP and a skew of -4.7s against this host, well
      # inside any tolerance. Set it only if ONVIF auth actually starts failing.
      ptz.port = 8000;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };

      # Second camera with audio. It publishes AAC LC directly, exactly like the
      # doorbell, so both streams are stream-copied and recording costs
      # essentially no CPU despite being 4K. Verified rather than assumed: 10s of
      # the mainstream muxed with `ffmpeg -c copy -f mp4` produced hev1 + mp4a
      # with no header error.
      #
      # NOTE: 4K HEVC records correctly but may not PLAY BACK in a browser —
      # Firefox and Chrome have no software HEVC decoder. If the Frigate UI shows
      # black for this camera's recordings, that is why, and the fix is to switch
      # the camera's mainStream vType to h264 (GetEnc action=1 reports both
      # "h264" and "h265" are supported) and drop the `codec` line above.
      recordPreset = "preset-record-generic-audio-copy";
    };
    doorbell = {
      brand = "reolink";

      # Genuinely H.264, unlike the front door's HEVC — ffprobe-verified against
      # h264Preview_01_main (avc1 in the muxed MP4).
      codec = "h264";
      host = "192.168.31.27";
      dailyGB = 46;

      # 4:3 substream, so not the shared 640x360 block.
      #
      # width/height MUST equal the substream's real resolution -- Frigate uses
      # them as frame_shape to slice the raw yuv420p byte stream, so a mismatch
      # yields sheared garbage rather than an error. 640x480 is ffprobe-verified
      # against h264Preview_01_sub. Omitting them entirely would also work
      # (Frigate probes the stream at config.py:534-555) and would arrive at the
      # same numbers; they are stated so the inventory above is checkable.
      #
      # Not adjustable in any case: GetEnc reports the substream `size` as a
      # bare "640*480" string, unlike `bitRate`/`frameRate` which come back as
      # lists of options. Detecting on more pixels would mean pointing the
      # detect role at the 2560x1920 mainstream, which is the exact cost the
      # substream split exists to avoid.
      #
      # fps is 5 rather than the 10 the substream actually delivers: every other
      # camera detects at 5, the detector is a single shared CPU
      # detector, and Frigate downsamples the decode to detect.fps anyway.
      # Frigate itself warns above 10 and recommends 5 (config.py:559). The
      # DB1's 3 was a hardware ceiling; this 5 is a choice, so it can be raised
      # to 10 if doorbell detection latency ever matters more than CPU.
      detect = {
        width = 640;
        height = 480;
        fps = 5;
      };

      # No longer needs transcoding (and no longer the only camera with audio —
      # the Reolink front door has it too).
      #
      # The DB1 published pcm_mulaw (G.711 µ-law), which MP4 has no tag for, so
      # copying it failed the container header outright:
      #
      #   Could not find tag for codec pcm_mulaw in stream #1
      #   [out#0/segment] Could not write header (incorrect codec parameters ?)
      #
      # Every doorbell segment was then discarded ("Invalid or missing video
      # stream in segment ... Discarding") while every other camera recorded
      # fine — 54 errors on first deploy, all of them that camera. Hence the old
      # `preset-record-generic-audio-aac`, which re-encoded to AAC.
      #
      # The D340W publishes AAC LC directly, so the transcode is pure waste.
      # `-audio-copy` is `-c copy` with no `-an`, i.e. BOTH streams are
      # stream-copied and this camera now costs the same CPU to record as the
      # video-only ones. Verified rather than assumed: 20s of the mainstream
      # muxed with `ffmpeg -c copy -f mp4` produced avc1 + mp4a with no header
      # error.
      recordPreset = "preset-record-generic-audio-copy";
    };
    # ── garage_door: TEMPORARILY REMOVED 2026-08-18 ───────────────────────
    #
    # DS-2CD2342WD-I at 192.168.31.35, offline for a few days. To restore it,
    # re-add:
    #
    #   garage_door = {
    #     brand = "hikvision";
    #     host = "192.168.31.35";
    #     dailyGB = <measured, see the nixos-frigate-cameras skill>;
    #     detect = { width = 640; height = 360; fps = 5; };
    #   };
    #
    # WHY THE ENTRY IS DELETED RATHER THAN `enabled = false`
    #
    # Setting `enabled = false` would NOT have stopped the alerts, and would in
    # fact have made them permanent. Frigate 0.17.2 registers metrics for every
    # camera in the config regardless of `enabled`:
    #
    #   * app.py:143-145 init_camera_metrics() loops config.cameras.keys() with
    #     no enabled check, creating a CameraMetrics for each.
    #   * CameraMetrics.__init__ (camera/__init__.py:24) inits camera_fps to 0.
    #   * camera/maintainer.py:98,149 then SKIP starting the processor and
    #     capture process for a disabled camera, so nothing ever writes a
    #     nonzero value.
    #   * stats/util.py:269 iterates camera_metrics.items() and
    #     stats/prometheus.py:84 exports every entry.
    #
    # So a disabled camera publishes frigate_camera_fps == 0 forever, and
    # FrigateCameraNoFrames (`frigate_camera_fps == 0 for 10m`, see
    # ../../../modules/monitoring/master/alert-rules/frigate-alerts.yaml) fires
    # continuously instead of transiently. Removing the key is the only thing
    # that stops the series being emitted at all.
    #
    # Existing footage is NOT destroyed by this. record/cleanup.py:287 deletes
    # recordings for cameras `not_in config.cameras.keys()` only where
    # `end_time < expire_before`, i.e. already past the continuous
    # retention. The garage's recent recordings therefore age out normally
    # rather than being purged on the next cleanup run.
    inside_garage = {
      brand = "hikvision";
      indoor = true;
      host = "192.168.31.180";
      dailyGB = 24;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };

      # A car parked in the garage is a `car` alert that never ends (observed:
      # an open alert with end_time null), so under the default `motion` mode
      # every segment with any motion in frame was kept for the full 30 days.
      # This camera was 485 GB -- ~22 of the last 30 days of its footage, more
      # than every other camera's events combined.
      #
      # `active_objects` keeps an alert segment only if a tracked object in it
      # was actually moving: record/maintainer.py counts objects with
      # `motionless_count == 0` and record/cleanup.py drops the segment when
      # that count is 0. A car arriving or leaving is still kept for 30 days;
      # the hours it spends parked are not. Continuous retention is untouched,
      # so the parked hours are still scrubbable for the continuous window.
      #
      # Scoped to this camera on purpose. Fleet-wide it would also discard
      # alert footage of a person standing still at a door, which is exactly
      # the footage worth keeping.
      #
      # Only the key that differs is stated: Frigate deep-merges a camera's
      # config over the global one, so enabled/days still come from the
      # top-level `record` block.
      #
      # Since 2026-11-26 this camera is `indoor` and no longer tracks cars at
      # all, so the parked-car alert cannot happen. Kept anyway: it is what
      # keeps a person standing in the garage from pinning segments the same
      # way.
      record.alerts.retain.mode = "active_objects";
    };
    kitchen = {
      brand = "hikvision";
      indoor = true;
      host = "192.168.31.87";
      dailyGB = 36;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };
    };
    living_room = {
      brand = "hikvision";
      indoor = true;
      host = "192.168.31.18";
      dailyGB = 21;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };
    };
    # In the server room; named "office" until 2026-11-28. Renaming a
    # camera is not free: Frigate treats the old name as a deleted camera
    # and expires its recordings at max(continuous, motion) days, ignoring
    # alert retention, so this rename lost the office alert clips older
    # than 10 days. What was left was relabelled server_room in
    # frigate.db (recordings, reviewsegment, event, timeline, previews)
    # with Frigate stopped, backup at
    # /var/lib/frigate/frigate.db.pre-office-relabel-20261128. Relabel
    # first next time.
    server_room = {
      brand = "hikvision";
      indoor = true;
      host = "192.168.31.15";
      dailyGB = 13;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };
    };
    upstairs_hall = {
      brand = "hikvision";
      indoor = true;
      host = "192.168.31.10";
      dailyGB = 16;
      detect = {
        width = 640;
        height = 360;
        fps = 5;
      };
    };
  };

  # RTSP paths per brand, keyed by the Frigate role that consumes them.
  #
  # This used to be a single hardcoded Hikvision path with the channel number
  # interpolated (101 main / 102 sub). Reolink does not expose channels that
  # way at all — it names the streams — so the path is now a per-brand lookup
  # instead of a per-camera number.
  #
  # `cameras.<name>.brand` is indexed into this attrset with NO default, which
  # is the point: a missing or misspelled brand is an evaluation error at build
  # time. Defaulting to hikvision would let the next Reolink silently inherit
  # /Streaming/Channels/10x paths and fail only once deployed, as a stream that
  # never connects.
  #
  # WHY REOLINK'S RECORD PATH IS BUILT FROM `codec`
  #
  # Reolink names its mainstream after a codec, and the fleet now contains one
  # of each: the doorbell's mainstream is genuinely H.264 while the front door's
  # is HEVC. So the path cannot be a constant.
  #
  # Do NOT assume the name in the path selects the codec — it does not. On the
  # E1 Outdoor SE, `h264Preview_01_main` and `h265Preview_01_main` BOTH return
  # the same 4K HEVC stream (ffprobe-verified on all four combinations); the
  # camera serves whatever its mainStream vType is set to and ignores the name.
  # The name is therefore documentation, and `codec` exists to keep that
  # documentation honest rather than to change what the camera sends. Getting it
  # wrong yields a working stream that lies about its codec, which is exactly
  # how the 4K HEVC front door would otherwise have been mistaken for H.264.
  #
  # `cam.codec` is indexed with no default for the same reason `brand` is: a
  # Reolink added without one is an eval error, not a silent wrong guess.
  #
  # Substreams are H.264 on both Reolinks regardless of the mainstream setting
  # (the E1's GetEnc reports subStream vType h264 while mainStream is h265), so
  # the detect path is constant.
  streamPaths = {
    hikvision = _cam: {
      detect = "Streaming/Channels/102";
      record = "Streaming/Channels/101";
    };
    reolink = cam: {
      detect = "h264Preview_01_sub";
      record = "${cam.codec}Preview_01_main";
    };
  };

  # rtsp:// with credentials inlined is how Frigate consumes these; the
  # placeholders below are substituted at runtime from the sops-provided
  # credential files, so no secret is rendered into the store.
  #
  # All seven cameras share one credential pair, including both Reolinks — their
  # admin accounts were set to the same username/password as the Hikvisions
  # rather than adding a second sops secret and a second LoadCredential entry.
  mkStream =
    cam: role:
    "rtsp://{FRIGATE_CAMERA_USER}:{FRIGATE_CAMERA_PASSWORD}@${cam.host}:554/${
      (streamPaths.${cam.brand} cam).${role}
    }";

  # The same main stream, in go2rtc's syntax: go2rtc substitutes `${NAME}`
  # from $CREDENTIALS_DIRECTORY/NAME (pkg/creds/creds.go), so the credentials
  # come from the same sops secrets through its own LoadCredential=.
  mkRestreamUrl =
    cam:
    "rtsp://\${CAMERA_USER}:\${CAMERA_PASSWORD}@${cam.host}:554/${
      (streamPaths.${cam.brand} cam).record
    }";

  # The restream is for live view only (Home Assistant, Apple Home and
  # Frigate's own live view); Frigate records the cameras directly. Browsers
  # and HomeKit cannot play H.265, so an H.265 camera's restream is
  # re-encoded to 1080p H.264 on the RTX 3070 (NVENC, measured at stream rate
  # in go2rtc's sandbox, 2026-11-27), only while someone watches. Audio is
  # copied.
  mkRestreamSource =
    cam:
    if (cam.codec or "h264") == "h265" then
      "ffmpeg:${mkRestreamUrl cam}#video=h264#width=1920#height=1080#hardware#audio=copy"
    else
      mkRestreamUrl cam;

  # Each camera's own substream as `<cam>_sub`, stream-copied: the live view
  # for Home Assistant and Apple Home. HomeKit failed on the full-size
  # streams (Home Assistant re-encodes at the source's size, and iOS dropped
  # them) and on a 720p GPU copy (about 8 s to its first frame, longer than
  # the Home app waits); a substream plays at once (2026-11-27). All seven
  # are H.264: 640x480 on the doorbell, 640x360 on the rest.
  mkSubstreamUrl =
    cam:
    "rtsp://\${CAMERA_USER}:\${CAMERA_PASSWORD}@${cam.host}:554/${
      (streamPaths.${cam.brand} cam).detect
    }";

  restreams =
    lib.mapAttrs (_: mkRestreamSource) cameras
    // lib.mapAttrs' (name: cam: lib.nameValuePair "${name}_sub" (mkSubstreamUrl cam)) cameras;

  # What an `indoor` camera tracks, instead of the fleet-wide `objects.track`
  # below: no vehicles inside the house (owner, 2026-11-26). Each tracked
  # label costs detector work and makes its own review items, and becomes a
  # count, an occupancy and an image entity per camera in Home Assistant.
  indoorObjects = [
    "person"
    "dog"
    "cat"
  ];

  mkCamera =
    _name: cam:
    {
      ffmpeg = {
        inputs = [
          # Substream drives detection. Decoding a 4MP stream 5x a second for
          # every camera is the single largest avoidable CPU cost in an NVR, and
          # every one of these cameras already publishes a low-resolution
          # substream for exactly this.
          {
            path = mkStream cam "detect";
            roles = [ "detect" ];
          }
          # Mainstream is recorded as-is: the bytes arrive already H.264 and are
          # stream-copied straight to disk, so recording costs almost no CPU.
          {
            path = mkStream cam "record";
            roles = [ "record" ];
          }
        ];

        # `preset-record-generic` (-an, no audio) is the default because the five
        # Hikvisions publish no audio stream at all. Cameras that do carry audio
        # override this via `recordPreset` -- see the doorbell and front door.
        #
        # Deliberately NOT `preset-record-generic-audio-copy` fleet-wide: that
        # copies whatever audio codec the camera offers, which breaks the MP4
        # container on any camera whose audio is not MP4-representable.
        output_args.record = cam.recordPreset or "preset-record-generic";
      };

      inherit (cam) detect;
    }
    // lib.optionalAttrs (cam ? record) {
      inherit (cam) record;
    }
    // lib.optionalAttrs (cam.indoor or false) {
      objects.track = indoorObjects;
      # Review items for people only: a person is an alert, and nothing else
      # becomes a detection, so the dog and cat make none (owner,
      # 2026-11-27). Review runs only while house mode is armed
      # (hosts/linux/corehub/home-automation/house-mode.nix), so this is
      # "only people when armed". Pets are still detected and recorded.
      review.detections.labels = [ "person" ];
    }
    # ONVIF block, emitted only for cameras that declare `ptz`. Frigate gates the
    # whole PTZ subsystem on `onvif.host` being non-empty (ptz/onvif.py:64), so
    # omitting the block entirely — rather than emitting an empty one — is what
    # keeps the six non-PTZ cameras out of it.
    #
    # host and credentials are derived rather than repeated per camera: the
    # placeholders are the SAME ones used for the RTSP URLs, and they work here for
    # the same reason. OnvifConfig.user/password are typed EnvString
    # (config/camera/onvif.py:76-78), and validate_env_string (config/env.py:18-23)
    # runs `.format(**FRIGATE_ENV_VARS)` on every EnvString field, where
    # FRIGATE_ENV_VARS is populated from FRIGATE_-prefixed files in
    # $CREDENTIALS_DIRECTORY. So the existing LoadCredential= pair covers ONVIF
    # too, and no second sops secret is needed. preCheckConfig's dummy exports
    # likewise make these resolvable in the build sandbox.
    // lib.optionalAttrs (cam ? ptz) {
      onvif = {
        inherit (cam) host;
        inherit (cam.ptz) port;
        user = "{FRIGATE_CAMERA_USER}";
        password = "{FRIGATE_CAMERA_PASSWORD}";
      };
    };

  # ── Storage budget ────────────────────────────────────────────────────────
  #
  # Frigate 0.17 cannot cap recordings by size, only by age, so the age is
  # derived here from the inventory: adding, removing or replacing a camera
  # changes `fleetDailyGB` and the continuous window follows on the next
  # deploy. Integer arithmetic throughout; every division floors.
  #
  # The target is 75% used, deliberately under NodeDiskWarning's 80%
  # (modules/monitoring/master/alert-rules/alert-rules.yaml) so a run of
  # busier-than-average days does not page.
  storage = {
    # node_filesystem_size_bytes for /var/lib/frigate, 3,998,832,455,680 B.
    # A replacement `nvr-media` disk of another size needs this changed.
    diskGB = 3998;
    targetPercent = 75;

    # The fixed part of the disk, measured 2026-12-11:
    #   * df used minus du of /var/lib/frigate: XFS metadata, log, reflink
    #     btrees. 77 GB.
    #   * clips/ (snapshots, thumbnails, previews) plus frigate.db and its
    #     backups. 12 GB.
    #   * Event footage past the continuous window: alert/detection segments
    #     kept up to 30 days. Event-only days ran 1.3-2.7 GB (2026-11-28 to
    #     12-03), allowed for here at 3 GB x 30 days.
    filesystemOverheadGB = 80;
    clipsAndDatabaseGB = 15;
    eventFootageGB = 90;

    # dailyGB values are means; this covers busier days (the busiest
    # measured day was 6% over the mean) and bitrate drift.
    headroomPercent = 110;

    # Below this the build fails rather than quietly keeping less history:
    # a camera that costs this much is a decision to make, not absorb.
    minContinuousDays = 5;
  };

  fleetDailyGB = builtins.foldl' builtins.add 0 (
    lib.mapAttrsToList (
      name: cam:
      cam.dailyGB
        or (throw "nvrhub frigate: camera `${name}` has no dailyGB; measure it (see the nixos-frigate-cameras skill)")
    ) cameras
  );

  continuousDays =
    (
      storage.diskGB * storage.targetPercent / 100
      - storage.filesystemOverheadGB
      - storage.clipsAndDatabaseGB
      - storage.eventFootageGB
    )
    * 100
    / (fleetDailyGB * storage.headroomPercent);
in
{
  services.frigate = {
    enable = true;

    # `hostname` is deliberately NOT set here. The module only supports nginx
    # and wires the vhost itself, naming it after this option -- which makes the
    # value a statement about how the UI is published, not about Frigate. It is
    # therefore set in ./nginx.nix alongside the certificate and the redirect
    # from the old name, so the FQDN appears exactly once.

    # Satisfy the build-time config validator.
    #
    # The module runs `frigate --validate-config` in the build sandbox, and
    # Frigate resolves `{FRIGATE_*}` placeholders while parsing. In the sandbox
    # there is no $CREDENTIALS_DIRECTORY and no FRIGATE_* environment, so the
    # real camera URLs raise `KeyError: 'FRIGATE_CAMERA_USER'` and the build
    # fails -- verified, this is not hypothetical.
    #
    # Exporting dummy values makes the placeholders resolvable so the validator
    # checks the parts that matter (stream roles, retention schema, detector,
    # detect geometry). These values exist only inside the sandbox; at runtime
    # systemd's LoadCredential= supplies the real secrets. Deliberately obvious
    # placeholders so a leak into a real config would be unmistakable.
    preCheckConfig = ''
      export FRIGATE_CAMERA_USER=validate-only
      export FRIGATE_CAMERA_PASSWORD=validate-only
      export FRIGATE_MQTT_PASSWORD=validate-only
    '';

    settings = {
      # corehub's broker, for Home Assistant's Frigate integration (Plan 06,
      # 6.10). Its own user, which may only touch frigate/#, and the
      # password through LoadCredential= below, like the camera credentials.
      mqtt = {
        enabled = true;
        host = "192.168.31.20";
        port = 1883;
        user = "frigate";
        password = "{FRIGATE_MQTT_PASSWORD}";
      };

      # The go2rtc restream, which ./go2rtc.nix runs from this list. Frigate
      # never starts go2rtc itself here (the module runs services.go2rtc);
      # this section only tells it which streams exist. Home Assistant's Frigate
      # integration reads it from /api/config and treats a camera as
      # streaming only when the camera is listed, and Frigate's own UI then
      # uses go2rtc for live view, falling back to jsmpeg for a stream the
      # browser cannot play. The values carry only `${...}` placeholders.
      go2rtc.streams = lib.mapAttrs (_: source: [ source ]) restreams;

      # ── Detector ────────────────────────────────────────────────────────
      #
      # ONNX runtime on the RTX 3070, running YOLOv9-s at 640x640.
      #
      # There is no `device` or provider setting because there is nothing to
      # choose: the plugin calls ort.get_available_providers() and takes
      # CUDAExecutionProvider when the runtime exposes one
      # (frigate/util/model.py:304-314). Making that true is a BUILD-time
      # concern handled in ./cuda-onnxruntime.nix, not a config one -- stock
      # nixpkgs builds onnxruntime with cudaSupport off, and this host reported
      # only ['OpenVINOExecutionProvider', 'CPUExecutionProvider'] until that
      # override landed.
      #
      # WHAT THIS REPLACED, AND WHY
      #
      # Previously the tflite `cpu` detector with nixpkgs' bundled
      # ssdlite_mobiledet at 320x320. That was never a preference; it was the
      # only correct option available, because Frigate 0.17.2's OpenVINO plugin
      # crashes on YOLOX post-processing. Moving to ONNX sidesteps that plugin
      # entirely, so the bug stops mattering rather than being worked around --
      # see the retired entry in .github/tracked-upstream-fixes.json.
      #
      # The CPU detector was also the direct cause of the load this box was
      # carrying, in two compounding ways. It cost ~219% CPU on its own. And
      # being a 320x320 model it scored a street-parked car at 0.63-0.67 --
      # straddling the 0.7 average-confidence threshold, so the object was
      # repeatedly acquired and lost, never settled to `stationary`, and drew a
      # fresh detector region every single frame. That churn was ~44 of the
      # fleet's ~50 detections/sec and pinned two camera processes near 200%.
      # It also mislabelled a car as a motorcycle at 0.707.
      #
      # MEASURED, on this GPU, before wiring it in here:
      #
      #   YOLOv9-s @ 640, CUDAExecutionProvider   7.9 ms/frame, 312 MiB VRAM
      #   ssdlite_mobiledet @ 320, tflite on CPU  13.1 ms/frame, ~219% CPU
      #
      # i.e. a far larger model at four times the input area, and it is still
      # ~40% faster while costing no CPU at all.
      #
      # A second detector (onnx2) is possible if one cannot keep up, but one is
      # sized correctly here: 7.9 ms serves ~126 inferences/sec against a
      # current fleet demand of ~50/sec, and that demand should fall sharply
      # once detections stop flapping.
      detectors.onnx1.type = "onnx";

      # ── Model ───────────────────────────────────────────────────────────
      #
      # width/height MUST match the size the ONNX was exported at. The
      # derivation asserts its own graph really declares 640x640 in an
      # installCheckPhase, so the two cannot silently diverge.
      #
      # input_tensor/input_dtype are what the YOLO family expects: NCHW and
      # float, as opposed to the NHWC uint8 the tflite path used. Getting these
      # wrong does not error -- it feeds the model transposed or misscaled
      # garbage and yields a detector that runs and finds nothing.
      #
      # THE LABELMAP IS THE DANGEROUS PART. YOLOv9 emits 80-class COCO;
      # Frigate's bundled labelmap.txt is the 91-class map, and the two agree
      # only up to index 10 before diverging. Pairing this model with the stock
      # map produces a detector that runs perfectly and is confidently wrong
      # about every label past `traffic light` -- the exact hazard called out in
      # ../../../modules/monitoring/master/alert-rules/frigate-alerts.yaml.
      # frigate-model.nix therefore GENERATES the labelmap from data/coco.yaml
      # in the same pinned checkout that produced the weights, so the indices
      # are right by construction rather than by a matching filename.
      model = {
        model_type = "yolo-generic";
        width = 640;
        height = 640;
        input_tensor = "nchw";
        input_dtype = "float";
        path = "${detectorModel}/yolov9-s-640.onnx";
        labelmap_path = "${detectorModel}/labelmap.txt";
      };

      # Detection is OFF by default in Frigate 0.17.
      #
      # `DetectConfig.enabled` defaults to False, so setting only width/height/
      # fps per camera -- which looks like a complete detect block -- yields
      # cameras that decode their substream and then throw every frame away.
      # Confirmed via /api/stats: every camera reported
      #
      #   "camera_fps": 5.1, "process_fps": 5.1, "detection_fps": 0.0,
      #   "detection_enabled": false
      #
      # i.e. full frame ingest, zero inference. Set once at the top level so it
      # applies to every camera rather than being repeated (and forgotten) in
      # each per-camera block.
      detect.enabled = true;

      # ── Retention ───────────────────────────────────────────────────────
      #
      # Tiered:
      #
      #   * continuous -- every segment, detected or not. COMPUTED from the
      #     camera inventory's dailyGB against the disk (see `storage` above):
      #     12 days with the seven cameras as measured 2026-12-11.
      #   * alerts     30 days -- person/car, the events actually worth
      #     keeping.
      #   * detections 14 days -- everything the detector fired on.
      #
      # Frigate expires the oldest segments itself rather than filling the
      # disk, but its emergency cleanup ignores tiers, so the budget keeps well
      # clear of it rather than leaning on it. Raising alerts/detections past
      # 30 days invalidates `storage.eventFootageGB`.
      #
      # Measured, not estimated. The first sizing took each Hikvision at
      # 7.9 Mbps from a 20s sample (~539 GB/day); they are VBR and a static
      # indoor scene averages far less. Bitrate is the camera's setting, not
      # Frigate's: 2026-11-27..29 the indoor Hikvisions ran with H.264+ off at
      # their 16 Mbps cap, ~750 GB/day in total, and filled the disk to 85%.
      # A camera whose encoder settings change needs its dailyGB re-measured.
      record = {
        enabled = true;
        continuous.days = continuousDays;
        alerts.retain.days = 30;
        detections.retain.days = 14;
      };

      # ── Objects ─────────────────────────────────────────────────────────
      #
      # Every label here must exist in the ACTIVE MODEL'S labelmap, which is now
      # the 80-class COCO map generated by ./frigate-model.nix from the same
      # checkout the weights came from. This list is coupled to the model:
      # swapping the detector swaps the labelmap.
      #
      # `truck` is new here and is a direct consequence of that swap. The
      # previous 91-class map had no truck class at all, so delivery vans and
      # pickups were classified as `car` and a truck entry would silently never
      # have matched. The 80-class map has it at index 7.
      #
      # COST OF EACH ADDITION. Tracking more classes does NOT make an
      # individual inference more expensive -- the model already emits all 90
      # classes and this list only filters them. It costs CPU indirectly:
      # every tracked object gets its own detector region every frame, so more
      # matched classes means more regions, which is the same mechanism
      # currently pinning the two Reolinks at ~200%. It also costs disk, since
      # every extra event is retained footage.
      #
      # Pets were deliberately excluded when this was first written, on the
      # grounds that they multiply indoor events on the kitchen and living-room
      # cameras. That is still true and is accepted here as the price of
      # actually recording the dog; if indoor event volume becomes a problem,
      # dog/cat are the first things to drop.
      #
      # DELIBERATELY NOT TRACKED, despite being in the labelmap:
      #
      #   bird                  Constant outdoor false triggers, which is the
      #                         exact failure mode being fought elsewhere in
      #                         this file.
      #   umbrella, backpack,   Only ever co-occur with a person who is already
      #   handbag, suitcase     tracked, so they add regions and events without
      #                         adding information. `backpack`/`suitcase` are
      #                         tempting for porch-piracy detection, but the
      #                         courier logos in DEFAULT_ATTRIBUTE_LABEL_MAP
      #                         (amazon, fedex, dhl, ups, ...) already attach to
      #                         the parent person/car as ATTRIBUTES and cannot
      #                         be tracked as objects here anyway.
      #
      # RETENTION INTERACTION: review.alerts.labels is [person, car], so only
      # those two produce 30-day alerts. Everything added below lands in the
      # 14-day detections tier instead. That is deliberate -- promoting pets or
      # bicycles to alerts would inflate the 30-day tier.
      objects = {
        track = [
          "person"
          "car"
          "truck"
          "motorcycle"
          "bicycle"
          "bus"
          "dog"
          "cat"
        ];

        # ── car confidence calibration ──────────────────────────────────────
        #
        # NOT a workaround for a weak model. An earlier version of this line
        # was exactly that, and was removed when the detector moved to YOLOv9
        # on the assumption that a better model would make it unnecessary. That
        # assumption was tested and is FALSE, so it is back -- this time with
        # the measurements behind it.
        #
        # WHAT WAS MEASURED. The same doorbell frame, same preprocessing, run
        # outside Frigate against three detectors:
        #
        #   ssdlite_mobiledet 320 (tflite)   car 0.668
        #   yolov9-s 640 (current)           car 0.753
        #   yolov9-e 640 (57M params, 8x)    car 0.784
        #
        # Eight times the model buys 0.03. The car parked on the street is
        # ~110x48 px in a 640 input -- small, distant, and simply a ~0.75
        # object. No detector swap available here reaches 0.9.
        #
        # WHY THAT MATTERS. FilterConfig.threshold (0.7 by default) is the
        # AVERAGE confidence required for an object to be counted, not a
        # per-frame floor -- that is min_score, left at its 0.5 default. With
        # per-event scores observed between 0.504 and 0.70, the running average
        # sits just under 0.7, so the object is counted, dropped and
        # re-acquired forever. Never holding a stable track means it never
        # reaches `stationary`, so it never falls back to the cheap 50-frame
        # re-check and instead draws a fresh detector region every frame. That
        # churn is what pins the two outdoor camera processes near 280%.
        #
        # 0.6 rather than 0.65: the observed floor is 0.504, so 0.65 leaves
        # almost no margin and would keep flapping on the low samples. 0.6 sits
        # below the running average with room to spare while staying above
        # min_score, so the two still compose.
        #
        # The cost is real and accepted: a lower average-confidence bar means
        # more marginal car detections are believed. On outdoor cameras whose
        # job is noticing vehicles, a false car is far cheaper than a vehicle
        # that is never tracked because its score hovers under an arbitrary
        # default.
        #
        # Only `car` is calibrated. person scores 0.70-0.82 here and needs no
        # help; the other tracked classes have no measurements yet, and a
        # blanket lowering would be guesswork of exactly the kind this comment
        # exists to replace.
        filters.car.threshold = 0.6;
      };

      snapshots.enabled = true;

      # Per-camera config, generated from the inventory above.
      cameras = lib.mapAttrs mkCamera cameras;
    };
  };

  assertions = [
    {
      assertion = continuousDays >= storage.minContinuousDays;
      message =
        "nvrhub frigate: the cameras record ${toString fleetDailyGB} GB/day, which leaves "
        + "${toString continuousDays} days of continuous recording (minimum "
        + "${toString storage.minContinuousDays}) within ${toString storage.targetPercent}% "
        + "of the ${toString storage.diskGB} GB media disk. Lower a camera's bitrate, "
        + "drop a camera, or lower storage.minContinuousDays deliberately.";
    }
  ];

  systemd.services.frigate = {
    # Do not start the recorder unless the media disk is actually mounted.
    #
    # The /var/lib/frigate mount is `nofail` so a dead disk cannot strand this
    # headless box in an emergency shell. The consequence is that without this
    # guard Frigate would start regardless, StateDirectory= would CREATE
    # /var/lib/frigate on the root filesystem, and the fleet's ~200+ GB/day would
    # fill the 465 GB root disk in about two days -- then mounting the media disk
    # later would hide that footage without deleting it.
    #
    # With this, the host always boots and stays monitored while the recorder
    # declines to run in a state where it would do damage.
    unitConfig.RequiresMountsFor = "/var/lib/frigate";

    serviceConfig = {
      # ── Shutdown: SIGTERM the main process only ───────────────────────────
      #
      # Frigate is written to run under s6 in Docker, where only the main
      # process receives SIGTERM and FrigateApp.stop() (app.py) then shuts the
      # children down itself, in order: detectors, queues, recorder, review,
      # DB, and finally the multiprocessing Manager that backs logging and
      # shared state.
      #
      # systemd's default KillMode=control-group instead SIGTERMs all ~40
      # processes in the cgroup at once. The Manager server dies with them, so
      # the very first thing stop() does -- logger.info("Stopping...") --
      # already hits BrokenPipeError, and stop() then waits on children and
      # queues that no longer exist until TimeoutStopSec expires and
      # everything is SIGKILLed. Every stop in the journal took exactly the
      # 90s timeout, and a SIGKILL also skips stop()'s own cleanup (closing
      # open events/reviews, flushing the DB).
      #
      # `mixed` sends SIGTERM to the main process alone and SIGKILL to
      # whatever is left once it exits, which is the s6 behaviour. Measured
      # on this host with a runtime drop-in: stop() ran to completion
      # ("Detection queue closed" ... "Timeline queue closed") and the unit
      # stopped in 5.5s with `Deactivated successfully`. The leftovers it
      # reaps are the ffmpeg children, whose half-written cache segments are
      # discarded by the module's clear-cache ExecStartPre anyway.
      KillMode = "mixed";

      # ── Credentials ───────────────────────────────────────────────────────
      #
      # The camera username/password are shared across every camera and
      # live in sops. LoadCredential= hands the decrypted files to the unit;
      # Frigate reads $CREDENTIALS_DIRECTORY and substitutes the {FRIGATE_*}
      # placeholders.
      #
      # The credential names MUST be exactly the placeholder names -- Frigate
      # keys its substitution map on the FILENAME, and only considers files
      # whose name starts with FRIGATE_.
      LoadCredential = [
        "FRIGATE_CAMERA_USER:${config.sops.secrets."cameras/username".path}"
        "FRIGATE_CAMERA_PASSWORD:${config.sops.secrets."cameras/password".path}"
        "FRIGATE_MQTT_PASSWORD:${config.sops.secrets."home-assistant/mqtt/frigate".path}"
      ];

      # Drop stale per-camera shared-memory segments before starting.
      #
      # Frigate creates every one of its /dev/shm segments under
      # `except FileExistsError: pass` (util/image.py:842-850) and never
      # resizes or removes one. /dev/shm also survives a service restart:
      # PrivateTmp= does not cover it, and Frigate uses "untracked" shared
      # memory deliberately so segments outlive a crash.
      #
      # So any segment whose SIZE is derived from config outlives the config
      # change that sized it, and the next start silently attaches to the old
      # one. There are two independent families, both affected:
      #
      #   /dev/shm/<camera>          detector input, sized
      #                              model.width * model.height * 3
      #   /dev/shm/out-<camera>      detection output, fixed 20 * 6 * 4
      #   /dev/shm/<camera>_frameN   frame ring buffers, sized
      #                              detect.height * 3/2 * detect.width
      #                              (camera/maintainer.py:156-157)
      #
      # The failure is the same either way: a camera process dies with
      #
      #   TypeError: buffer is too small for requested array
      #
      # while the service still reports active and keeps recording. Observed
      # here on the MODEL family switching 320x320 -> 416x416: every one of the
      # segments stayed 307200 bytes from the previous generation and every
      # camera process crashed on startup. It cost a live debugging session.
      #
      # This is exactly why the tflite -> YOLOv9 switch is safe to deploy: that
      # change takes the model family from 320x320x3 (307,200 bytes) to
      # 640x640x3 (1,228,800 bytes), a 4x resize of every per-camera segment,
      # which is precisely the situation that broke before. The loop below
      # clears them, so the new generation allocates at the new size.
      #
      # The frameN family used to be left alone here, on the reasoning that it
      # is sized from the camera's own detect resolution rather than the
      # model's and so is not disturbed by model changes. That is true and also
      # beside the point -- it just moves the trigger from "change the detector
      # model" to "change any camera's detect width/height", which is an
      # equally ordinary edit to this file. Leaving it out made the detect
      # geometry in the inventory above quietly load-bearing: correct only for
      # as long as nobody touched it. Both families are cleared now, so detect
      # resolution is a freely editable number again.
      #
      # Still not a blunt "wipe /dev/shm": every path is derived from a known
      # camera name, so this cannot touch Frigate's other IPC. In particular
      # the `birdseye` segment (output/birdseye.py:801, created only when
      # birdseye.restream is on) is not per-camera and is not matched -- and
      # `<cam>_frame*` cannot cross-match a camera whose name is a prefix of
      # another, since the `_frame` infix has to match too.
      #
      # This APPENDS to the three ExecStartPre entries the upstream module
      # already defines (clear-cache, create-writable-config,
      # libavformat-major-version) -- verified by evaluating the merged list,
      # since replacing them would break config generation entirely.
      #
      # Safe to run unconditionally: the segments are pure IPC scratch space,
      # recreated on start, and the service is stopped when this executes.
      #
      # The trailing glob is unquoted on purpose, and it relies on BASH's
      # unmatched-glob behaviour: with no match, bash passes the literal
      # `<cam>_frame*` through and `rm -f` ignores it, so this exits 0 on a
      # fresh boot where no segment exists yet. That matters because a failing
      # ExecStartPre aborts the unit start entirely. pkgs.writeShellScript uses
      # runtimeShell, which is bash here -- do NOT port this loop to a shell
      # with zsh's nullglob-off semantics, where an unmatched glob is a fatal
      # error that would abort the command BEFORE the two quoted rm targets are
      # processed, silently reintroducing the stale-segment bug it fixes.
      ExecStartPre = [
        (pkgs.writeShellScript "frigate-clear-stale-shm" ''
          for cam in ${lib.escapeShellArgs (builtins.attrNames cameras)}; do
            rm -f "/dev/shm/$cam" "/dev/shm/out-$cam" "/dev/shm/$cam"_frame*
          done
        '')
      ];
    };
  };

  # restartUnits is set directly (rather than reusing mkContainerSecret from
  # modules/services/mk-container-secret.nix) because that helper hardcodes
  # `restartUnits = [ "docker-${containerName}.service" ]`, and nvrhub runs no
  # Docker containers -- Frigate is the native `services.frigate` module,
  # started as `systemd.services.frigate` (see LoadCredential= above). Pointing
  # restartUnits at a nonexistent docker-frigate.service would restart nothing
  # while looking fixed. Without restartUnits here at all, rotating the shared
  # camera credential and redeploying would leave Frigate's LoadCredential=
  # holding the stale password with no error and no restart -- the same
  # silent-stale-credential failure mode documented for the attic token at
  # modules/services/attic/attic_server.nix:36-40.
  sops.secrets = {
    "cameras/username" = {
      sopsFile = ../../../modules/secrets/home-automation/nvr.yaml;
      restartUnits = [ "frigate.service" ];
    };
    "cameras/password" = {
      sopsFile = ../../../modules/secrets/home-automation/nvr.yaml;
      restartUnits = [ "frigate.service" ];
    };
    "home-assistant/mqtt/frigate" = {
      sopsFile = ../../../modules/secrets/home-automation/nvr.yaml;
      restartUnits = [ "frigate.service" ];
    };
  };

  # Expose Frigate's Prometheus metrics to the monitoring master.
  #
  # Frigate serves a native /api/metrics endpoint (frigate_camera_fps,
  # frigate_detection_fps, frigate_detector_inference_speed_seconds,
  # frigate_storage_*, ...), which the alert rules in
  # ../../../modules/monitoring/master/alert-rules/frigate-alerts.yaml consume.
  #
  # WHY THIS NEEDS A DEDICATED VHOST
  #
  # /api/metrics requires authentication INSIDE Frigate, not merely in nginx.
  # In frigate/api/app.py the route is declared
  #
  #     @router.get("/metrics", dependencies=[Depends(allow_any_authenticated())])
  #
  # and allow_any_authenticated() raises 401 unless a `remote-user` request
  # header is present, with no config option to exempt it. Three earlier attempts
  # failed, and each failure is worth recording so it is not repeated:
  #
  #   1. A location that BYPASSED nginx's auth_request. Cannot work: skipping the
  #      subrequest guarantees `remote-user` is absent, so Frigate 401s.
  #      Confirmed by curling Frigate's own port directly -- also 401. nginx is
  #      not the gatekeeper; Frigate is.
  #   2. Keeping auth_request but overriding X-Server-Port to 5000 in the /auth
  #      location, to reach Frigate's internal-port escape hatch:
  #
  #        # dont require auth if the request is on the internal port
  #        if int(request.headers.get("x-server-port", default=0)) == 5000:
  #            success_response.headers["remote-user"] = "anonymous"
  #
  #      The mechanism is real (verified: X-Server-Port 5000 -> 202 with
  #      remote-user: anonymous; 80 -> 401) but the override could not be made to
  #      stick, because the upstream module already sets `proxy_set_header
  #      X-Server-Port $server_port` in that same location and nginx honours the
  #      FIRST of duplicate proxy_set_header directives.
  #   3. A bare socat TCP relay from the LAN to 127.0.0.1:5000. It worked for
  #      metrics, and that was the problem: Frigate's escape hatch is scoped to
  #      the PORT, not to a path, so republishing that port republished the whole
  #      authenticated API. Verified from sdrhub while it was deployed --
  #      /api/config, /api/events, /api/version and /api/<camera>/latest.jpg all
  #      returned 200 to an unauthenticated LAN client. Camera credentials were
  #      redacted by Frigate (rtsp://*:*@...), so nothing secret leaked, but live
  #      snapshots and the event/recording API were readable by any LAN host.
  #      Caught in review on PR #2191.
  #
  # The upstream module gives this vhost a `listen 127.0.0.1:5000` (added for
  # nixpkgs#370349, "Frigate wants to connect on 127.0.0.1:5000 for
  # unauthenticated requests"), and on that listener $server_port genuinely IS
  # 5000, so the module's own unmodified /auth location takes the anonymous
  # branch. Verified: `curl 127.0.0.1:5000/api/metrics` -> 200 with 231 frigate_*
  # series, while the same path on :80 -> 401.
  #
  # So the fix is a separate nginx server on :9634 that proxies EXACTLY ONE PATH
  # to that listener. The upstream connection still arrives on :5000, so the
  # anonymous branch still applies, but nothing other than /api/metrics is
  # routable -- there is no location for anything else, so every other path gets
  # 404 from this vhost rather than being forwarded. That is what makes the
  # port-scoped bypass safe to expose.
  services.nginx.virtualHosts."frigate-metrics" = {
    listen = [
      {
        addr = "0.0.0.0";
        port = 9634;
      }
      # Prometheus targets the hostname nvrhub.local, and mDNS / the AdGuard
      # rewrite may answer with an AAAA record, so the scrape can arrive over
      # IPv6. An IPv4-only listener would fail those scrapes intermittently
      # rather than obviously. Raised in review on PR #2191.
      {
        addr = "[::]";
        port = 9634;
      }
    ];

    # Only this one path exists on this server. No `/`, no prefix match, no
    # fallthrough: an exact-match location and nothing else, so the whole rest
    # of Frigate's API is unroutable here by construction rather than by an
    # allow/deny list that could be edited wrong later.
    locations."= /api/metrics" = {
      # Proxying to the module's 127.0.0.1:5000 listener rather than to Frigate
      # (127.0.0.1:5001) is load-bearing: it is that hop which makes
      # $server_port 5000 inside the /auth subrequest, which is what yields
      # remote-user: anonymous. Pointing this at :5001 directly would 401.
      proxyPass = "http://127.0.0.1:5000/api/metrics";
      recommendedProxySettings = true;
      extraConfig = ''
        allow 192.168.31.0/24;
        allow 127.0.0.1/32;
        deny all;

        access_log off;
      '';
    };
  };

  # 80 and 443 are opened by ./nginx.nix, which owns the UI's TLS vhost and the
  # redirect from the old plaintext name. Only the metrics port belongs to this
  # file, because the vhost behind it is defined here.
  networking.firewall.allowedTCPPorts = [
    9634 # nginx frigate-metrics vhost (/api/metrics only) -> Prometheus
  ];
}
