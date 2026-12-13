# Server Sing / Music Haptics

For phones that cannot run the separator locally. The phone uploads one
downloaded song, the server separates it in the background, and the phone
streams the finished stems back. The same job also produces Music Haptics
events (levels + taps) analyzed from the mix on the server.

## Enable (server operator)

1. Install ffmpeg on the host (`apt install ffmpeg`), or set
   `YTMU_FFMPEG` to a binary path.
2. Point `YTMU_SING_SEPARATOR_CMD` at a separator that reads `{input}`
   (stereo WAV, 44.1 kHz) and writes `{vocals}` and `{instrumental}` WAVs.
   Example with demucs (two-stems mode writes vocal/no-vocal files):

   ```sh
   #!/bin/sh
   # args: input vocals instrumental  (after placeholder substitution)
   python3 -m demucs -n htdemucs_ft --two-stems vocals -o /tmp/demucs-out "$1"
   cp /tmp/demucs-out/htdemucs_ft/"$(basename "$1" .wav)"/vocals.wav "$2"
   cp /tmp/demucs-out/htdemucs_ft/"$(basename "$1" .wav)"/no_vocals.wav "$3"
   ```

   Any command with the same contract works (UVR CLI, a future ONNX
   runner, ...). Output WAVs must match the input length and sample rate.
3. In the dashboard App tab, set `sing.server_enabled` to true. It is off
   by default; with it off every `/api/sing/*` route returns 404.
4. Deploy/restart the server so `routes_sing` is imported.

## Client side

Sing and Music Haptics both gain a `This iPhone | Server` processing
switch (Sing stays behind the Debug unlock). Choosing Server and tapping
**Prepare on server**:

- requires a downloaded (or key-captured) song and a paired debug device
  token — upload and status calls carry `X-YTMU-Debug-Token`;
- converts the song to AAC on-device (decode only, cheap), uploads it,
  and polls `GET /api/sing/jobs/<vid>` until ready;
- stores the signed stem URLs on-device. They expire after one hour;
  prepare again to refresh.

Jobs run one at a time on the server (`database/sing/<vid>/<fingerprint>/`,
registry in `database/sing_jobs.json`). Uploads are capped at 25 MB and
15 minutes by default (`YTMU_SING_MAX_BYTES`, `YTMU_SING_MAX_DURATION_S`).
The server keeps **no cache**: once the phone reports it downloaded both
stems (`POST /api/sing/jobs/<vid>/done`), the job files and registry row
are deleted, and a job nobody fetches is swept after
`YTMU_SING_RETENTION_S` (7 days). The uploaded source is deleted once
processing finishes. The phone caches the stems in its own Caches
directory (`YTMUSingServer/<vid>.<stem>.m4a`) and plays from there on
later visits; the signed remote URLs are only used for a fresh job.

## Playback

- **Sing (server)**: when the selected mode is not Normal and a ready stem
  exists, the original player is paused, confirmed by a stable position,
  and one AVPlayer streams the stem from the same position. Seeks and a
  play press on the original realign the stem; Normal resumes the
  original. States are logged to the `sing` debug source.
- **Music Haptics (server)**: `haptics.json` (0.1 s levels + onset taps)
  is scheduled against the song position in 10-second haptic segments;
  the local chunk pipeline stands down for that track.

ISRC is unchanged by this feature: playback ISRC, then Playgeet /
Soundcharts by video ID, then MusicBrainz ranking on the client.
