"""One performance of a two-person scene, made on this Mac with Dia 1.6B.

usage: perform.py job-folder
Reads request.json: {"lines":[{"voice":1,"say":"..."}],"mood":"Warm","pace":"Natural","seed":1}
Writes take.wav (48 kHz mono, whole 24 fps frames) and prints one JSON object
per line as it goes. The last one has the frames each scene line lasts. Exit codes: 0 done, 3 not enough memory, 4 no usable take.
"""
import json, os, re, subprocess, sys, threading, time, wave
os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1", TQDM_DISABLE="1")
from pathlib import Path
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import numpy as np

VERSION = 1
RATE, HOP = 44100, 512
SECOND = RATE / HOP                      # model steps in a second of sound
def tell(**what): print(json.dumps(what), flush=True)

# ---- the script -----------------------------------------------------------
def script(lines):
    """The text Dia reads, and the bytes that belong to each line."""
    text, spans, last = b"", [], None
    for line in lines:
        voice = 1 if line["voice"] == 1 else 2
        if voice != last: text += (b" " if text else b"") + (b"\x01" if voice == 1 else b"\x02")
        start = len(text)
        text += b" " + " ".join(line["say"].split()).encode()
        spans.append((start, len(text)))
        last = voice
    # A last turn marker keeps the final word from being swallowed.
    return text + b" " + (b"\x02" if last == 1 else b"\x01"), spans

def room(lines):
    """Most steps this script could need."""
    said = " ".join(l["say"] for l in lines)
    sounds = len(re.findall(r"\([^)]*\)", said)); words = len(re.sub(r"\([^)]*\)", "", said).split())
    return int(min(6 + words / 1.6 + sounds * 1.5, 34) * SECOND)

# ---- which words each moment of sound came from ---------------------------
class Follow:
    """Dia looks at the script while it speaks. Keep where it looked."""
    def __init__(self, heads=None): self.heads, self.now, self.rows, self.first, self.last = heads, [], [], 0, 0
    def attach(self, model):
        import mlx.core as mx, types
        import mlx_audio.tts.models.dia.layers as L
        mine, plain, step = self, L.Attention.__call__, model.decoder.decode_step
        layer = {id(l.cross_attention): i for i, l in enumerate(model.decoder.layers)}
        def look(self, Xq, Xkv, q_positions, kv_positions=None, deterministic=True, attn_mask=None, cache=None):
            if not self.is_cross_attn or Xq.shape[1] != 1:
                return plain(self, Xq, Xkv, q_positions, kv_positions, deterministic, attn_mask, cache)
            q = mx.transpose(self.rotary_emb(self.q_proj(Xq), position=q_positions), (0, 2, 1, 3))
            s = mx.matmul(q, cache.k.swapaxes(2, 3))
            if attn_mask is not None: s = mx.where(attn_mask, s, -1e9)
            w = mx.softmax(s, axis=-1)
            at = layer[id(self)]
            if mine.heads is None: mine.now.append(w[1, :, 0, mine.first:mine.last])
            elif at in mine.heads: mine.now.append(w[1, :, 0, mine.first:mine.last][mx.array(mine.heads[at])])
            out = self.o_proj(mx.transpose(mx.matmul(w, cache.v), (0, 2, 1, 3)))
            return out.astype(Xq.dtype) if out.dtype != Xq.dtype else out
        L.Attention.__call__ = look
        def one(*a, **k):
            mine.now = []
            out = step(*a, **k)
            seen = mx.concatenate(mine.now, axis=0) if mine.heads is not None else mx.stack(mine.now)
            mx.eval(out, seen)
            mine.rows.append(np.array(seen.astype(mx.float16)))
            mine.now = []
            return out
        model.decoder.decode_step = one

