<#
.SYNOPSIS
    Local 44.1 kHz multilingual TTS & voice cloning via Zyphra/ZONOS3-Mini on CPU.

.DESCRIPTION
    Synthesizes natural 44.1 kHz speech (43 languages including Swedish 'sv' and English 'en_us')
    purely on CPU using C:\nvme\ZONOS3-Mini-hf so Qwen keeps the RTX 4080 GPU slot untouched.
    Supports built-in voices (Wolfgang, Wyatt, Rupert, Savannah, etc.) OR zero-shot voice
    cloning from any 5-60s WAV/MP3 clip via -Clone.

.EXAMPLE
    speak "Hej, det här är ett test." -Play
    speak -File .\draft.txt -Clone C:\nvme\stt\recordings\myvoice.wav -Play
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Text = '',
    [string]$File = '',
    [string]$Voice = 'Wolfgang',
    [string]$Clone = '',
    [string]$Language = 'sv',
    [ValidateSet('Pitch', 'Hyped', 'Normal', 'Fast', 'Calm')][string]$Style = 'Pitch',
    [double]$SpeakingRate = 0,
    [double]$Temperature = 0,
    [string]$OutFile = '',
    [int]$Seed = 42,
    [switch]$Play
)

$ErrorActionPreference = 'Stop'
$py = 'C:\nvme\Qwen3.8-27B-16gb\.venv\Scripts\python.exe'
$modelDir = 'C:\nvme\ZONOS3-Mini-hf'
$ffmpeg = 'C:\Tools\ffmpeg\ffmpeg.exe'
if (-not (Test-Path -LiteralPath $py -PathType Leaf)) { throw "Python venv missing: $py" }
if (-not (Test-Path -LiteralPath $modelDir -PathType Container)) { throw "ZONOS3-Mini model missing: $modelDir" }

if ($File) {
    $File = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($File)
    if (-not (Test-Path -LiteralPath $File -PathType Leaf)) { throw "Text file not found: $File" }
    $Text = Get-Content -LiteralPath $File -Raw -Encoding utf8
}
if ([string]::IsNullOrWhiteSpace($Text)) { throw 'Supply -Text "..." or -File <path>.' }

$cloneWav = ''
$tmpClone = ''
if ($Clone) {
    if (-not (Test-Path -LiteralPath $Clone -PathType Leaf)) {
        $recDir = 'C:\nvme\stt\recordings'
        if (Test-Path -LiteralPath $recDir -PathType Container) {
            $pattern = if ($Clone -ieq 'latest') { '*.wav' } else { "$Clone*.wav" }
            $match = Get-ChildItem -LiteralPath $recDir -Filter $pattern -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ($match) { $Clone = $match.FullName }
        }
    }
    $Clone = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Clone)
    if (-not (Test-Path -LiteralPath $Clone -PathType Leaf)) { throw "Clone audio clip not found: $Clone" }
    # Convert any WAV/MP3/M4A cleanly to mono 44.1kHz PCM WAV (capped at 45s) via ffmpeg so soundfile isn't required
    $tmpClone = Join-Path ([IO.Path]::GetTempPath()) ("zonos-clone-" + [guid]::NewGuid().ToString('N') + '.wav')
    & $ffmpeg -hide_banner -loglevel error -y -i $Clone -t 45 -ac 1 -ar 44100 -c:a pcm_s16le $tmpClone
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed converting clone clip: $Clone" }
    $cloneWav = $tmpClone
}

$outDir = 'C:\nvme\stt\tts'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $stem = if ($File) { [IO.Path]::GetFileNameWithoutExtension($File) } else { 'zonos' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutFile = Join-Path $outDir "$stem-$stamp.mp3"
} else {
    $OutFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
    $parent = Split-Path -Parent $OutFile
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
}

$tmpText = Join-Path ([IO.Path]::GetTempPath()) ("zonos-text-" + [guid]::NewGuid().ToString('N') + '.txt')
$tmpWav = Join-Path ([IO.Path]::GetTempPath()) ("zonos-out-" + [guid]::NewGuid().ToString('N') + '.wav')

