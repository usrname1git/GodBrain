document.addEventListener('DOMContentLoaded', () => {
  const bridgeState = document.getElementById('bridge-state');
  const tabState = document.getElementById('tab-state');
  const detailLine = document.getElementById('detail-line');
  const tokenInput = document.getElementById('token-input');
  const saveBtn = document.getElementById('save-btn');
  const testBtn = document.getElementById('test-btn');
  const testOut = document.getElementById('test-out');

  chrome.storage.local.get(['voice_bridge_token'], (stored) => {
    if (stored && stored.voice_bridge_token) {
      tokenInput.value = stored.voice_bridge_token;
    }
  });

  function refresh() {
    chrome.runtime.sendMessage({ type: 'get_status' }, (st) => {
      if (!st) return;
      if (st.connected) {
        bridgeState.textContent = 'Connected';
        bridgeState.className = 'ok';
      } else {
        bridgeState.textContent = st.lastError || 'Offline';
        bridgeState.className = 'err';
      }
      tabState.textContent = st.tabUrl ? 'Open' : 'Not open';
      tabState.title = st.tabUrl || '';
      detailLine.textContent = st.tabUrl
        ? `Target: ${st.tabUrl.slice(0, 48)}`
        : 'Open foodora.se in Brave; cart-only mode never clicks Pay.';
    });
  }

  saveBtn.addEventListener('click', () => {
    const token = tokenInput.value.trim();
    chrome.storage.local.set({ voice_bridge_token: token }, () => {
      chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
        setTimeout(refresh, 400);
      });
    });
  });

  testBtn.addEventListener('click', () => {
    testOut.hidden = false;
    testOut.textContent = 'Scanning foodora.se deals...';
    chrome.runtime.sendMessage({ type: 'test_deals' }, (resp) => {
      if (!resp || !resp.ok) {
        testOut.textContent = `Error: ${resp?.error || 'no response'}`;
        return;
      }
      const deals = resp.result?.deals || [];
      if (!deals.length) {
        testOut.textContent = `Scanned ${resp.result?.total_scanned || 0} cards; no burger deals extracted on current view.`;
        return;
      }
      testOut.textContent = deals
        .map((d, i) => `${i + 1}. ${d.name} — ${d.deal || 'no badge'} (${d.rating || '?'}★, ${d.eta || '?'})`)
        .join('\n');
    });
  });

  refresh();
});
