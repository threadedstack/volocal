# S05 evidence

Status: implemented; builder runs were Simulator only (the device lock refuses builders). The iPhone proof is `validation/s05.sh`
(reviewer runs `scripts/validate-changed.sh s05`); it writes its state JSON, logs and `S05-voice*.png` into this directory.
None of those files exist yet because that run has not happened.

Simulator runs (`scripts/test-changed.sh --sim`): `VoiceSettingsTests` (6), `UIRegistryCompletenessTests` (hosts the Voice tab
with all voices on disk and with none), `SettingsStoreTests`, `DownloaderTests`: pass. `SmokeUITests` (real touch, Simulator)
opens the Voice tab: pass (layout looked at: voice rows, speed 1.00x, pause 300 ms).

Design choices: EOU debounce is applied live (`StreamingEouAsrManager.eouDebounceMs` is a public var re-read per chunk at
StreamingEouAsrManager.swift:528, set through an actor-isolated extension setter); default 300 ms, range 150-1200; schema v2
migrates the old unapplied 640 default to 300. Voice file presence = `constants_bin/<voice>_audio_prompt.bin`; synthesis never
hands the engine a voice that is not on disk (it would download it), the effective voice falls back to alba.
Download shows a spinner (ensureVoice has no byte progress hook) and logs size/ms.
Also fixed: DownloaderTests' RangeServer closed with a bare cancel (RST could discard unread bytes: a load-dependent flake);
it now sends FIN after the bytes.