$presets = @{
    Pitch  = @{ rate = 15.8; lufs = -17.2; fmax = 20500.0; temp = 0.92; top_p = 0.86; pause = 0.24; dynamic = 1 }
    Hyped  = @{ rate = 17.5; lufs = -16.5; fmax = 20500.0; temp = 0.92; top_p = 0.86; pause = 0.20; dynamic = 1 }
    Fast   = @{ rate = 20.5; lufs = -17.5; fmax = 20000.0; temp = 0.84; top_p = 0.80; pause = 0.14; dynamic = 0 }
    Normal = @{ rate = 15.5; lufs = -19.0; fmax = 19500.0; temp = 0.80; top_p = 0.76; pause = 0.28; dynamic = 0 }
    Calm   = @{ rate = 13.5; lufs = -22.0; fmax = 18000.0; temp = 0.70; top_p = 0.68; pause = 0.38; dynamic = 0 }
}
$pCfg = $presets[$Style]
$effRate = if ($SpeakingRate -gt 0) { $SpeakingRate } else { $pCfg.rate }
$effTemp = if ($Temperature -gt 0) { $Temperature } else { $pCfg.temp }
$effLufs = $pCfg.lufs
$effFmax = $pCfg.fmax
$effTopP = $pCfg.top_p
$effPause = $pCfg.pause
$effDynamic = $pCfg.dynamic

$pyScript = @'
import os, re, sys, time, wave, numpy as np, torch
from transformers import AutoModel

os.environ["CUDA_VISIBLE_DEVICES"] = ""
torch.set_num_threads(min(16, os.cpu_count() or 8))

model_dir, text_path, out_wav, voice, clone_wav, lang, seed_str, rate_s, lufs_s, fmax_s, temp_s, topp_s, pause_s, dyn_s = sys.argv[1:15]
seed = int(seed_str)
base_rate = float(rate_s)
base_lufs = float(lufs_s)
base_fmax = float(fmax_s)
base_temp = float(temp_s)
base_topp = float(topp_s)
base_pause = float(pause_s)
dynamic_mode = (dyn_s == "1")

with open(text_path, "r", encoding="utf-8") as f:
    raw = f.read().strip()

EMPHASIS_RE = re.compile(
    r"(automated\s*it|autom8edit|egenutveckla|nisch|automatiser|friktion|resultat|varför|slutmål|tidrapportering|endast|inte\s+traditionell)",
    re.IGNORECASE,
)

# In dynamic mode, render sentence-by-sentence so headings, key thesis points, questions,
# and supporting details get distinct speaking rates, loudness, and natural breath pauses.
def split_units(text):
    paras = [p.strip() for p in re.split(r"\r?\n\s*\r?\n", text) if p.strip()]
    units = []
    for p_idx, p in enumerate(paras):
        lines = [ln.strip() for ln in p.splitlines() if ln.strip()]
        for l_idx, ln in enumerate(lines):
            ln = re.sub(r"\s+", " ", ln).strip()
            if not dynamic_mode:
                units.append((ln, "normal", base_pause))
                continue
            sents = [s.strip() for s in re.split(r"(?<=[.!?])\s+", ln) if s.strip()]
            for s_idx, s in enumerate(sents):
                is_last_in_para = (l_idx == len(lines) - 1 and s_idx == len(sents) - 1)
                if len(s) <= 68 and (s.lower().startswith("avsnitt") or s.lower().startswith("paket ") or s.lower().startswith("affärsplan") or s.endswith(":")):
                    kind = "heading"
                    gap = 0.42
                elif s.endswith("!"):
                    kind = "punch"
                    gap = 0.36 if is_last_in_para else 0.28
                elif s.endswith("?"):
                    kind = "question"
                    gap = 0.36
                elif EMPHASIS_RE.search(s):
                    kind = "emphasis"
                    gap = 0.34 if is_last_in_para else 0.24
                else:
                    kind = "detail"
                    gap = 0.30 if is_last_in_para else 0.18
                units.append((s, kind, gap))
    return units

units = split_units(raw)
t0 = time.perf_counter()
model = AutoModel.from_pretrained(model_dir, trust_remote_code=True, dtype=torch.float32).to("cpu").eval()
print(f"[ZONOS] Loaded CPU model in {time.perf_counter()-t0:.2f}s ({len(units)} segment(s), dynamic={dynamic_mode})", flush=True)

spk_emb = None
if clone_wav:
    with wave.open(clone_wav, "rb") as wf:
        sr_c = wf.getframerate()
        raw_c = wf.readframes(wf.getnframes())
    arr = np.frombuffer(raw_c, dtype=np.int16).astype(np.float32) / 32768.0
    wav_t = torch.from_numpy(arr).unsqueeze(0)
    with torch.inference_mode():
        spk_emb = model.embed_speaker(wav_t, sr_c)
    print(f"[ZONOS] Cloned speaker embedding from {clone_wav} ({len(arr)/sr_c:.1f}s)", flush=True)