# ---- the model ------------------------------------------------------------
def play(job, ask):
    import mlx.core as mx
    import mlx_audio.codec.models.descript.dac as D
    D.fetch_from_hub = lambda _: HERE / "dac"
    from mlx_audio.tts.models.dia.dia import Model
    import mlx_audio.tts.models.dia.dia as dia, mlx_audio.tts.models.dia.audio as A
    from mlx_audio.utils import load_audio
    from small import shrink
    low, parent = [100], os.getppid()
    def guard():
        while True:
            said = subprocess.run(["/usr/bin/memory_pressure"], capture_output=True, text=True).stdout
            found = re.search(r"free percentage: (\d+)", said)
            if found: low.append(int(found.group(1)))
            if low[-1] < 10: tell(error="memory", free=low[-1]); os._exit(3)
            if os.getppid() != parent: os._exit(5)      # CastMe has gone
            time.sleep(1.5)
    threading.Thread(target=guard, daemon=True).start()
    mx.set_cache_limit(256 << 20)
    tell(stage="loading"); began = time.time()
    m = Model(json.load(open(HERE / "dia/config.json")))
    shrink(m.model, mx.load(str(HERE / "dia/model.safetensors")), 8); m.model.eval()
    peaks = {"loaded": mx.get_peak_memory() / 1e9}; mx.reset_peak_memory()

    text, spans = script(ask["lines"])
    sample = ask.get("sample", "clean")
    before = (HERE / f"samples/ref_{sample}.txt").read_text().strip()
    follow = Follow(HEADS)
    lead = len(before.replace("[S1]", "\1").replace("[S2]", "\2").encode()) + 1
    follow.first, follow.last = lead, lead + len(text)
    follow.attach(m.model)
    most = room(ask["lines"]); step = m.model.decoder.decode_step; count = [0]
    def counted(*a, **k):
        count[0] += 1
        if count[0] % 43 == 0: tell(stage="performing", seconds=round(count[0] / SECOND, 1), most=round(most / SECOND, 1))
        return step(*a, **k)
    m.model.decoder.decode_step = counted
    whole, codes = A.decode, []
    A.decode = lambda _, c: (codes.append(np.array(c)), mx.zeros((1, 1, 8)))[1]
    tell(stage="performing", seconds=0, most=round(most / SECOND, 1))
    mx.random.seed(int(ask.get("seed", 1)))
    import contextlib, io
    with contextlib.redirect_stdout(io.StringIO()):
        _, k = m._generate(text.decode(), max_tokens=most, temperature=1.3,
                           ref_audio=load_audio(str(HERE / f"samples/ref_{sample}.wav"), sample_rate=RATE), ref_text=before)
    peaks["performed"] = mx.get_peak_memory() / 1e9
    # The large model has finished. Give its memory back before the decoder needs some.
    dac = m.dac_model; m.model = None; del m, step, counted; follow_rows = follow.rows
    import gc; gc.collect(); mx.clear_cache(); mx.reset_peak_memory()
    tell(stage="finishing"); c = mx.array(codes[0]); n = c.shape[-1]; out = []
    for i in range(0, n, 130):
        lo, hi = max(i - 24, 0), min(i + 154, n)
        a = np.array(whole(dac, c[..., lo:hi]).astype(mx.float32)).reshape(-1); h = len(a) / (hi - lo)
        out.append(a[int(round((i - lo) * h)):int(round((min(i + 130, n) - lo) * h))]); mx.clear_cache()
    peaks["decoded"] = mx.get_peak_memory() / 1e9
    sound = np.concatenate(out)[:(k + 2) * HOP].astype(np.float64)
    facts = dict(steps=k, most=most, took=round(time.time() - began, 1), lowest=min(low), peaks={a: round(b, 2) for a, b in peaks.items()})
    return sound, follow_rows, spans, text, facts

# These cross-attention heads read the script in order. Measured, not documented.
HEADS = {3: [4, 14], 4: [10], 5: [1, 10], 6: [9]}

# ---- where each line starts and ends --------------------------------------
def follow_text(rows):
    """The likeliest forward path through the script, one place per step."""
    seen = np.nan_to_num(rows.astype(np.float32)).mean(1)
    seen = seen[seen.sum(1) > 0]
    score = np.log(seen + 1e-4); steps, size = score.shape
    best = np.full(size, -1e9); best[:4] = score[0][:4]; came = np.zeros((steps, size), np.int8)
    for t in range(1, steps):
        reach = np.stack([np.r_[np.full(j, -1e9), best[:size - j]] - j * 0.05 for j in range(7)])
        came[t] = reach.argmax(0); best = reach.max(0) + score[t]
    at = int(np.argmax(best)); path = np.zeros(steps, int)
    for t in range(steps - 1, -1, -1): path[t] = at; at -= int(came[t][at])
    return path

