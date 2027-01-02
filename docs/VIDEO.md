# Video playback

Intro and cutscene video use the engine's own format: a container (`.vev`),
a lossless codec, an encoder that builds a file from frames the game draws or
renders, and a player whose picture follows the audio stream's clock, so
sound and picture stay in step. No library is added.

**Standard codecs are not supported.** H.264, VP9 and AV1 cannot be read:
no decoder ships with the pinned toolchain, and none is bundled. Filmed
footage would have to be converted to `.vev`, and `.vev` is lossless, so
large for camera video. See [Gaps](#gaps).

Files:
- `src/core/video.odin`: the format, the encoder and the player.
- `tests/test_video.odin`: its tests.
- `examples/rhythm/intro.odin`: the rhythm starter's intro.

## The format

Little-endian throughout.

| Part | Content |
|---|---|
| header | `"VEV1"`, u32 version (1), u16 width, u16 height, u32 fps numerator, u32 fps denominator, u32 frames, u32 key interval, u32 audio rate, u32 audio samples |
| index | per frame: u32 offset, u32 size (seeking without a scan) |
| audio | mono i16 samples (any rate; the stream resamples) |
| frames | each frame is the RGB difference to the frame before, in wrapping bytes. Every key interval, a key frame stores the difference to black. Stored as byte runs: a control byte `c < 128` means `c + 1` zero bytes; `c >= 128` means `c - 127` literal bytes follow |
| trailer | u32 FNV-1a of everything before it |

`video_open` checks the magic, version, sizes, the index against the file,
and the checksum, so a damaged or cut file is refused rather than played.

The codec is lossless: a decoded frame is the encoded one, byte for byte.
Parts of the picture that do not change cost a byte per 128 bytes, so it
suits generated intros, UI captures, pixel art and rendered scenes with a
still camera. The rhythm intro (400 x 240, 60 frames, rings growing over a
still background) is 17 % of its raw RGB size. A moving camera over
detailed texture compresses poorly.

## Encoder

```odin
enc: ve.Video_Encoder
ve.video_encoder_init(&enc, 400, 240, fps_num = 30, fps_den = 1, key_interval = 15)
for k in 0 ..< frames {
    draw_frame(k, rgba)                      // RGBA8, width * height * 4 (a pitch can be given)
    ve.video_encoder_frame(&enc, rgba)
}
ve.video_encoder_audio(&enc, pcm, 44100)     // mono i16, optional
data := ve.video_encoder_finish(&enc)        // the file's bytes; os.write_entire_file to keep it
ve.video_encoder_destroy(&enc)
```

- **Frame sources.** Frames can come from code (as in the intro), from
  `SDL.RenderReadPixels` on a 2D frame, or from a 3D frame read back as the
  3D shots do.
- **Key interval.** It trades size for seek time: a seek decodes from the
  key frame before the target.

## Player

```odin
p: ve.Video_Player
if ve.video_player_open(&p, data, &stream, .Music, gain = 0.8) != .None { ... }  // the bytes stay yours
ve.video_player_play(&p)
// every frame:
if ve.video_player_update(&p) { ve.video_player_sdl_texture(&p, renderer, &tex) }
SDL.RenderCopy(renderer, tex, nil, &dst)
if p.done || skipped { ve.video_player_destroy(&p) }
```

- **Clock.** The sound plays as a voice on the `Audio_Stream`.
  `video_player_time` is the stream's clock (the samples mixed; smooth
  between device callbacks) minus the sample the video started on. Without a
  device the stream's virtual clock drives it the same way, which is how the
  checks run.
- **Sync.** `video_player_update` decodes up to the frame for that time, so
  the picture follows the sound. When the caller is slow, the frames passed
  over are decoded but not shown (`dropped`). The picture is never ahead of
  the sound, and trails it by less than one frame period.
- **Seeking.** `video_player_seek(t)` restarts the sound at that point; the
  next update decodes from the key frame before it. Frames decoded on the
  way are not counted as dropped.
- **Pause and resume.** `video_player_pause` / `video_player_play` stop and
  restart the sound voice; the picture holds while paused.
- **Pixels.** `p.rgba` (RGBA8) is the frame shown.
  `video_player_sdl_texture` uploads it to an SDL streaming texture. On the
  3D path, upload `p.rgba` to a GL texture and draw it with the UI.

## The rhythm starter's intro

Before the title, a two-second intro plays: four lights come on, one per beat
at the song's 120 BPM, while a rising chord plays. It is drawn by
`intro_draw` and encoded at start, so the starter ships no video file.

| Flag / input | What it does |
|---|---|
| any key, a click or a tap | skips the intro; the key that skipped does not also press Play |
| `--no-intro` | leaves the intro out |
| `--make-video FILE.vev` | writes the intro to a file and exits |
| `--video FILE.vev` | plays that file as the intro |
| `--shot out.bmp --view intro` | renders a frame mid-intro |

`rhythm --seed N` prints a `VIDEO` line after the `RHYTHM` line. It checks
that:
- every frame decodes back to the drawn frame exactly (60/60);
- the file written to disk reads back the same;
- played through on a session at 60 Hz, every shown frame is the frame for
  the sound voice's position. `max_av` is how far the picture trailed the
  sound at most; it stays under one frame (33 ms at 30 fps);
- the intro ends on the title page;
- a seek to 1.2 s shows the same pixels as playing through;
- a key press half way skips to the title without starting a round, even
  with the key still held.

```
VIDEO seed=1 frames=60 size=2969867 bytes (17.2% of raw RGB) lossless=60/60 played=60 dropped=0 max_av=16.7ms in 119 updates skip=true seek=true file=true OK
```

## Tests

`tests/test_video.odin` covers:
- **Lossless.** Exact frames across key frames, and a delta frame much
  smaller than a key frame.
- **Damaged files.** A cut file, a wrong magic and a flipped bit are each
  refused with their own error, and the sound reads back intact.
- **The player on a stream.** At 60 Hz the shown frame equals the sound
  position times the fps on every update. Pause holds the picture. Resume
  continues from the paused frame, five frames dropped after one update a
  quarter second late. A seek back shows the played-through pixels and
  drops nothing. A caller updating six times a second still lands on the
  sound's frame (nine more dropped). At the end the last frame stays and
  `done` is set.

## Gaps

- **No standard codecs.** H.264, VP9 and AV1 (and MP4, WebM and MKV) are not
  supported. A decoder for any of them is large work and none is in the
  toolchain. Video from other tools has to become a frame sequence and go
  through the encoder.
- **Lossless only.** There is no lossy mode, motion compensation or
  colour subsampling, so files are big for camera footage or moving
  cameras.
- **Mono 16-bit sound** in the file; there is no stereo track.
- **Sound sources pile up.** The player adds its sound to the stream as a
  source, and sources are not removed. Opening many videos in one session
  fills the stream's source table (`AUDIO_STREAM_MAX_SOURCES`).
- **Decoding cost.** Decoding is on the main thread, about one frame's
  worth of byte runs per frame, which is fine at the intro's size. Nothing
  is decoded ahead on a worker.
- **Wiring.** No 3D starter plays a video, and the cinematics sequencer
  does not export to `.vev` yet. Both are possible with the encoder as it
  is.
- **No subtitles or chapters.**
