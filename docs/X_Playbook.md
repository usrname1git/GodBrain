# X (Twitter) Technical Growth Playbook

Evidence-backed playbook built from your 90-day X analytics export (`Sep 3 – Dec 1, 2026`, `account_overview_analytics.csv`).

---

## 1. Baseline Numbers (Sep 3 – Dec 1, 2026)

| Metric (90d total) | Value | Signal |
|---|---|---|
| Impressions | `106,435` | Strong organic reach despite almost zero original posts |
| **Create Post (original posts)** | **`3` total (`0` since Sep 13)** | **Single biggest bottleneck** |
| Likes / Replies / Engagements | `380` / `184` / `849` (`0.80%` ER) | Healthy engagement on replies |
| **Bookmarks** | **`79` (`20.8%` Bookmark-to-Like)** | **Elite utility signal** (typical accounts are 2–5%) |
| **Reposts / Shares** | **`4` / `3`** | Choked because replies almost never get reposted |
| **Profile Visits → New Follows** | **`199` → `48` (`+36` net, `24.1%` conv)** | **1 in 4 profile visitors follows you** |
| Profile Visits / Impressions | `0.19%` | Low purely because replies keep readers on someone else's post |

**Proof inside your own CSV:**
- **#1 Impression day (`Sep 13`: `15,373` imp)** = the only day with `2` original posts.
- **#1 Follow day (`Sep 17`: `+6` follows, `15` profile visits, `13` bookmarks)** = high-bookmark drop with media (`48` media views).
- **#2 Impression day (`Nov 9`: `9,683` imp, `11` profile visits)** = **`554` media views** (chart/screenshot).

---

## 2. Core Mechanics (What Actually Moves the Needle)

1. **Optimize for Bookmarks + Reposts + Profile Clicks — ignore Likes.**
   - X's distribution weights Bookmarks, Reposts, and Replies with media far higher than passive Likes.
   - You already convert **24.1%** of profile visitors into followers; your only job is getting people to click your profile.
2. **Ship 2–4 standalone original posts per week.**
   - Stop donating your best troubleshooting/benchmark material exclusively to replies. Post it on your own timeline first, then link/quote it in relevant replies.
3. **Every technical post ships with 1–2 hard-evidence visuals.**
   - CapFrameX tables, frametime histograms, raw HCI/ETW snippets, boardview-vs-photo overlays, or terminal receipts. No stock graphics, no AI slop.
4. **Lead with the counter-intuitive delta in line 1.**
   - State the myth vs. measured result in the first two lines (above the "Show more" fold), then drop the proof.
5. **Reply-to-Profile funnel.**
   - When you drop a sharp reply under a big hardware/Windows/AI thread, quote-tweet or link your own standalone benchmark/case-study post when relevant.

---

## 3. Repeatable Post Formats (No Corporate Fluff)

### Format A — "What the Wire Actually Showed" (Troubleshooting Case Study)
- **Hook:** Symptom everyone hates + why the standard Reddit/support advice is wrong.
- **Proof (image):** Exact tool output (ETW trace, RSSI diff, SMART/CapFrameX chart, disassembly).
- **Takeaway:** 3-bullet root cause + exact fix command. *(Drives huge Bookmarks.)*

### Format B — "Fool's Gold Metric" (Benchmark Myth-Bust)
- **Hook:** Everyone compares Average FPS / 1% lows and misses a 50–70% worst-frame regression.
- **Proof (image):** Side-by-side CapFrameX table (`0.01%` lows, worst spike ms, >5 ms frame count).
- **Takeaway:** Exact one-variable change + link to repo/script. *(Drives Reposts + Debates + Follows.)*

### Format C — "AI Engineering That Isn't Toy Demos"
- **Hook:** Concrete real-world hardware/systems problem solved end-to-end (photo → encrypted blueprint, or local MongoDB multi-model memory).
- **Proof (image):** Side-by-side visual or architecture diagram.
- **Takeaway:** Why owning your memory/kernel locally beats getting rugged by one cloud provider.

---

## 4. Ready-to-Post Backlog (Pulled From Verified Work)

1. **Bluetooth on Windows vs. Apple (Shale Speaker — HIGHEST RELATABILITY):**
   - *Angle:* Why cheap Classic Bluetooth speakers (Zhuhai JieLi single-slot SoC) constantly ghost Windows when an iPhone/Watch is nearby (even with Control Center BT "off"), AND how a raw `bthport.sys` HCI ETW capture + a `-35 dB` Wi-Fi RSSI diff caught a popped ASUS Q-Antenna plug in 60 seconds.
   - *Visual:* Screenshot of `netsh wlan show interfaces` (`-31 dBm` vs `-66 dBm`) + the 3-step diagnostic split & `BluetoothDevicePairing pair-by-mac` one-liner.
2. **CS2 Core 0 Exclusion + Why Process Lasso Hurts 0.01% Lows:**
   - *Angle:* Average FPS (`811` vs `808`) and 1% lows (`320` vs `321`) look identical—fool's gold. Meanwhile Process Lasso dropped `0.01%` lows (`200.3` → `184.1`) and spiked worst-frame latency by **+70%** (`5.77 ms` → `9.82 ms`) vs. zero-resident OS affinity (`Start-CS2-Affinity.ps1`).
   - *Visual:* `Final_Results.png` + `Frametime_Spikes_and_stuttering.png` from `C:\Users\autismo\Pictures\CS2_CPU_Affinity`.
3. **iPhone Photo → Encrypted 6,721-Part Motherboard Blueprint (Z790 SR104):**
   - *Angle:* Normie-friendly breakdown of matching a zoomed-in phone photo of a 1 mm × 0.5 mm unlabeled pad against a decrypted ASUS `.fz` boardview—and finding wider spaced probe points (`SR98 <-> SR29/SR458`) on the same net.
   - *Visual:* Cropped `SR104.png` next to the OpenBoardView net highlight.
4. **Local MongoDB Multi-Model Shared Memory (Why Never to Lock Into One AI Provider):**
   - *Angle:* Hot-swapping Gemini / Claude / GPT / local Qwen mid-project via one local MongoDB (Golden Records + Discussion + Research shelves) so dead-ends stay dead and provider nerfs/refusals can't brick your workflow.
5. **Model-Agnostic C++ Kernel TrustedInstaller Leases (`/api/exec`):**
   - *Angle:* Giving *any* local or cloud agent scoped `user`/`admin`/`ti` (`wsudo -T`) execution bounded by `X minutes OR Y runs` + 1-shot SHA-256 tickets + JSONL audit—zero MCP bloat, zero permanent ambient TI.
