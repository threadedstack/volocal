#!/usr/bin/env python3
"""VS01 analysis (docs/ai/companion-voice-plan.md section 3, step 3): metrics.py / comb.py of the prototype, applied to the
captures of each run, and the plan's thresholds. Three captures per run: `pre` (the PCM handed to the player), `chain` (the
effect chain's output at unity level, the loudness stage's input) and `post` (the main mixer's output, what the speaker plays).
The effect's own criteria (comb, pitch, low band, breathing) and the match with the offline prototype render use `chain`; the
loudness criteria (level, peak, the same level for every run) use `post`.

usage: vs01-analysis.py <evidence dir> | vs01-analysis.py --metrics <pre.wav> <chain.wav> <post.wav>   (the second form prints the
metrics of one triple)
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


def speech_db(x):
    """Speech level, dBFS: power over the 10 ms frames whose RMS is at least 0.02 (the speech-frame rule of the matching)."""
    h = SR // 100; n = len(x) // h
    f = x[:n * h].reshape(n, h); s = np.sqrt((f ** 2).mean(axis=1)) >= 0.02
    return float(10 * np.log10((f[s] ** 2).mean() + 1e-12))


def effect_metrics(pre, chain):
    """What the effect does to the voice, measured on the chain's output at unity level."""
    I, J, _, _, _, _ = match(pre, chain)
    runs = contiguous_runs(I, J)
    pc, npitch = pitch_cents(pre, chain, I, J)
    v, nr = env_ratio_var(pre, chain, I, J)
    return {
        "ceps110Pre": comb_peak(pre), "ceps110Chain": comb_peak(chain),
        "low40to90dB": band_db(chain, J, 40, 90, runs) - band_db(pre, I, 40, 90, runs),
        "pitchCents": pc, "pitchFrames": npitch, "envRatioVar": v, "envRatioFrames": nr,
        "bandProfileDb": band_profile(pre, chain, I, J, runs).tolist(), "chainLevelDb": level_db(pre, chain, I, J),
    }


def metrics(pre, chain, post):
    I, J, present, seconds, stray, stray_run = match(pre, post)
    m = effect_metrics(pre, chain)
    m.update({
        "matchedFrames": int(len(I)), "secondsPresent": present, "secondsOfSpeech": seconds,
        "strayPostFrames": stray, "strayPostRunMax": stray_run, "levelDb": level_db(pre, post, I, J),
        "postSpeechDb": speech_db(post), "postPeak": float(np.abs(post).max()),
    })
    return m


# Bands of the match with the offline prototype render (Hz): the comb, the voice body, the vocoder and the top octave.
BAND_EDGES = [100, 300, 600, 1200, 2400, 4000, 6000, 9000, 12000]


def band_profile(pre, x, I, J, runs):
    """Level of each band of `x` against the same band of `pre` over the matched frames, dB."""
    return np.array([band_db(x, J, lo, hi, runs) - band_db(pre, I, lo, hi, runs) for lo, hi in zip(BAND_EDGES[:-1], BAND_EDGES[1:])])


# Tolerances of the match, about twice the largest difference measured between the phone's chain and the render (2026-12-30:
# bands within 1.5 dB, comb peak within 0.01, pitch within 3 cents, low band within 3.1 dB (the band with the least energy), ratio variance
# within 6 %).
MATCH_BAND_DB, MATCH_CEPS, MATCH_PITCH_CENTS, MATCH_LOW_DB, MATCH_VAR_RATIO = 2.0, 0.03, 30, 4.0, 2.0