def loudness(x, h=441):
    e = np.sqrt(np.array([(x[k:k + h] ** 2).mean() for k in range(0, len(x), h)]) + 1e-12)
    return 20 * np.log10(e / np.percentile(e, 95))

def words_at(text, span):
    """The first and last letters of a line, directions included."""
    letters = [i for i in range(*span) if chr(text[i]).isalnum()]
    return letters[0], letters[-1]

def cuts(path, spans, text, sound):
    """A line ends where the next one is about to be heard, inside the quiet between them."""
    quiet = np.convolve(loudness(sound), np.ones(5) / 5, "same"); found = []
    when = lambda place, late: (int(np.searchsorted(path, place + 1 if late else place)) + 1) * HOP / RATE
    for one, two in zip(spans, spans[1:]):
        a = when(words_at(text, one)[1], True); b = when(words_at(text, two)[0], False)
        lo = max(int((min(a, b) - .2) * 100), 1); hi = min(int((max(a, b) + .2) * 100), len(quiet) - 1)
        if hi <= lo: return None
        # The quietest moment, unless it is far from where the line changes.
        at = np.arange(lo, hi) / 100; away = np.maximum(np.maximum(min(a, b) - at, at - max(a, b)), 0)
        k = lo + int(np.argmin(np.maximum(quiet[lo:hi], -45) + away * 90)); end = k
        if quiet[k] < -25:
            while end < len(quiet) - 1 and quiet[end + 1] < max(quiet[k] + 4, -40): end += 1
        found.append(max(k, end - 8) / 100)
    last = when(words_at(text, spans[-1])[1], True)
    return found, last

# ---- the finished sound ---------------------------------------------------
def stretch(x, rate):
    """Change the speed and keep the pitch: overlapping pieces at their best match."""
    if rate == 1: return x
    n = int(.04 * RATE); h = n // 2; r = int(.012 * RATE); w = np.hanning(n + 1)[:n]
    out = np.zeros(int(len(x) / rate) + 2 * n); norm = np.zeros(len(out)); prev = o = 0
    while True:
        t = int(o * rate)
        if t + r + n + h >= len(x) or o + n >= len(out): break
        p = 0
        if o:
            want = x[prev + h:prev + h + n]; lo = max(t - r, 0); part = x[lo:t + r + n]
            c = np.correlate(part, want, "valid"); e = np.sqrt(np.convolve(part ** 2, np.ones(n), "valid") + 1e-9)
            p = lo + int((c / e).argmax())
        out[o:o + n] += x[p:p + n] * w; norm[o:o + n] += w; prev = p; o += h
    return out[:o] / np.maximum(norm[:o], .1)

