#!/bin/bash
# Audio smoke test: builds synthetic audio (never real recordings) and runs every preset and format through featherpix-cli.
# Usage: tests/audio-smoke.sh "build/Featherpix.app"   (runs in CI; locally the CEO can run it too)
set -euo pipefail
APP="${1:?usage: audio-smoke.sh path/to/Featherpix.app}"
CLI="$APP/Contents/Resources/bin/featherpix-cli"
FF="$APP/Contents/Resources/bin/ffmpeg"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/featherpix-audio-smoke.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
fail() { echo "AUDIO SMOKE FAIL: $*"; exit 1; }

# A quiet "voice-like" stereo WAV (≈ −30 LUFS, 8 s), a near-silent one, and the same sound as M4A and FLAC.
python3 -I - "$WORK" <<'PY'
import sys, wave, struct, math, random
d = sys.argv[1]
def write(name, seconds, amp, ch=2, rate=44100):
    random.seed(1)
    w = wave.open(f"{d}/{name}", "wb"); w.setnchannels(ch); w.setsampwidth(2); w.setframerate(rate)
    frames = bytearray()
    for n in range(int(seconds * rate)):
        t = n / rate
        env = 0.5 + 0.5 * math.sin(2 * math.pi * 3 * t)          # syllable-like swell
        s = amp * env * (0.6 * math.sin(2 * math.pi * 220 * t) + 0.3 * math.sin(2 * math.pi * 660 * t) + 0.1 * (random.random() * 2 - 1))
        v = int(max(-1, min(1, s)) * 32767)
        frames += struct.pack("<h", v) * ch
    w.writeframes(bytes(frames)); w.close()
write("talk.wav", 8, 0.05)
write("hush.wav", 3, 0.00001)
write("blip.wav", 0.2, 0.3)
# Stereo with the right channel dead (a lavalier on one side): voice must still reach −16 LUFS once mono.
random.seed(2)
w = wave.open(f"{d}/oneside.wav", "wb"); w.setnchannels(2); w.setsampwidth(2); w.setframerate(44100)
fr = bytearray()
for n in range(8 * 44100):
    t = n / 44100
    s = 0.05 * (0.5 + 0.5 * math.sin(2 * math.pi * 3 * t)) * math.sin(2 * math.pi * 220 * t)
    fr += struct.pack("<hh", int(s * 32767), 0)
w.writeframes(bytes(fr)); w.close()
write("long.wav", 300, 0.05, ch=1)
PY
afconvert -f m4af -d aac -b 192000 "$WORK/talk.wav" "$WORK/talk.m4a"
afconvert -f flac -d flac "$WORK/talk.wav" "$WORK/song.flac"
swiftc -swift-version 5 -O "$ROOT/tests/make-test-video.swift" -o "$WORK/mkvid" 2>/dev/null
"$WORK/mkvid" "$WORK/clip.mp4" 3 640 360 >/dev/null
"$WORK/mkvid" "$WORK/silent.m4v" 2 640 360 --no-audio >/dev/null
printf 'not audio' > "$WORK/broken.mp3"
orig_sum=$(shasum "$WORK/talk.wav" | cut -d' ' -f1)

probe() { "$FF" -hide_banner -f "$2" -i "file:$1" 2>&1 || true; }
decodes() { "$FF" -nostdin -hide_banner -loglevel error -f "$2" -i "file:$1" -c:a pcm_s16le -f null - || fail "$1 does not decode"; }
lufs() { "$FF" -nostdin -hide_banner -f "$2" -i "file:$1" -af loudnorm=print_format=json -f null - 2>&1 \
          | sed -n 's/.*"input_i" : "\(.*\)".*/\1/p' | tail -1; }
near() { python3 -I -c "import sys; sys.exit(0 if abs(float('$1') - ($2)) <= $3 else 1)" || fail "$4: $1 LUFS, expected $2 ± $3"; }