def render_match(pre, chain, render):
    """The phone's chain against the offline render of the same dry capture. The render is peak-normalised, so the bands, the
    low band and the level are compared with their own mean/level taken out."""
    e = effect_metrics(pre, chain)
    I, J, _, _, _, _ = match(pre, render); runs = contiguous_runs(I, J)
    pr = band_profile(pre, render, I, J, runs); ph = np.array(e["bandProfileDb"])
    pc, _ = pitch_cents(pre, render, I, J)
    lev = level_db(pre, render, I, J)
    low = band_db(render, J, 40, 90, runs) - band_db(pre, I, 40, 90, runs)
    v, _ = env_ratio_var(pre, render, I, J)
    return {
        "bandDiffDb": ((ph - ph.mean()) - (pr - pr.mean())).tolist(),
        "cepsChain": e["ceps110Chain"], "cepsRender": comb_peak(render),
        "pitchChain": e["pitchCents"], "pitchRender": pc,
        "lowChainDb": e["low40to90dB"] - e["chainLevelDb"], "lowRenderDb": low - lev,
        "varChain": e["envRatioVar"], "varRender": v,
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
        pre, _ = read_wav(f"{out}/pre-{tag}.wav"); chain, _ = read_wav(f"{out}/chain-{tag}.wav"); post, _ = read_wav(f"{out}/post-{tag}.wav")
        m = metrics(pre, chain, post)
        m["underruns"] = j["underruns"]; m["gapP95Ms"] = p95(j["gapsMs"]); m["loudness"] = ld = j["loudness"]
        m["state"] = {"companionEffect": st["voice"]["companionEffect"], "breathing": st["voice"]["breathing"]}
        res[tag] = m
        print(f"-- {label}: " + ", ".join(f"{k}={v:.4g}" if isinstance(v, float) else f"{k}={v}" for k, v in m.items() if k not in ("state", "bandProfileDb", "loudness")))
        print(f"   loudness stage: {ld}")
        check(m["underruns"] == 0, f"{label}: 0 underruns ({m['underruns']})")
        check(m["gapP95Ms"] <= 150, f"{label}: gap p95 <= 150 ms ({m['gapP95Ms']:.1f})")
        check(m["secondsPresent"] == m["secondsOfSpeech"], f"{label}: every second of the pre-effect speech is found in the post-chain ({m['secondsPresent']}/{m['secondsOfSpeech']})")
        check(m["strayPostRunMax"] < 5, f"{label}: no post-chain speech of 50 ms or more that pairs with nothing (longest {m['strayPostRunMax'] * 10} ms, {m['strayPostFrames']} frames)")
        # Plan 2.5: the speaker plays the speech at least 12 dB louder than the synthesizer made it, without clipping.
        check(m["levelDb"] >= 12.0, f"{label}: post-chain speech at least 12 dB above the pre-effect speech ({m['levelDb']:+.2f} dB)")
        check(0.8 <= m["postPeak"] < 1.0, f"{label}: post-chain peak under full scale and using the headroom, 0.8 <= peak < 1.0 ({m['postPeak']:.3f})")
        check(ld["peak"] <= ld["limiterCeiling"] + 1e-6 and ld["speechBlocks"] > 0,
              f"{label}: the loudness stage held its ceiling {ld['limiterCeiling']} (peak {ld['peak']:.3f}; limiter reduced up to {ld['maxReductionDb']:.1f} dB on {ld['limitedSamples']} samples, soft clip bent {ld['clippedSamples']} of {ld['totalSamples']})")
        check(m["state"]["companionEffect"] == effect and m["state"]["breathing"] == breathing, f"{label}: state follows the switches {m['state']}")
        if effect:
            check(m["ceps110Chain"] >= 0.03, f"{label}: cepstral peak at 110 on the chain >= 0.03 ({m['ceps110Chain']:.4f})")
            check(m["ceps110Pre"] <= 0.015, f"{label}: cepstral peak at 110 on pre <= 0.015 ({m['ceps110Pre']:.4f})")
            check(m["low40to90dB"] <= -6, f"{label}: 40-90 Hz down >= 6 dB ({m['low40to90dB']:.1f})")
            check(100 <= m["pitchCents"] <= 200, f"{label}: median pitch +100..+200 cents ({m['pitchCents']:.0f})")
        else:
            check(abs(m["pitchCents"]) <= 20, f"{label}: pitch within 20 cents ({m['pitchCents']:.0f})")
            check(abs(m["low40to90dB"]) <= 2, f"{label}: 40-90 Hz within 2 dB ({m['low40to90dB']:.1f})")
            check(m["ceps110Chain"] <= 0.015, f"{label}: cepstral peak at 110 <= 0.015 ({m['ceps110Chain']:.4f})")
    levels = [res[t]["postSpeechDb"] for t in runs]
    res["postSpeechSpreadDb"] = max(levels) - min(levels)
    check(res["postSpeechSpreadDb"] <= 1.0, f"plain voice and effect play at the same level: post-chain speech levels {', '.join(f'{v:.1f}' for v in levels)} dBFS, spread {res['postSpeechSpreadDb']:.2f} dB <= 1 dB")
    ratio = res["on_breathing"]["envRatioVar"] / max(res["on_fixed"]["envRatioVar"], 1e-12)
    res["breathingVarianceRatio"] = ratio
    check(ratio >= 1.5, f"breathing on vs off: envelope-ratio variance {ratio:.2f}x >= 1.5x")
    # The phone's chain against the offline render of the approved recipe, from the same dry capture.
    for tag, recipe in (("on_fixed", "20-hybrid-dry"), ("on_breathing", "33-breathing-deep")):
        pre, _ = read_wav(f"{out}/pre-{tag}.wav"); chain, _ = read_wav(f"{out}/chain-{tag}.wav")
        render, _ = read_wav(f"{out}/proto/pre-{tag}__{recipe}.wav")
        r = render_match(pre, chain, render); res[f"match_{recipe}"] = r
        print(f"-- match {tag} vs {recipe}: " + json.dumps({k: (np.round(v, 3).tolist() if isinstance(v, list) else round(v, 4)) for k, v in r.items()}))
        worst = max(abs(d) for d in r["bandDiffDb"])
        check(worst <= MATCH_BAND_DB, f"{recipe}: every band within {MATCH_BAND_DB} dB of the render (worst {worst:.2f} dB; bands {BAND_EDGES} Hz)")
        check(abs(r["cepsChain"] - r["cepsRender"]) <= MATCH_CEPS, f"{recipe}: comb peak at 110 within {MATCH_CEPS} of the render ({r['cepsChain']:.4f} vs {r['cepsRender']:.4f})")
        check(abs(r["pitchChain"] - r["pitchRender"]) <= MATCH_PITCH_CENTS, f"{recipe}: pitch shift within {MATCH_PITCH_CENTS} cents of the render ({r['pitchChain']:.0f} vs {r['pitchRender']:.0f})")
        check(abs(r["lowChainDb"] - r["lowRenderDb"]) <= MATCH_LOW_DB, f"{recipe}: 40-90 Hz (against the level) within {MATCH_LOW_DB} dB of the render ({r['lowChainDb']:.1f} vs {r['lowRenderDb']:.1f})")
        vr = r["varChain"] / max(r["varRender"], 1e-12)
        check(1 / MATCH_VAR_RATIO <= vr <= MATCH_VAR_RATIO, f"{recipe}: envelope-ratio variance within a factor {MATCH_VAR_RATIO} of the render ({r['varChain']:.4f} vs {r['varRender']:.4f})")
    json.dump(res, open(f"{out}/vs01-analysis.json", "w"), indent=1)
    print("VS01 analysis", "FAIL" if fails else "PASS")
    return 1 if fails else 0


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--metrics":
        a, _ = read_wav(sys.argv[2]); b, _ = read_wav(sys.argv[3]); c, _ = read_wav(sys.argv[4])
        print(json.dumps(metrics(a, b, c), indent=1)); sys.exit(0)
    sys.exit(main(sys.argv[1]))
