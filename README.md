# Project GodBrain

<img width="1294" height="640" alt="GodBrainHeroBanner" src="https://github.com/user-attachments/assets/6ac731ff-2771-4ff8-a81c-c86ba460e844" />

**Local-first AI workstation, shared MongoDB memory, pocket remote control, and native Windows systems tooling — zero cloud lock-in, zero subscriptions.**

**[Explore the Project Showcase](https://autom8ed.me/projects/)** &middot; **[Read Engineering Case Studies](https://autom8ed.me/case-studies/)** &middot; **[Developer &amp; Agent Docs](AGENTS.md)**

---

## Why GodBrain Exists

Cloud AI models get nerfed, rate-limited, or arbitrarily refuse legitimate systems engineering work — and every new chat starts with total amnesia.

GodBrain flips the stack: **models are swappable compute; your memory, tools, and verification stay 100% local on your machine.**

---

## Core Modules

### 1. Shared AI Memory &amp; Shelves (Local MongoDB)
- **Three strictly separated drawers:** Verified Golden Records (human-approved manual), Discussion Board (ongoing continuity), and Research Shelves (lab notes, SHA-256 hashes, disproven dead-ends).
- **Zero amnesia for local models:** Transforms a local 27B terminal model (`aai`) from stateless autocomplete into a conversational workstation partner that remembers your paths, commands, and ongoing work.
- **Hot-swap any AI mid-project:** Switch between local Qwen, Gemini, Claude, or GPT in 2 seconds — the next model reads the latest shelf state and picks up right where the last one stopped.
- *[Read the Shared AI Memory Case Study &rarr;](https://autom8ed.me/case-studies/shared-ai-memory/)*

### 2. Remote Controlling Your Computers ($0/mo)
- Control **Windows, macOS, or Linux** from **iPhone, iPad, or Android** with zero remote-desktop subscriptions or public port forwarding.
- Private **Tailscale Serve** mobile status dashboard (live GPU VRAM, model, SSH, Tailscale, and Speech/OCR status) paired with one-tap SSH shortcuts that start a stopped RustDesk backend on demand and verify readiness before connecting.
- *[Read the Pocket Remote Control Case Study &rarr;](https://autom8ed.me/case-studies/pocket-remote-control/)* &middot; *[Setup Guide](docs/phone-control.md)*

### 3. Command Center (Native Windows Tray App)
- One fast native Win32 interface (`scripts\Show-DeskMenu.ps1`) for local AI models, CPU OCR &amp; voice services, **hardware DDC monitor controls (Dell + Samsung)**, saved multi-monitor display layouts with hotkeys, AirPlay, and one-click CS2 gaming pause.
- *[View Command Center Screenshots &rarr;](https://autom8ed.me/projects/)* &middot; *[Command Center Guide](docs/desk-menu.md)*

### 4. GodBrain Desk Palette (0-VRAM Native Search &amp; Launcher)
- Native Win32/GDI C++17 launcher (`godbrain_core/cpp_tools/desk_palette.cpp`, **`Alt+Space`**) at **0.0 MB dedicated VRAM** and **~11 MB RAM** — replacing 570 MB VRAM WinUI launchers with zero subscriptions or third-party apps that can change or break overnight.
- Unifies instant **Voidtools Everything** NTFS file search, **`mon`** Dell/Samsung hardware DDC/CI monitor controls (`desk-monitor.exe`), read-only Win32 SCM **Services**, **`Win32` / `HRESULT` / `NTSTATUS`** error-code lookup, **`~/.ssh/config`** SSH launching, **0-GPU MongoDB vault recall** (`r <query>`), and local AI (`aai`).

### 5. Local Voice Assistant &amp; Cart-Only Browser Bridge (CPU-First)
- Fully local CPU speech pipeline (**faster-whisper STT** + **Piper TTS** on `:8001` + native C++ WASAPI mic capture `desk-voice.exe`) triggered globally via **`Win+V`** — zero cloud subscriptions, zero vendor lock-in, and fully owned locally.
- Deterministic CPU intent router (`scripts/voice_assistant.py`, `:8089`) for OS commands and a scoped MV3 Brave bridge (`brave_voice_bridge/`) that searches live `foodora.se` deals, applies modifiers, and stops safely at checkout (hard-blocked from final payment).

### 6. GodBrain Workspace
- Visual mind-map and 7-shelf browser workspace (`http://127.0.0.1:8083/workspace`) over your local MongoDB vault, with source-bound record inspection and a local assistant.

### 7. Native C++ Kernel &amp; Model-Agnostic Execution
- Native loopback C++ kernel (`godbrain_core/cpp_kernel/`, `:8083`) and C++ RAG service (`:8084`) — no 40-server MCP sprawl.
- Unified loopback `/api/exec` boundary supporting `pwsh` and `cmd` at `user`, `admin`, and `ti` (TrustedInstaller) behind bearer auth, in-memory time/run-capped leases (`X minutes` or `Y executions`), 1-shot SHA-256 tickets, and append-only `logs/priv-audit.jsonl`.

### 8. Reclaim11 &amp; Windows Engineering Tools
- **[Reclaim11](godbrain_core/reclaim11/README.md):** Windows 11 maintenance &amp; debloat kit with separate beginner and power-user modes, preflight checks, and rollback gates.
- **CPU OCR:** Local EasyOCR on `:8001` integrated into Command Center Research and mobile capture workflows.

---

## Featured Case Studies

Real-world proof backed by raw packet captures, boardview netlists, and CapFrameX telemetry:

- **[Shared Local AI Memory &amp; C++ Kernel](https://autom8ed.me/case-studies/shared-ai-memory/)** — Local MongoDB multi-model memory + scoped TI execution leases.
- **[Z790 Apex Encore BIOS/CSME &amp; 6,721-Part Boardview](https://autom8ed.me/case-studies/z790-bios-boardview/)** — Decrypting the factory `.fz` blueprint and matching a 1 mm phone photo to `SR104`.
- **[CS2 9800X3D: Core 0 Exclusion vs. Process Lasso](https://autom8ed.me/case-studies/cs2-core0-process-lasso/)** — CapFrameX proof: `+14.9%` 0.01% lows and `-47%` worst-frame spikes vs. Process Lasso's `+70%` regression.
- **[Windows Bluetooth on the Raw HCI Wire](https://autom8ed.me/case-studies/windows-bluetooth-hci/)** — Raw `bthport.sys` ETW + `-35 dB` Wi-Fi RSSI diff solving two silent BT failures without reinstalling drivers.

---

## For Developers &amp; AI Agents

All build commands, architecture invariants, trust boundaries, and component scopes live in the technical docs:

- **[`AGENTS.md`](AGENTS.md)** — Canonical architecture, security invariants, and build/test commands by subtree.
- **[`docs/architecture/current.md`](docs/architecture/current.md)** — Detailed C++ kernel, Alexandria RAG, and endpoint reference.
- **[`docs/desk-menu.md`](docs/desk-menu.md)** — Command Center, monitor DDC, and display-layout documentation.
- **[`docs/phone-control.md`](docs/phone-control.md)** — iPhone/Android Tailscale Serve + SSH + RustDesk setup.