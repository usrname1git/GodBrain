# GodBrain Voice Bridge (Brave MV3 Extension)

Dedicated, read/cart-only MV3 extension for steering your real, already-logged-in
`foodora.se` session in Brave without launching headless Playwright or exposing
`--remote-debugging-port`.

## Scope and safety

- Host permissions are restricted to `https://www.foodora.se/*`,
  `https://foodora.se/*`, and `http://127.0.0.1:8089/*`.
- Uses a dedicated bridge token (`logs/voice-bridge-token.txt`), separate from
  `GODBRAIN_API_TOKEN`.
- Hard-blocks clicking any payment/final-submit button (`Betala`, `Slutför`,
  `Place order`, `Swish`, `Klarna`, `BankID`). Always stops at cart/checkout and
  brings your Brave window to the front.

## One-time install in Brave

1. Open `brave://extensions` and enable **Developer mode**.
2. Click **Load unpacked** and select `brave_voice_bridge`.
3. In Command Center → **Voice** page, start **Voice Bridge (:8089)** and click
   **Copy Token**.
4. Open this extension's toolbar popup, paste the token, and click
   **Save & Connect**.

## Offline tests

```powershell
node --test .\brave_voice_bridge\foodora_matcher.test.mjs
```
