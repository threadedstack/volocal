#!/usr/bin/env python3
"""VS01 analysis (docs/ai/companion-voice-plan.md section 3, step 3): metrics.py / comb.py of the prototype, applied to the
post-chain capture and the pre-effect capture of each run, and the plan's thresholds.

usage: vs01-analysis.py <evidence dir> | vs01-analysis.py --metrics <pre.wav> <post.wav>   (the second form prints the
metrics of one pair, used to check the thresholds against the prototype renders)
"""
import json, struct, sys
import numpy as np

SR = 24000


def read_wav(path):
    d = open(path, "rb").read()
    assert d[:4] == b"RIFF" and d[8:12] == b"WAVE", path
    pos, fmt, data = 12, None, None
    while pos + 8 <= len(d):
        tag, size = d[pos:pos + 4], struct.unpack("<I", d[pos + 4:pos + 8])[0]
        body = d[pos + 8:pos + 8 + size]
        if tag == b"fmt ":
            fmt = struct.unpack("<HHIIHH", body[:16])
        elif tag == b"data":
            data = body
        pos += 8 + size + (size & 1)
    code, ch, rate, _, _, bits = fmt
    if code == 3 and bits == 32:
        x = np.frombuffer(data, dtype="<f4").astype(np.float64)
    elif code == 1 and bits == 16:
        x = np.frombuffer(data, dtype="<i2").astype(np.float64) / 32768
    else:
        raise ValueError(f"unsupported wav {fmt}")
    return x[::ch], rate


def env_10ms(x):
    h = SR // 100
    n = len(x) // h
    return np.sqrt((x[:n * h].reshape(n, h) ** 2).mean(axis=1))