def finish(x, marks, last, speed, most):
    """Tidy the pauses, set the pace, lift quiet words and place it in a room."""
    from scipy.signal import fftconvolve, butter, sosfiltfilt, resample_poly
    x = sosfiltfilt(butter(2, 60, "hp", fs=RATE, output="sos"), x); h = 441
    d = loudness(x); still = np.convolve(d, np.ones(5) / 5, "same") < -44
    heard = np.flatnonzero(~still); first = max(heard[0] - 6, 0) if len(heard) else 0
    # Anything after the script's last word ends at the next quiet moment.
    end = min(int(last * 100), len(still) - 1)
    while end < len(still) and not still[end:end + 12].all(): end += 1
    end = min(end + 8, len(still))
    keep = []; at = first; run = None
    for i in range(first, end + 1):
        q = i < end and still[i]
        if q and run is None: run = i
        if not q and run is not None:
            if (i - run) / 100 > most and i < end:
                a = run + int(most * 60); b = i - int(most * 40); keep.append((at, a)); at = b
            run = None
    keep.append((at, end))
    f = int(.03 * RATE); g = np.linspace(0, 1, f); out = None; table = []
    for a, b in keep:
        part = x[a * h:b * h].copy()
        if out is None: out = part; table.append((a / 100, b / 100, 0.0))
        else:
            begins = len(out) - f; out[-f:] = out[-f:] * (1 - g) + part[:f] * g
            out = np.r_[out, part[f:]]; table.append((a / 100, b / 100, begins / RATE))
    def moved(t):
        for a, b, to in table:
            if t < a: return to
            if t <= b: return to + t - a
        return len(out) / RATE
    marks = [moved(t) / speed + .15 for t in marks]
    out = stretch(out, speed); z = min(int(.09 * RATE), len(out)); out[-z:] *= np.linspace(1, 0, z) ** 2
    d = loudness(out); k = np.hanning(35); d = 10 * np.log10(np.convolve(10 ** (d / 10), k / k.sum(), "same") + 1e-9)
    gain = np.clip((-10 - d) * .5, 0, 9) * np.clip((d + 46) / 10, 0, 1)
    out = out * 10 ** (np.interp(np.arange(len(out)), np.arange(len(gain)) * h, gain) / 20)
    r = np.random.default_rng(3); n = int(.3 * RATE); room = r.standard_normal(n) * np.exp(-np.arange(n) / RATE / .04)
    room[:300] = 0; room = np.convolve(room, np.ones(8) / 8, "same"); room /= np.sqrt((room ** 2).sum())
    out = np.r_[np.zeros(int(.15 * RATE)), out, np.zeros(int(.5 * RATE))]
    out = out + fftconvolve(out, room)[:len(out)] * .07
    out = resample_poly(out, 160, 147)
    return out * .88 / max(np.abs(out).max(), 1e-6), marks

# How a mood and a pace are really made: which sample sets the tone, the
# speed of the finished sound, and the longest pause it keeps.
WAYS = {("Warm", "Unhurried"): ("slow", .86, 1.2), ("Warm", "Natural"): ("slow", .94, 1.0), ("Warm", "Quick"): ("clean", 1.0, .5),
        ("Heated", "Unhurried"): ("hot", .9, 1.1), ("Heated", "Natural"): ("hot", 1.0, .8), ("Heated", "Quick"): ("hot", 1.06, .4)}
FRAME = 2000                             # 48 kHz samples in a 24 fps picture

def refuse(why): tell(error="unusable", why=why); sys.exit(4)

def cut(sound, rows, spans, text, speed, most):
    """The finished scene in whole frames, and the frames each line lasts."""
    path = follow_text(np.array(rows))
    if path[-1] < words_at(text, spans[-1])[1] - 3: refuse("stopped before the last line")
    got = cuts(path, spans, text, sound)
    if got is None: refuse("line order")
    out, marks = finish(sound, got[0], got[1], speed, most)
    total = -(-len(out) // FRAME); out = np.r_[out, np.zeros(total * FRAME - len(out))]
    edges = [0] + [round(m * 48000 / FRAME) for m in marks] + [total]
    frames = [b - a for a, b in zip(edges, edges[1:])]
    if any(f < 6 or f > 288 for f in frames): refuse(f"line lengths {frames}")
    return out, frames

if __name__ == "__main__":
    job = Path(sys.argv[1]).resolve(); ask = json.loads((job / "request.json").read_text())
    ask["sample"], speed, most = WAYS[ask["mood"], ask["pace"]]
    sound, rows, spans, text, facts = play(job, ask)
    if os.environ.get("KEEP"):
        np.savez(job / "raw.npz", rows=np.array(rows), sound=sound.astype(np.float32), spans=np.array(spans), text=np.frombuffer(text, np.uint8))
    if np.abs(sound).max() < .01: refuse("silent")
    out, frames = cut(sound, rows, spans, text, speed, most)
    with wave.open(str(job / "take.wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(48000); w.writeframes((out * 32767).astype("<i2").tobytes())
    tell(done=True, frames=frames, **facts)