echo "• the bundled ffmpeg has the audio encoders and stays LGPL"
"$FF" -hide_banner -L 2>/dev/null | grep -q "Lesser General Public License" || fail "bundled ffmpeg is not LGPL"
if "$FF" -hide_banner -buildconf 2>/dev/null | grep -q -- "--enable-gpl"; then fail "bundled ffmpeg has GPL parts"; fi
for enc in libmp3lame libopus flac; do "$FF" -hide_banner -encoders 2>/dev/null | grep -q " $enc " || fail "ffmpeg lacks encoder $enc"; done
"$FF" -hide_banner -filters 2>/dev/null | grep -q " loudnorm " || fail "ffmpeg lacks loudnorm"

echo "• voice → MP3: mono, normalised to −16 LUFS"
"$CLI" audio -p voice -f mp3 --keep-larger "$WORK/talk.wav" | tee "$WORK/v.log"
[ -s "$WORK/talk-voice.mp3" ] || fail "voice mp3 missing"
decodes "$WORK/talk-voice.mp3" mp3
probe "$WORK/talk-voice.mp3" mp3 | grep -q "Audio: mp3.*mono" || fail "voice mp3 is not mono mp3"
near "$(lufs "$WORK/talk-voice.mp3" mp3)" -16 1.5 "voice loudness"
grep -q "LUFS" "$WORK/v.log" || fail "result line does not say the level"

echo "• music → Opus: stereo, 48 kHz, −14 LUFS"
"$CLI" audio -p music -f opus --keep-larger "$WORK/talk.m4a" | tee "$WORK/m.log"
[ -s "$WORK/talk-music.opus" ] || fail "music opus missing"
decodes "$WORK/talk-music.opus" ogg
probe "$WORK/talk-music.opus" ogg | grep -q "Audio: opus, 48000 Hz, stereo" || fail "music opus is not 48 kHz stereo opus"
near "$(lufs "$WORK/talk-music.opus" ogg)" -14 1.5 "music loudness"

echo "• music → AAC (.m4a, macOS encoder)"
"$CLI" audio -p music -f aac --keep-larger "$WORK/song.flac" | tee "$WORK/a.log"
[ -s "$WORK/song-music.m4a" ] || fail "aac missing"
afinfo "$WORK/song-music.m4a" | grep -q "aac" || fail "m4a is not AAC"

echo "• max → FLAC: lossless, level untouched"
"$CLI" audio -p max -f flac --keep-larger "$WORK/talk.wav" | tee "$WORK/f.log"
[ -s "$WORK/talk-max.flac" ] || fail "flac missing"
decodes "$WORK/talk-max.flac" flac
grep -q "original level\|volumen original" "$WORK/f.log" || fail "max normalised without being asked"
near "$(lufs "$WORK/talk-max.flac" flac)" "$(lufs "$WORK/talk.wav" wav)" 0.5 "flac changed the level"

echo "• voice from a one-sided stereo recording still lands on −16 LUFS (every format)"
for f in mp3 opus flac; do
  "$CLI" audio -p voice -f $f --keep-larger -o "$WORK/one" "$WORK/oneside.wav" >/dev/null || fail "oneside $f failed"
done
near "$(lufs "$WORK/one/oneside-voice.mp3" mp3)" -16 1.5 "one-sided mp3"
near "$(lufs "$WORK/one/oneside-voice.opus" ogg)" -16 1.5 "one-sided opus"
near "$(lufs "$WORK/one/oneside-voice.flac" flac)" -16 1.5 "one-sided flac"

echo "• a clip too short to measure says so (not 'silence')"
"$CLI" audio -p voice --keep-larger "$WORK/blip.wav" | tee "$WORK/blip.log"
grep -q "too short to measure\|demasiado corto para medir" "$WORK/blip.log" || fail "short clip mislabelled"

echo "• AAC result decodes completely"
afconvert -f WAVE -d LEI16 "$WORK/song-music.m4a" "$WORK/aac-check.wav" || fail "aac does not decode"