def match(pre, post, step_penalty=0.5):
    """Aligns the post-chain capture to the pre-effect capture frame by frame (10 ms). While synthesis runs slower than
    playback the player inserts silence into the post-chain only: long holds between segments and, on a hot phone, tens of
    short gaps between 80 ms chunks (2026-12-29: 127 gaps in one run), so no single lag, and no lag per second, fits.
    Dynamic time warping of the 10 ms log envelopes handles both: each signal's envelope is referenced to its own upper
    quartile (so the effect's gain and its breathing do not steer the path); a matched pair costs the absolute log
    difference, a pre-only or post-only step costs the flat `step_penalty` (above a good match, below a mismatch, so the
    path skips inserted silence instead of pairing speech with it, and keeps real frames paired). Returns the
    frame pairs (I, J) matched one to one (diagonal steps), and per second of pre-effect speech whether that second was
    found in the post-chain (at least 80 % of its frames paired, normalised envelope correlation over them >= 0.5), and
    the post-chain speech frames that pair with nothing: their count and the longest run of them (duplicated or stray
    audio; chunk gaps leave runs of 1 to 3 frames at their edges)."""
    ea, eb = env_10ms(pre), env_10ms(post)
    la, lb = np.log10(ea + 1e-4), np.log10(eb + 1e-4)
    # Each envelope is referenced to the upper quartile of its own speech frames; post's speech threshold follows the
    # median level difference between the two (the effect's gain), computed before either is shifted.
    post_speech = eb >= 0.02 * 10 ** (np.median(lb) - np.median(la))
    if (ea >= 0.02).any():
        la = la - np.percentile(la[ea >= 0.02], 75)
    if post_speech.any():
        lb = lb - np.percentile(lb[post_speech], 75)
    n, m = len(la), len(lb)
    D = np.full((n + 1, m + 1), np.inf); D[0, 0] = 0
    step = np.zeros((n + 1, m + 1), dtype=np.int8)   # 0 diagonal, 1 pre-only (up), 2 post-only (left)
    for i in range(1, n + 1):
        c = np.abs(la[i - 1] - lb); prev = D[i - 1]; row = D[i]; srow = step[i]
        for j in range(1, m + 1):
            d0 = prev[j - 1] + c[j - 1]; d1 = prev[j] + step_penalty; d2 = row[j - 1] + step_penalty
            if d0 <= d1 and d0 <= d2:
                row[j] = d0; srow[j] = 0
            elif d1 <= d2:
                row[j] = d1; srow[j] = 1
            else:
                row[j] = d2; srow[j] = 2
    i, j = n, m; I, J = [], []
    while i > 0 and j > 0:
        k = step[i, j]
        if k == 0:
            I.append(i - 1); J.append(j - 1); i -= 1; j -= 1
        elif k == 1:
            i -= 1
        else:
            j -= 1
    I = np.array(I[::-1], dtype=int); J = np.array(J[::-1], dtype=int)
    # Presence per second of pre-effect speech.
    present, seconds = 0, 0
    for t in range(0, n, 100):
        sel = (I >= t) & (I < t + 100)
        if np.sqrt(np.mean(pre[t * (SR // 100):(t + 100) * (SR // 100)] ** 2)) < 0.02:
            continue
        seconds += 1
        if sel.sum() >= 0.8 * min(100, n - t):   # at least 80 % of that second's frames paired (the last second is shorter)
            x, y = la[I[sel]], lb[J[sel]]
            x = x - x.mean(); y = y - y.mean()
            denom = np.sqrt((x ** 2).sum() * (y ** 2).sum())
            if denom > 0 and (x * y).sum() / denom >= 0.5:
                present += 1
    # Post-chain speech that pairs with nothing: duplicated or stray audio (the pre-to-post direction above only guards loss).
    # Chunk gaps leave single unpaired frames at their edges (measured runs of 1 to 3 frames); a duplicated chunk is 8+.
    paired_post = np.zeros(m, dtype=bool); paired_post[J] = True
    stray = post_speech & ~paired_post
    longest = run = 0
    for q in stray:
        run = run + 1 if q else 0
        longest = max(longest, run)
    return I, J, present, seconds, int(stray.sum()), longest


def frames(x, idx):
    h = SR // 100
    return np.stack([x[i * h:(i + 1) * h] for i in idx]) if len(idx) else np.zeros((0, h))


def comb_peak(x, lag=110):
    h = 1024
    ceps = np.zeros(h); n = 0
    win = np.hanning(h)
    for i in range(0, len(x) - h, h // 2):
        f = x[i:i + h] * win
        if np.sqrt(np.mean(f ** 2)) < 0.02:
            continue
        ceps += np.fft.irfft(np.log(np.abs(np.fft.rfft(f)) + 1e-6)); n += 1
    ceps /= max(n, 1)
    nb = np.r_[ceps[lag - 12:lag - 3], ceps[lag + 4:lag + 13]]
    return float(ceps[lag - 1:lag + 2].max() - nb.mean())


def band_db(x, idx, lo, hi, runs):
    """Energy in [lo, hi) Hz over the matched frames only, taken as Hann-windowed contiguous runs of at least 200 ms (a hold's
    start/stop steps, and stitching non-adjacent frames, would otherwise add low-band energy). `runs` are (start, length)
    positions into `idx`, the same for both signals."""
    h = SR // 100; nfft = 1 << 15
    f = np.fft.rfftfreq(nfft, 1 / SR); m = (f >= lo) & (f < hi)
    total = 0.0
    for start, length in runs:
        y = x[idx[start] * h:(idx[start] + length) * h]
        total += (np.abs(np.fft.rfft(y * np.hanning(len(y)), nfft)) ** 2)[m].sum()
    return 10 * np.log10(total + 1e-12)


def contiguous_runs(I, J, min_frames=20, max_frames=128):
    """(start, length) into I/J of the stretches where both indices advance by one, at least `min_frames` long, cut into
    pieces of at most `max_frames` (1.28 s, inside the 2^15-point FFT of `band_db`); a last piece shorter than `min_frames`
    joins the piece before it."""
    runs = []; k = 0
    while k < len(I):
        e = k + 1
        while e < len(I) and I[e] == I[e - 1] + 1 and J[e] == J[e - 1] + 1:
            e += 1
        if e - k >= min_frames:
            pieces = -(-(e - k) // max_frames)   # ceiling: every piece at most max_frames
            edges = [k + (e - k) * q // pieces for q in range(pieces + 1)]
            runs += [(edges[q], edges[q + 1] - edges[q]) for q in range(pieces)]
        k = e
    return runs


def pitch_cents(pre, post, I, J):
    """Median pitch shift over 30 ms windows that start at three consecutively matched frames."""
    h = SR // 100; out = []

    def f0(x):
        x = x - x.mean()
        c = np.correlate(x, x, "full")[len(x) - 1:]
        lo, hi = int(SR / 400), int(SR / 80)
        k = lo + int(np.argmax(c[lo:hi]))
        return SR / k if c[k] > 0.3 * c[0] else None
    k = 0
    while k + 2 < len(I):
        if I[k + 2] == I[k] + 2 and J[k + 2] == J[k] + 2:
            a, b = pre[I[k] * h:(I[k] + 3) * h], post[J[k] * h:(J[k] + 3) * h]
            if np.sqrt(np.mean(a ** 2)) >= 0.02:
                fa, fb = f0(a), f0(b)
                if fa and fb:
                    out.append(1200 * np.log2(fb / fa))
            k += 3
        else:
            k += 1
    return float(np.median(out)), len(out)


def env_ratio_var(pre, post, I, J):
    """Variance of the normalised post/pre level ratio over groups of ten matched frames (100 ms) whose pre RMS is above 0.02."""
    a, b = frames(pre, I), frames(post, J); r = []
    for g in range(0, len(I) - 10, 10):
        ea = np.sqrt(np.mean(a[g:g + 10] ** 2)); eb = np.sqrt(np.mean(b[g:g + 10] ** 2))
        if ea > 0.02:
            r.append(eb / ea)
    r = np.array(r)
    return float(np.var(r / np.mean(r))), len(r)


def level_db(pre, post, I, J):
    """Post-chain level against the pre-effect level, dB, over the matched frames whose pre RMS is above 0.02."""
    a, b = frames(pre, I), frames(post, J)
    m = np.sqrt(np.mean(a ** 2, axis=1)) > 0.02
    return float(10 * np.log10(np.mean(b[m] ** 2) / np.mean(a[m] ** 2)))


def metrics(pre, post):
    I, J, present, seconds, stray, stray_run = match(pre, post)
    runs = contiguous_runs(I, J)
    pc, npitch = pitch_cents(pre, post, I, J)
    v, nr = env_ratio_var(pre, post, I, J)
    return {
        "matchedFrames": int(len(I)), "secondsPresent": present, "secondsOfSpeech": seconds,
        "strayPostFrames": stray, "strayPostRunMax": stray_run, "ceps110Pre": comb_peak(pre), "ceps110Post": comb_peak(post),
        "low40to90dB": band_db(post, J, 40, 90, runs) - band_db(pre, I, 40, 90, runs),
        "pitchCents": pc, "pitchFrames": npitch, "envRatioVar": v, "envRatioFrames": nr, "levelDb": level_db(pre, post, I, J),
        "postPeak": float(np.abs(post).max()),
    }


def p95(v):
    return float(np.percentile(v, 95)) if len(v) else 0.0


def main(out):
    runs = {"on_breathing": ("on+breathing", True, True), "on_fixed": ("on+fixed", True, False), "off": ("off", False, True)}
    res, fails = {}, []

    def check(ok, msg):
        print(("ok   " if ok else "FAIL ") + msg)
        if not ok:
            fails.append(msg)
    for tag, (label, effect, breathing) in runs.items():
        j = json.load(open(f"{out}/capture-{tag}.json")); j = j.get("result", j)
        st = json.load(open(f"{out}/state-{tag}.json")); st = st.get("result", st)
        pre, _ = read_wav(f"{out}/pre-{tag}.wav"); post, _ = read_wav(f"{out}/post-{tag}.wav")
        m = metrics(pre, post)
        m["underruns"] = j["underruns"]; m["gapP95Ms"] = p95(j["gapsMs"])
        m["state"] = {"companionEffect": st["voice"]["companionEffect"], "breathing": st["voice"]["breathing"]}
        res[tag] = m
        print(f"-- {label}: " + ", ".join(f"{k}={v:.4g}" if isinstance(v, float) else f"{k}={v}" for k, v in m.items() if k != "state"))
        check(m["underruns"] == 0, f"{label}: 0 underruns ({m['underruns']})")
        check(m["gapP95Ms"] <= 150, f"{label}: gap p95 <= 150 ms ({m['gapP95Ms']:.1f})")
        check(m["postPeak"] < 1.0, f"{label}: post-chain peak < 0 dBFS ({m['postPeak']:.3f})")
        check(m["secondsPresent"] == m["secondsOfSpeech"], f"{label}: every second of the pre-effect speech is found in the post-chain ({m['secondsPresent']}/{m['secondsOfSpeech']})")
        check(m["strayPostRunMax"] < 5, f"{label}: no post-chain speech of 50 ms or more that pairs with nothing (longest {m['strayPostRunMax'] * 10} ms, {m['strayPostFrames']} frames)")
        # Plan 2.6: the effect plays as loud as the plain voice (the user heard the effect 6 dB down before the make-up gain).
        check(abs(m["levelDb"]) <= (1.0 if effect else 0.5), f"{label}: post-chain level within {'1' if effect else '0.5'} dB of the pre-effect level ({m['levelDb']:+.2f} dB)")
        check(m["state"]["companionEffect"] == effect and m["state"]["breathing"] == breathing, f"{label}: state follows the switches {m['state']}")
        if effect:
            check(m["ceps110Post"] >= 0.03, f"{label}: cepstral peak at 110 on post >= 0.03 ({m['ceps110Post']:.4f})")
            check(m["ceps110Pre"] <= 0.015, f"{label}: cepstral peak at 110 on pre <= 0.015 ({m['ceps110Pre']:.4f})")
            check(m["low40to90dB"] <= -6, f"{label}: 40-90 Hz down >= 6 dB ({m['low40to90dB']:.1f})")
            check(100 <= m["pitchCents"] <= 200, f"{label}: median pitch +100..+200 cents ({m['pitchCents']:.0f})")
        else:
            check(abs(m["pitchCents"]) <= 20, f"{label}: pitch within 20 cents ({m['pitchCents']:.0f})")
            check(abs(m["low40to90dB"]) <= 2, f"{label}: 40-90 Hz within 2 dB ({m['low40to90dB']:.1f})")
            check(m["ceps110Post"] <= 0.015, f"{label}: cepstral peak at 110 <= 0.015 ({m['ceps110Post']:.4f})")
    ratio = res["on_breathing"]["envRatioVar"] / max(res["on_fixed"]["envRatioVar"], 1e-12)
    res["breathingVarianceRatio"] = ratio
    check(ratio >= 1.5, f"breathing on vs off: envelope-ratio variance {ratio:.2f}x >= 1.5x")
    json.dump(res, open(f"{out}/vs01-analysis.json", "w"), indent=1)
    print("VS01 analysis", "FAIL" if fails else "PASS")
    return 1 if fails else 0


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--metrics":
        a, _ = read_wav(sys.argv[2]); b, _ = read_wav(sys.argv[3])
        print(json.dumps(metrics(a, b), indent=1)); sys.exit(0)
    sys.exit(main(sys.argv[1]))
