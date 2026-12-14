Generated test media, not user content.

silent.mp4: two seconds of generated H.264 frames, no audio.
tone-video.mp4: the same video with a generated 440 Hz stereo tone encoded as AAC.
tone-mpeg1.mpeg and tone-mpeg2.mpg: 1.6 seconds of generated 64×64 test patterns with MP2 tones in MPEG program streams.

tone-mp3-cover.mpeg: the CatLive Click.mp3 with an ID3 tag holding a 1×1 PNG cover, saved as .mpeg (like audio shared by WhatsApp). It must import as audio, not video.

seek-attacks.m4a and seek-attacks.opus: six seconds of generated 48 kHz stereo audio, with distinct sweeps and a short transient every 6000 samples. Encoded as AAC and Opus.

Regenerate the video fixtures on macOS with:
swift generate.swift <output directory>

The Windows self-test checks native metadata, embedded audio decoding, backward and forward seeking, and sample alignment.