sr = 44100
parts = []
t_gen_start = time.perf_counter()
with torch.inference_mode():
    for i, (seg_text, kind, gap_sec) in enumerate(units, 1):
        # Pace & energy modulation per sentence role
        if kind == "heading":
            seg_rate, seg_lufs, seg_temp = max(12.8, base_rate - 1.8), base_lufs + 1.0, min(0.95, base_temp)
        elif kind == "punch":
            seg_rate, seg_lufs, seg_temp = max(13.8, base_rate - 0.8), base_lufs + 1.6, min(0.98, base_temp + 0.05)
        elif kind == "emphasis":
            seg_rate, seg_lufs, seg_temp = max(13.6, base_rate - 1.1), base_lufs + 1.1, min(0.96, base_temp + 0.03)
        elif kind == "question":
            seg_rate, seg_lufs, seg_temp = base_rate - 0.4, base_lufs + 0.6, min(0.96, base_temp + 0.04)
        elif kind == "detail":
            # Subtle rhythmic wave so consecutive sentences don't sit on one flat speed
            wave_offset = 0.6 if (i % 2 == 0) else -0.3
            seg_rate, seg_lufs, seg_temp = base_rate + 0.7 + wave_offset, base_lufs - 0.4, base_temp
        else:
            seg_rate, seg_lufs, seg_temp = base_rate, base_lufs, base_temp

        kwargs = {
            "language": lang,
            "seed": seed + i - 1,
            "condition_values": {"loudness": seg_lufs, "fmax": base_fmax, "speaking_rate": seg_rate},
            "temperature": seg_temp,
            "top_p": base_topp,
        }
        if spk_emb is not None:
            kwargs["speaker_embedding"] = spk_emb
        else:
            kwargs["voice"] = voice
        out = model.generate(seg_text, **kwargs)
        sr = int(out.sampling_rate)
        w = out.waveform.detach().cpu().float().numpy()
        if w.ndim > 1:
            w = w.squeeze()
        parts.append(w)
        if i < len(units):
            parts.append(np.zeros(int(sr * gap_sec), dtype=np.float32))
        if len(units) > 1:
            print(f"[ZONOS] {i}/{len(units)} [{kind} rate={seg_rate:.1f}] ({len(w)/sr:.1f}s)", flush=True)

full = np.concatenate(parts) if parts else np.zeros(1, dtype=np.float32)
pcm16 = (np.clip(full, -1.0, 1.0) * 32767.0).astype(np.int16)
with wave.open(out_wav, "wb") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    wf.writeframes(pcm16.tobytes())

dur = len(full) / sr
elapsed = time.perf_counter() - t_gen_start
print(f"[ZONOS] Synthesized {dur:.1f}s ({sr}Hz) in {elapsed:.1f}s (RTF={elapsed/max(dur,0.01):.2f}x)", flush=True)
'@

$tmpPy = Join-Path ([IO.Path]::GetTempPath()) ("zonos-run-" + [guid]::NewGuid().ToString('N') + '.py')
try {
    Set-Content -LiteralPath $tmpText -Value $Text -Encoding utf8
    Set-Content -LiteralPath $tmpPy -Value $pyScript -Encoding utf8
    $inv = [Globalization.CultureInfo]::InvariantCulture
    & $py $tmpPy $modelDir $tmpText $tmpWav $Voice $cloneWav $Language "$Seed" `
        $effRate.ToString($inv) $effLufs.ToString($inv) $effFmax.ToString($inv) `
        $effTemp.ToString($inv) $effTopP.ToString($inv) $effPause.ToString($inv) "$effDynamic"
    if ($LASTEXITCODE -ne 0) { throw "ZONOS3-Mini synthesis failed (exit $LASTEXITCODE)" }

    if ([IO.Path]::GetExtension($OutFile).ToLowerInvariant() -eq '.wav') {
        Move-Item -LiteralPath $tmpWav -Destination $OutFile -Force
    } else {
        & $ffmpeg -hide_banner -loglevel error -y -i $tmpWav -c:a libmp3lame -b:a 192k $OutFile
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg MP3 encode failed" }
    }
    Write-Output $OutFile

    if ($Play) {
        $vlc = 'C:\Program Files\VideoLAN\VLC\vlc.exe'
        if (Test-Path -LiteralPath $vlc -PathType Leaf) {
            Start-Process -FilePath $vlc -ArgumentList @('"' + $OutFile + '"')
        } else {
            Start-Process -FilePath $OutFile
        }
    }
} finally {
    Remove-Item -LiteralPath $tmpText, $tmpPy, $tmpWav -Force -ErrorAction SilentlyContinue
    if ($tmpClone) { Remove-Item -LiteralPath $tmpClone -Force -ErrorAction SilentlyContinue }
}
