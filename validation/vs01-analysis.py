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


def env_1ms(x):
    h = SR // 1000
    n = len(x) // h
    return np.sqrt((x[:n * h].reshape(n, h) ** 2).mean(axis=1))


def align(pre, post):
    """Shifts the two so the same speech sits at the same index (xcorr of the 1 ms RMS envelopes). Returns pre, post, lag_ms."""
    a, b = env_1ms(pre), env_1ms(post)
    a = a - a.mean(); b = b - b.mean()
    c = np.correlate(b, a, "full")
    lag = int(np.argmax(c)) - (len(a) - 1)   # post is `lag` ms later than pre
    h = SR // 1000
    if lag > 0:
        post = post[lag * h:]
    elif lag < 0:
        pre = pre[-lag * h:]
    n = min(len(pre), len(post))
    return pre[:n], post[:n], lag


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


def band_db(x, lo, hi):
    X = np.abs(np.fft.rfft(x)) ** 2
    f = np.fft.rfftfreq(len(x), 1 / SR)
    m = (f >= lo) & (f < hi)
    return 10 * np.log10(X[m].sum() + 1e-12)


def pitch_cents(pre, post):
    h = int(0.03 * SR); out = []

    def f0(x):
        x = x - x.mean()
        c = np.correlate(x, x, "full")[len(x) - 1:]
        lo, hi = int(SR / 400), int(SR / 80)
        k = lo + int(np.argmax(c[lo:hi]))
        return SR / k if c[k] > 0.3 * c[0] else None
    for i in range(0, len(pre) - h, h):
        a, b = pre[i:i + h], post[i:i + h]
        if np.sqrt(np.mean(a ** 2)) < 0.02:
            continue
        fa, fb = f0(a), f0(b)
        if fa and fb:
            out.append(1200 * np.log2(fb / fa))
    return float(np.median(out)), len(out)


def env_ratio_var(pre, post):
    h = int(0.1 * SR); r = []
    for i in range(0, len(pre) - h, h):
        ea = np.sqrt(np.mean(pre[i:i + h] ** 2)); eb = np.sqrt(np.mean(post[i:i + h] ** 2))
        if ea > 0.02:
            r.append(eb / ea)
    r = np.array(r)
    return float(np.var(r / np.mean(r))), len(r)


def level_db(pre, post):
    """Post-chain level against the pre-effect level, dB, over the 100 ms frames where the pre-chain RMS is above 0.02."""
    h = int(0.1 * SR); ea, eb = [], []
    for i in range(0, len(pre) - h, h):
        a = np.sqrt(np.mean(pre[i:i + h] ** 2))
        if a > 0.02:
            ea.append(a ** 2); eb.append(np.mean(post[i:i + h] ** 2))
    return float(10 * np.log10(np.mean(eb) / np.mean(ea)))


def voiced_span(x):
    idx = np.nonzero(np.abs(x) > 1e-3)[0]
    return int(idx[-1] - idx[0] + 1) if len(idx) else 0


def metrics(pre_raw, post_raw):
    pre, post, lag = align(pre_raw, post_raw)
    pc, npitch = pitch_cents(pre, post)
    v, nr = env_ratio_var(pre, post)
    return {
        "lagMs": lag, "ceps110Pre": comb_peak(pre), "ceps110Post": comb_peak(post),
        "low40to90dB": band_db(post, 40, 90) - band_db(pre, 40, 90),
        "pitchCents": pc, "pitchFrames": npitch, "envRatioVar": v, "envRatioFrames": nr, "levelDb": level_db(pre, post),
        "postPeak": float(np.abs(post_raw).max()),
        "voicedSpanPct": 100 * voiced_span(post_raw) / max(voiced_span(pre_raw), 1),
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
        check(abs(m["voicedSpanPct"] - 100) <= 2, f"{label}: voiced span within 2 % ({m['voicedSpanPct']:.1f} %)")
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