echo "• a folder is accepted by the CLI (one level, audio only)"
mkdir -p "$WORK/folder"; cp "$WORK/talk.wav" "$WORK/talk.m4a" "$WORK/folder/"; cp "$WORK/clip.mp4" "$WORK/folder/"
"$CLI" audio --keep-larger -o "$WORK/fout" "$WORK/folder" | tee "$WORK/folder.log"
[ -s "$WORK/fout/talk-voice.mp3" ] && [ -s "$WORK/fout/talk-voice (2).mp3" ] || fail "folder inputs not converted"
[ ! -e "$WORK/fout/clip-voice.mp3" ] || fail "folder pulled in a video"

echo "• killed mid-way (SIGTERM, Ctrl-C): no working files left"
for sig in TERM INT; do
  "$CLI" audio -p music -f flac --keep-larger -o "$WORK/kill" "$WORK/long.wav" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 1 100); do ls -A "$WORK/kill" 2>/dev/null | grep -q '^\.featherpix-' && break; sleep 0.05; done
  kill -$sig $pid; wait $pid 2>/dev/null || true
  sleep 0.5
  ls -A "$WORK/kill" 2>/dev/null | grep -q '^\.featherpix-' && fail "SIG$sig left working files"
  pgrep -f "featherpix-audio-smoke.*/kill/" >/dev/null && fail "SIG$sig left ffmpeg running"
done

echo "• the audio track of a video"
"$CLI" audio -p voice -f mp3 --keep-larger "$WORK/clip.mp4" | tee "$WORK/vid.log"
[ -s "$WORK/clip-voice.mp3" ] || fail "audio from video missing"

echo "• a video without sound must fail cleanly"
if "$CLI" audio "$WORK/silent.m4v" > "$WORK/nosound.log" 2>&1; then fail "silent video reported success"; fi
grep -q "no audio track" "$WORK/nosound.log" || fail "silent video not explained"

echo "• near silence is not blown up"
"$CLI" audio -p voice --keep-larger "$WORK/hush.wav" | tee "$WORK/hush.log"
grep -q "sin normalizar\|not normalised" "$WORK/hush.log" || fail "near silence was normalised"

echo "• broken file must fail, not crash"
if "$CLI" audio "$WORK/broken.mp3" > "$WORK/broken.log" 2>&1; then fail "broken file reported success"; fi
grep -q FAIL "$WORK/broken.log" || fail "broken file not reported"

echo "• hostile names, output folder, name clash, original untouched"
H="$WORK/hostile"; mkdir -p "$H"
cp "$WORK/talk.wav" "$H/-x \$(touch PWNED).wav"
cp "$WORK/talk.wav" "$H/a:b|concat:c.wav"
"$CLI" audio --keep-larger -o "$H/out" -- "$H/-x \$(touch PWNED).wav" "$H/a:b|concat:c.wav" >/dev/null || fail "hostile names failed"
[ -s "$H/out/-x \$(touch PWNED)-voice.mp3" ] && [ -s "$H/out/a:b|concat:c-voice.mp3" ] || fail "hostile-name outputs missing"
[ ! -e PWNED ] && [ ! -e "$H/PWNED" ] && [ ! -e "$H/out/PWNED" ] || fail "a file name was executed"
"$CLI" audio -p voice -f mp3 --keep-larger "$WORK/talk.wav" >/dev/null
[ -s "$WORK/talk-voice (2).mp3" ] || fail "clash not handled"
[ "$(shasum "$WORK/talk.wav" | cut -d' ' -f1)" = "$orig_sum" ] || fail "original modified"
ls -a "$WORK" "$H/out" | grep -q '^\.featherpix-' && fail "temporary files left behind"

echo "• not smaller → nothing written (MP3 of an MP3 at a higher rate)"
"$CLI" audio -p max -f mp3 "$WORK/talk-voice.mp3" | tee "$WORK/ns.log"
grep -q "^kept" "$WORK/ns.log" || fail "larger result was not refused"
[ ! -e "$WORK/talk-voice-max.mp3" ] || fail "larger result was written"

echo "AUDIO SMOKE OK"
