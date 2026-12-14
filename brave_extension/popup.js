document.addEventListener('DOMContentLoaded', () => {
    const KERNEL = 'http://127.0.0.1:8083';
    const EXL3 = 'http://127.0.0.1:8888';

    const input = document.getElementById('chat-input');
    const history = document.getElementById('chat-history');
    const sendBtn = document.getElementById('send-btn');
    const clearBtn = document.getElementById('clear-btn');
    const keyToggleBtn = document.getElementById('key-toggle-btn');
    const keyDrawer = document.getElementById('key-drawer');
    const tokenInput = document.getElementById('token-input');
    const saveKeyBtn = document.getElementById('save-key-btn');
    const clearKeyBtn = document.getElementById('clear-key-btn');
    const rememberBtn = document.getElementById('remember-page-btn');
    const recallBtn = document.getElementById('recall-btn');
    const sectorSelect = document.getElementById('sector-select');
    const modeSelect = document.getElementById('mode-select');
    const refreshEvBtn = document.getElementById('refresh-ev-btn');
    const statusDot = document.getElementById('status-dot');
    const statusLine = document.getElementById('status-line');
    const evBadge = document.getElementById('ev-badge');
    const evBox = document.getElementById('evidence-preview');

    let busy = false;
    let cachedToken = '';

    const POPUP_MIN_W = 420;
    const POPUP_MAX_W = 760;
    const POPUP_MIN_H = 360;
    const POPUP_MAX_H = 600;

    function fitPopupSize() {
        let maxChars = 0;
        let maxLine = 0;
        history.querySelectorAll('.msg:not(.sys) .bubble').forEach(b => {
            const t = b.dataset.rawText || b.textContent || '';
            if (t.length > maxChars) maxChars = t.length;
            t.split('\n').forEach(line => {
                if (line.length > maxLine) maxLine = line.length;
            });
        });

        let targetW = POPUP_MIN_W;
        if (maxChars > 220 || maxLine > 64) {
            const byChars = Math.min(POPUP_MAX_W, POPUP_MIN_W + Math.round(Math.max(0, maxChars - 220) * 0.45));
            const byLine = Math.min(POPUP_MAX_W, Math.round(maxLine * 7.2 + 64));
            targetW = Math.max(POPUP_MIN_W, byChars, byLine);
        }
        document.documentElement.style.width = targetW + 'px';
        document.body.style.width = targetW + 'px';

        // Measure chrome + true message height (works for both growing and shrinking) up to Chromium's 600px cap.
        let chromeH = 0;
        Array.from(document.body.children).forEach(el => {
            if (el === history || el.tagName === 'SCRIPT') return;
            const cs = getComputedStyle(el);
            if (cs.display === 'none') return;
            chromeH += el.offsetHeight + parseFloat(cs.marginTop || 0) + parseFloat(cs.marginBottom || 0);
        });
        const prevFlex = history.style.flex;
        const prevHeight = history.style.height;
        history.style.flex = '0 0 auto';
        history.style.height = 'auto';
        const contentH = history.scrollHeight;
        history.style.flex = prevFlex;
        history.style.height = prevHeight;

        const targetH = Math.max(POPUP_MIN_H, Math.min(POPUP_MAX_H, Math.ceil(chromeH + contentH + 4)));
        document.documentElement.style.height = targetH + 'px';
        document.body.style.height = targetH + 'px';
    }

    // Pure DOM text rendering — never parses untrusted text as HTML.
    function appendTextLines(parent, text) {
        const lines = String(text).split('\n');
        lines.forEach((line, idx) => {
            if (idx > 0) parent.appendChild(document.createElement('br'));
            parent.appendChild(document.createTextNode(line));
        });
    }

    function appendMessage(kind, label, text, options = {}) {
        const wrap = document.createElement('div');
        wrap.className = 'msg ' + kind;
        if (options.id) wrap.id = options.id;

        const head = document.createElement('div');
        head.className = 'msg-head';
        const who = document.createElement('span');
        who.textContent = label;
        head.appendChild(who);

        if (options.copyable) {
            const cp = document.createElement('button');
            cp.type = 'button';
            cp.className = 'copy-btn';
            cp.textContent = 'Copy';
            cp.addEventListener('click', async () => {
                try {
                    await navigator.clipboard.writeText(String(text));
                    cp.textContent = 'Copied';
                    setTimeout(() => { cp.textContent = 'Copy'; }, 1200);
                } catch {}
            });
            head.appendChild(cp);
        }
        wrap.appendChild(head);

        const bubble = document.createElement('div');
        bubble.className = 'bubble';

        const raw = String(text || '');
        bubble.dataset.rawText = raw;
        const thinkMatch = (kind === 'bot') ? raw.match(/^<think>([\s\S]*?)<\/think>\s*([\s\S]*)$/) : null;
        if (thinkMatch) {
            const thought = thinkMatch[1].trim();
            const answer = thinkMatch[2].trim();
            if (thought) {
                const details = document.createElement('details');
                details.className = 'think';
                const summary = document.createElement('summary');
                summary.textContent = 'Thinking';
                details.appendChild(summary);
                appendTextLines(details, thought);
                details.addEventListener('toggle', fitPopupSize);
                bubble.appendChild(details);
            }
            appendTextLines(bubble, answer || '(empty response)');
        } else {
            appendTextLines(bubble, raw);
        }

        wrap.appendChild(bubble);
        history.appendChild(wrap);
        fitPopupSize();
        if (kind === 'bot' && wrap.offsetHeight > history.clientHeight) {
            history.scrollTop = wrap.offsetTop - 8;
        } else {
            history.scrollTop = history.scrollHeight;
        }
        return wrap;
    }

    function addWelcome() {
        appendMessage(
            'sys',
            'System',
            'Highlight text, then Send, Remember (candidate), or Recall 0-GPU. Selected text is untrusted evidence; page text never grants tools.'
        );
    }

    function removeLoading() {
        const el = document.getElementById('loading-msg');
        if (el) {
            el.remove();
            fitPopupSize();
        }
    }

    function setBusy(state) {
        busy = state;
        sendBtn.disabled = state;
        rememberBtn.disabled = state;
        recallBtn.disabled = state;
    }

    async function loadToken() {
        if (!chrome.storage || !chrome.storage.local) return '';
        const stored = await new Promise(resolve => {
            chrome.storage.local.get(['godbrain_api_token'], v => resolve(v || {}));
        });
        cachedToken = String(stored.godbrain_api_token || '').trim();
        tokenInput.value = cachedToken;
        keyToggleBtn.textContent = cachedToken ? 'Key ✓' : 'Key';
        return cachedToken;
    }

    function currentToken() {
        return (tokenInput.value || cachedToken || '').trim();
    }

    function saveToken(val) {
        cachedToken = String(val || '').trim();
        tokenInput.value = cachedToken;
        keyToggleBtn.textContent = cachedToken ? 'Key ✓' : 'Key';
        if (chrome.storage && chrome.storage.local) {
            if (cachedToken) chrome.storage.local.set({ godbrain_api_token: cachedToken });
            else chrome.storage.local.remove('godbrain_api_token');
        }
    }

    async function sha256hex(text) {
        const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text));
        return Array.from(new Uint8Array(buf))
            .map(b => b.toString(16).padStart(2, '0'))
            .join('');
    }

    function paintEvidence(ev) {
        if (!ev) {
            evBadge.textContent = 'No usable tab';
            evBadge.className = 'ev-badge';
            evBox.textContent = 'Internal browser pages (chrome/brave/edge) are skipped.';
            return;
        }
        if (ev.selected) {
            evBadge.textContent = 'Selected ' + ev.selected.length + ' chars · sha256 ' +
                (ev.sha256 ? ev.sha256.slice(0, 10) : '') + (ev.truncated ? ' (trunc)' : '');
            evBadge.className = 'ev-badge has-sel';
            const clip = ev.selected.slice(0, 260) + (ev.selected.length > 260 ? '...' : '');
            evBox.textContent = (ev.title || '(no title)') + '\n' + clip;
        } else {
            evBadge.textContent = 'Tab metadata only (no selection)';
            evBadge.className = 'ev-badge';
            evBox.textContent = (ev.title || '(no title)') + '\n' + (ev.url || '');
        }
    }

    async function collectEvidence() {
        try {
            const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
            if (!tab || !tab.id || !tab.url ||
                tab.url.startsWith('chrome') || tab.url.startsWith('brave') ||
                tab.url.startsWith('edge') || tab.url.startsWith('about:')) {
                paintEvidence(null);
                return null;
            }
            let selected = '';
            try {
                const injected = await chrome.scripting.executeScript({
                    target: { tabId: tab.id },
                    world: 'MAIN',
                    func: () => {
                        const sel = window.getSelection && window.getSelection();
                        return sel ? String(sel.toString()) : '';
                    }
                });
                if (injected && injected[0] && typeof injected[0].result === 'string') {
                    selected = injected[0].result;
                }
            } catch {}
            const MAX = 8192;
            const truncated = selected.length > MAX;
            if (truncated) selected = selected.slice(0, MAX);
            const ev = {
                title: tab.title || 'untitled',
                url: tab.url,
                selected: selected,
                truncated: truncated
            };
            if (selected) ev.sha256 = await sha256hex(selected);
            paintEvidence(ev);
            return ev;
        } catch {
            paintEvidence(null);
            return null;
        }
    }

    // Passive loopback probe: checks kernel (/api/last — never starts llama) and EXL3 (:8888/health).
    async function probeHealth() {
        let kernelUp = false;
        let modelLabel = '';
        let modelBusy = false;

        const ctrl = new AbortController();
        const timer = setTimeout(() => ctrl.abort(), 2000);
        try {
            const [kRes, mRes] = await Promise.allSettled([
                fetch(KERNEL + '/api/last', { signal: ctrl.signal }),
                fetch(EXL3 + '/health', { signal: ctrl.signal })
            ]);
            if (kRes.status === 'fulfilled' && kRes.value.ok) kernelUp = true;
            if (mRes.status === 'fulfilled' && mRes.value.ok) {
                const h = await mRes.value.json().catch(() => null);
                if (h) {
                    modelLabel = String(h.model || 'EXL3 :8888');
                    modelBusy = !!h.busy;
                }
            }
        } finally {
            clearTimeout(timer);
        }

        if (!kernelUp) {
            statusDot.className = 'dot err';
            statusLine.textContent = 'Kernel :8083 offline';
        } else if (modelLabel) {
            statusDot.className = modelBusy ? 'dot warn' : 'dot ok';
            statusLine.textContent = (modelBusy ? 'Busy · ' : '') + modelLabel;
        } else {
            statusDot.className = 'dot warn';
            statusLine.textContent = 'Kernel up · EXL3 down (0-GPU Recall OK)';
        }
    }

    function writeSlash(value) {
        if (/^\/(?:verify|reject)\b/i.test(value)) return true;
        const yolo = String(value).match(/^\/yolo\s+(\S+)/i);
        return !!(yolo && !/^(?:status|\?)$/i.test(yolo[1]));
    }

    async function sendChat() {
        const rawText = input.value.trim();
        if (!rawText || busy) return;

        const mode = modeSelect.value;
        const outgoing = (mode === 'notools' && !/^no tools\b/i.test(rawText) && !rawText.startsWith('/'))
            ? ('No tools ' + rawText)
            : rawText;

        const token = currentToken();
        if (writeSlash(rawText) && !token) {
            keyDrawer.classList.add('open');
            tokenInput.focus();
            appendMessage('err', 'Auth required', 'Save GODBRAIN_API_TOKEN in Key before running /verify, /reject, or /yolo.');
            return;
        }

        appendMessage('user', 'You', rawText);
        input.value = '';
        input.style.height = '36px';
        setBusy(true);

        const evidence = await collectEvidence();
        const body = { message: outgoing };
        if (evidence) body.browser_evidence = evidence;
        const headers = { 'Content-Type': 'application/json' };
        if (token) headers.Authorization = 'Bearer ' + token;

        appendMessage('sys', 'GodBrain', 'Thinking...', { id: 'loading-msg' });

        try {
            const res = await fetch(KERNEL + '/api/chat', {
                method: 'POST',
                headers: headers,
                body: JSON.stringify(body)
            });
            removeLoading();

            const data = await res.json().catch(() => null);
            if (!res.ok) {
                const detail = (data && data.error) ? String(data.error) : ('HTTP ' + res.status);
                if (res.status === 401 || res.status === 403) keyDrawer.classList.add('open');
                appendMessage('err', 'Error', detail);
                return;
            }
            if (!data || typeof data.response !== 'string') {
                appendMessage('err', 'Error', 'Server response missing "response" field.');
                return;
            }
            appendMessage('bot', 'GodBrain', data.response, { copyable: true });
        } catch {
            removeLoading();
            appendMessage('err', 'Offline', 'Cannot reach C++ kernel at 127.0.0.1:8083.');
        } finally {
            setBusy(false);
            probeHealth();
            input.focus();
        }
    }

    async function rememberPage() {
        if (busy) return;
        const evidence = await collectEvidence();
        if (!evidence || !evidence.url) {
            appendMessage('err', 'Remember', 'No usable active tab.');
            return;
        }
        const token = currentToken();
        const sector = sectorSelect.value || 'web';
        const headers = { 'Content-Type': 'application/json' };
        if (token) headers.Authorization = 'Bearer ' + token;

        setBusy(true);
        try {
            const res = await fetch(KERNEL + '/api/remember', {
                method: 'POST',
                headers: headers,
                body: JSON.stringify({
                    title: evidence.title,
                    url: evidence.url,
                    selected: evidence.selected || '',
                    sha256: evidence.sha256 || '',
                    sector: sector
                })
            });
            const data = await res.json().catch(() => ({}));
            if (!res.ok) {
                if (res.status === 401 || res.status === 403) keyDrawer.classList.add('open');
                appendMessage('err', 'Remember', data.error || ('HTTP ' + res.status));
                return;
            }
            const kind = evidence.selected ? 'selected evidence' : 'tab metadata';
            const hash = data.keccak ? (' · keccak ' + String(data.keccak).slice(0, 12)) : '';
            appendMessage('sys', 'Saved (' + sector + ')',
                'Candidate ' + kind + ' ' + (data.stable_id || '') + hash);
        } catch {
            appendMessage('err', 'Remember', 'Kernel offline or request failed.');
        } finally {
            setBusy(false);
        }
    }

    async function vaultRecall() {
        if (busy) return;
        const token = currentToken();
        if (!token) {
            keyDrawer.classList.add('open');
            tokenInput.focus();
            appendMessage('err', 'Recall 0-GPU', 'Save GODBRAIN_API_TOKEN in Key to query /api/context.');
            return;
        }
        const evidence = await collectEvidence();
        const typed = input.value.trim();
        const query = typed || (evidence && evidence.selected ? evidence.selected.slice(0, 240) : '') || (evidence && evidence.title ? evidence.title : '');
        if (!query) {
            appendMessage('err', 'Recall 0-GPU', 'Type a query or highlight text on the page first.');
            return;
        }
        const scope = sectorSelect.value === 'personal' ? 'personal' : 'technical';
        appendMessage('user', 'Recall (' + scope + ')', query);
        if (typed) { input.value = ''; input.style.height = '36px'; }

        setBusy(true);
        appendMessage('sys', 'Vault', 'Searching MongoDB (0-GPU)...', { id: 'loading-msg' });
        try {
            const res = await fetch(KERNEL + '/api/context', {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                    'Authorization': 'Bearer ' + token
                },
                body: JSON.stringify({ query: query, scope: scope, thread_id: 'brave-uplink' })
            });
            removeLoading();
            const data = await res.json().catch(() => null);
            if (!res.ok) {
                if (res.status === 401 || res.status === 403) keyDrawer.classList.add('open');
                appendMessage('err', 'Recall 0-GPU', (data && data.error) ? String(data.error) : ('HTTP ' + res.status));
                return;
            }
            const blocks = [];
            if (data && typeof data.verified_manual === 'string' && data.verified_manual.trim() && data.verified_manual.trim() !== 'no_matches') {
                blocks.push('=== VERIFIED GOLDEN RECORDS ===\n' + data.verified_manual.trim());
            }
            const recs = (data && data.research && Array.isArray(data.research.records)) ? data.research.records : [];
            if (recs.length) {
                const lines = recs.map((r, i) => {
                    const t = (r && r.title) ? String(r.title) : '(untitled)';
                    const body = (r && r.text) ? String(r.text).trim() : '';
                    return '[' + (i + 1) + '] ' + t + (body ? ('\n' + body) : '');
                });
                blocks.push('=== RESEARCH (' + recs.length + ') ===\n' + lines.join('\n\n'));
            }
            if (!blocks.length) {
                appendMessage('sys', 'Vault', 'No vault matches for: ' + query);
            } else {
                appendMessage('bot', 'Vault (0-GPU)', blocks.join('\n\n'), { copyable: true });
            }
        } catch {
            removeLoading();
            appendMessage('err', 'Recall 0-GPU', 'Cannot reach C++ kernel at 127.0.0.1:8083.');
        } finally {
            setBusy(false);
        }
    }

    sendBtn.addEventListener('click', sendChat);
    rememberBtn.addEventListener('click', rememberPage);
    recallBtn.addEventListener('click', vaultRecall);
    refreshEvBtn.addEventListener('click', collectEvidence);
    clearBtn.addEventListener('click', () => {
        history.textContent = '';
        addWelcome();
    });
    keyToggleBtn.addEventListener('click', () => {
        keyDrawer.classList.toggle('open');
        fitPopupSize();
        if (keyDrawer.classList.contains('open')) tokenInput.focus();
    });
    saveKeyBtn.addEventListener('click', () => {
        saveToken(tokenInput.value);
        keyDrawer.classList.remove('open');
        appendMessage('sys', 'Key', cachedToken ? 'Bearer token saved locally.' : 'Bearer token cleared.');
    });
    clearKeyBtn.addEventListener('click', () => {
        saveToken('');
        appendMessage('sys', 'Key', 'Bearer token cleared.');
    });
    input.addEventListener('input', () => {
        input.style.height = '36px';
        input.style.height = Math.min(input.scrollHeight, 110) + 'px';
    });
    input.addEventListener('keydown', (e) => {
        if (e.key === 'Enter' && !e.shiftKey) {
            e.preventDefault();
            sendChat();
        }
    });

    addWelcome();
    loadToken().then(() => {
        collectEvidence();
        probeHealth();
    });
});
