#!/usr/bin/env python3
"""Usage: transcribe.py <meeting folder> [language]. Local only. Never deletes recording.mov."""
import difflib, json, os, re, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.expanduser("~/.local/bin/")
d = os.path.abspath(sys.argv[1]); lang = sys.argv[2] if len(sys.argv) > 2 else "auto"
P = lambda n: os.path.join(d, n)
src = P("recording.mov")
def run(*a): subprocess.run(a, check=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=sys.stderr)
def ff(*a): run(BIN + "ffmpeg", "-y", "-v", "error", "-nostdin", *a)
def probe(p, sel): return [float(x) for x in subprocess.check_output([BIN + "ffprobe", "-v", "error", "-select_streams", sel,
    "-show_entries", "stream=duration", "-of", "csv=p=0", p], text=True).replace(",", " ").split()]

def main():
    audio, vid = probe(src, "a"), probe(src, "v:0")
    n = len(audio); length = vid[0] if vid else max(audio)
    fix = "aresample=48000:async=1:first_pts=0"
    # Pad every track to full length, or the mix ends with the shortest one
    g = ";".join(f"[0:a:{i}]{fix},apad=whole_dur={length}[a{i}]" for i in range(n))
    g += ";" + "".join(f"[a{i}]" for i in range(n)) + f"amix=inputs={n}:duration=longest:normalize=0,alimiter=limit=0.95[m]"
    enc = ["-c:a", "aac", "-b:a", "160k", "-movflags", "+faststart"]
    if vid:
        ff("-i", src, "-filter_complex", g, "-map", "0:v:0", "-map", "[m]", "-c:v", "copy", *enc, P("video.mp4"))
        ff("-i", P("video.mp4"), "-vn", "-c:a", "copy", P("audio.m4a"))
    else:
        ff("-i", src, "-filter_complex", g, "-map", "[m]", *enc, P("audio.m4a"))
    got = probe(P("audio.m4a"), "a:0")[0]
    if abs(got - length) > 2: sys.exit(f"audio is {got:.0f}s but the recording is {length:.0f}s; recording.mov is kept")

    segs = []
    for i, who in list(enumerate(["Others", "You"]))[:n]:
        wav, out = P(f".track{i}.wav"), P(f".track{i}")
        ff("-i", src, "-map", f"0:a:{i}", "-af", f"{fix},highpass=f=60", "-ar", "16000", "-ac", "1", wav)
        vol = subprocess.run([BIN + "ffmpeg", "-nostdin", "-i", wav, "-af", "volumedetect,silencedetect=noise=-45dB:d=1", "-f", "null", "-"], capture_output=True, text=True).stderr
        begins = [float(x) for x in re.findall(r"silence_start: (-?[\d.]+)", vol)]
        ends = [float(x) for x in re.findall(r"silence_end: ([\d.]+)", vol)]
        quiet = list(zip(begins, ends + [1e9] * (len(begins) - len(ends))))
        m = re.search(r"max_volume: (-?[\d.]+)", vol)
        if m and float(m.group(1)) > -50:   # silent tracks make Whisper invent text
            run(BIN + "whisper-cli", "-m", os.path.join(HERE, "models/ggml-small.bin"), "-ng", "-np", "-l", lang, "-t", "4",
                "-bs", "1", "-bo", "1", "-mc", "0", "-f", wav, "-oj", "-of", out)
            with open(out + ".json", encoding="utf-8", errors="replace") as f:
                for s in json.load(f)["transcription"]:
                    t, a, b = s["text"].strip(), s["offsets"]["from"] / 1000, s["offsets"]["to"] / 1000
                    # Whisper stretches lines back over silence: move the start to where sound begins
                    for qa, qb in quiet:
                        if qa - .3 <= a < qb: a = qb
                    if t and a < b and not re.fullmatch(r"[\[(].*[\])]", t): segs.append((a, b, who, t))
            os.remove(out + ".json")
        os.remove(wav)
    # Speakers leak into the mic: drop "You" lines that echo what others just said
    def echo(s):
        return s[2] == "You" and any(o[2] == "Others" and o[0] < s[1] + 2 and o[1] > s[0] - 2 and
            difflib.SequenceMatcher(None, o[3].lower(), s[3].lower()).ratio() > .75 for o in segs)
    segs = sorted(s for s in segs if not echo(s))
    def hms(t, ms=False):
        k = int(t * 1000); h = f"{k//3600000:02}:{k//60000%60:02}:{k//1000%60:02}"
        return h + (f",{k%1000:03}" if ms else "")
    with open(P("transcript.md"), "w", encoding="utf-8") as f:
        f.write(f"# {os.path.basename(d)}\n\n" + ("\n\n".join(f"**[{hms(a)}] {w}:** {t}" for a, b, w, t in segs) or "_No speech detected._") + "\n")
    with open(P("transcript.srt"), "w", encoding="utf-8") as f:
        f.write("\n".join(f"{i}\n{hms(a,1)} --> {hms(b,1)}\n{w}: {t}\n" for i, (a, b, w, t) in enumerate(segs, 1)))
    with open(P("transcript.json"), "w", encoding="utf-8") as f:
        json.dump([{"start": a, "end": b, "who": w, "text": t} for a, b, w, t in segs], f, ensure_ascii=False)

lock = P(".transcribing")
with open(lock, "w") as f: f.write(str(os.getpid()))
try: main()
finally: os.remove(lock)
