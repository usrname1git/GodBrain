<#
.SYNOPSIS
    Local 48 kHz Swedish/English TTS & controllable voice cloning via OpenBMB VoxCPM2 (2B, Apache 2.0).

.DESCRIPTION
    Uses C:\nvme\VoxCPM2 on your RTX 4080 GPU (~7-8 GB VRAM) for studio-grade 48 kHz native
    Swedish and English speech with natural-language style control ("confident, slightly faster")
    and zero-shot voice cloning from C:\nvme\stt\recordings\.
    Respects the single-GPU-slot rule: fails closed if Qwen on :8888 is occupying VRAM unless
    free VRAM is sufficient (~7500 MiB).

.EXAMPLE
    vox "Hej! Det här är Automated IT i 48 kilohertz." -Clone myvoice -Style "energetic, confident, slightly faster" -Play
    vox -File .\draft.txt -Clone myvoice -Style "confident, natural Swedish founder pace" -Play
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Text = '',
    [string]$File = '',
    [string]$Clone = '',
    [string]$PromptText = '',
    [string]$Style = 'confident, energetic, natural conversational pace',
    [double]$CfgValue = 2.0,
    [int]$Steps = 10,
    [string]$OutFile = '',
    [switch]$Play
)

$ErrorActionPreference = 'Stop'
$py = 'C:\nvme\python-tools\voxcpm\Scripts\python.exe'
$modelDir = 'C:\nvme\VoxCPM2'
$ffmpeg = 'C:\Tools\ffmpeg\ffmpeg.exe'
if (-not (Test-Path -LiteralPath $py -PathType Leaf)) { throw "VoxCPM venv missing: $py" }
if (-not (Test-Path -LiteralPath $modelDir -PathType Container)) { throw "VoxCPM2 weights missing: $modelDir" }

# Respect the 1-GPU-slot rule: check free VRAM before loading the 2B GPU model
$freeMiB = 0
try {
    $rawFree = (& nvidia-smi --query-gpu=memory.free --format=csv,noheader,nounits | Select-Object -First 1).Trim()
    [void][int]::TryParse($rawFree, [ref]$freeMiB)
} catch {}
if ($freeMiB -gt 0 -and $freeMiB -lt 7000) {
    throw "Not enough free VRAM for VoxCPM2 (${freeMiB} MiB free, need ~7500 MiB). Pause/stop Qwen on :8888 first (Command Center -> Model -> Stop), then re-run 'vox'."
}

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
    # VoxCPM2 accepts clean 16kHz-48kHz mono reference clips (cap at 20s for fast, clean cloning)
    $tmpClone = Join-Path ([IO.Path]::GetTempPath()) ("voxcpm-ref-" + [guid]::NewGuid().ToString('N') + '.wav')
    & $ffmpeg -hide_banner -loglevel error -y -i $Clone -t 20 -ac 1 -ar 24000 -c:a pcm_s16le $tmpClone
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed converting reference clip: $Clone" }
    $cloneWav = $tmpClone
}

$outDir = 'C:\nvme\stt\tts'
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $stem = if ($File) { [IO.Path]::GetFileNameWithoutExtension($File) + '-voxcpm2' } else { 'voxcpm2' }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutFile = Join-Path $outDir "$stem-$stamp.mp3"
} else {
    $OutFile = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile)
    $parent = Split-Path -Parent $OutFile
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
}

$tmpText = Join-Path ([IO.Path]::GetTempPath()) ("voxcpm-text-" + [guid]::NewGuid().ToString('N') + '.txt')
$tmpWav = Join-Path ([IO.Path]::GetTempPath()) ("voxcpm-out-" + [guid]::NewGuid().ToString('N') + '.wav')

$pyScript = @'
import re, sys, time, numpy as np, soundfile as sf
from voxcpm import VoxCPM

model_dir, text_path, out_wav, ref_wav, prompt_text, style, cfg_s, steps_s = sys.argv[1:9]
cfg_value = float(cfg_s)
steps = int(steps_s)

with open(text_path, "r", encoding="utf-8") as f:
    raw = f.read().strip()

def split_chunks(text, max_len=320):
    paras = [p.strip() for p in re.split(r"\r?\n\s*\r?\n", text) if p.strip()]
    chunks = []
    for p in paras:
        p = re.sub(r"\s+", " ", p).strip()
        if len(p) <= max_len:
            chunks.append(p)
            continue
        sents = re.split(r"(?<=[.!?])\s+", p)
        buf = ""
        for s in sents:
            if not buf:
                buf = s
            elif len(buf) + 1 + len(s) <= max_len:
                buf += " " + s
            else:
                chunks.append(buf)
                buf = s
        if buf:
            chunks.append(buf)
    return chunks

chunks = split_chunks(raw)
t0 = time.perf_counter()
model = VoxCPM.from_pretrained(model_dir, load_denoiser=False)
sr = int(model.tts_model.sample_rate)
print(f"[VOXCPM2] Loaded on GPU in {time.perf_counter()-t0:.2f}s ({sr}Hz, {len(chunks)} chunk(s))", flush=True)

pause = np.zeros(int(sr * 0.22), dtype=np.float32)
parts = []
t_gen = time.perf_counter()
for i, ch in enumerate(chunks, 1):
    gen_text = f"({style}){ch}" if (style and not prompt_text) else ch
    kwargs = {
        "text": gen_text,
        "cfg_value": cfg_value,
        "inference_timesteps": steps,
        "normalize": False,
        "denoise": False,
    }
    if ref_wav:
        kwargs["reference_wav_path"] = ref_wav
        if prompt_text:
            kwargs["prompt_wav_path"] = ref_wav
            kwargs["prompt_text"] = prompt_text
    wav = model.generate(**kwargs)
    w = np.asarray(wav, dtype=np.float32).squeeze()
    parts.append(w)
    if i < len(chunks):
        parts.append(pause)
    if len(chunks) > 1:
        print(f"[VOXCPM2] Chunk {i}/{len(chunks)} ({len(w)/sr:.1f}s)", flush=True)

full = np.concatenate(parts) if parts else np.zeros(1, dtype=np.float32)
sf.write(out_wav, full, sr)
dur = len(full) / sr
elapsed = time.perf_counter() - t_gen
print(f"[VOXCPM2] Synthesized {dur:.1f}s ({sr}Hz) in {elapsed:.1f}s (RTF={elapsed/max(dur,0.01):.2f}x)", flush=True)
'@

$tmpPy = Join-Path ([IO.Path]::GetTempPath()) ("voxcpm-run-" + [guid]::NewGuid().ToString('N') + '.py')
try {
    Set-Content -LiteralPath $tmpText -Value $Text -Encoding utf8
    Set-Content -LiteralPath $tmpPy -Value $pyScript -Encoding utf8
    $inv = [Globalization.CultureInfo]::InvariantCulture
    & $py $tmpPy $modelDir $tmpText $tmpWav $cloneWav $PromptText $Style $CfgValue.ToString($inv) "$Steps"
    if ($LASTEXITCODE -ne 0) { throw "VoxCPM2 synthesis failed (exit $LASTEXITCODE)" }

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
