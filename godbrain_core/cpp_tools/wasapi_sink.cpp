// GodBrain native Win32 WASAPI PCM playback sink for librespot (--backend subprocess).
// Survives DisplayPort/HDMI DPMS invalidation (AUDCLNT_E_DEVICE_INVALIDATED) and
// follows live Windows default render-device switches (IMMNotificationClient)
// without dropping Spotify Connect playback or flashing a console window.
//
// Build (x64 VS Developer shell):
//   cl /nologo /std:c++17 /EHsc /W4 /O2 /Fe:wasapi-sink.exe wasapi_sink.cpp /link /SUBSYSTEM:WINDOWS /ENTRY:mainCRTStartup ole32.lib avrt.lib mmdevapi.lib

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <windows.h>
#include <audioclient.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <mmreg.h>
#include <objbase.h>
#include <propidl.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

namespace {

enum class SampleFormat { S16, F32 };

struct Options {
    uint32_t sample_rate = 44100;
    uint16_t channels = 2;
    SampleFormat format = SampleFormat::S16;
    uint32_t buffer_ms = 80;
    bool self_test = false;
};

uint16_t BytesPerSample(SampleFormat fmt) {
    return fmt == SampleFormat::F32 ? 4 : 2;
}

uint16_t BlockAlign(const Options& opt) {
    return static_cast<uint16_t>(opt.channels * BytesPerSample(opt.format));
}

const char* FormatName(SampleFormat fmt) {
    return fmt == SampleFormat::F32 ? "f32" : "s16";
}

WAVEFORMATEX BuildWaveFormat(const Options& opt) {
    WAVEFORMATEX wfx{};
    wfx.wFormatTag = (opt.format == SampleFormat::F32) ? WAVE_FORMAT_IEEE_FLOAT : WAVE_FORMAT_PCM;
    wfx.nChannels = opt.channels;
    wfx.nSamplesPerSec = opt.sample_rate;
    wfx.wBitsPerSample = static_cast<WORD>(BytesPerSample(opt.format) * 8);
    wfx.nBlockAlign = BlockAlign(opt);
    wfx.nAvgBytesPerSec = opt.sample_rate * wfx.nBlockAlign;
    wfx.cbSize = 0;
    return wfx;
}

std::string WideToUtf8(const wchar_t* wide) {
    if (!wide || !*wide) return {};
    int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, nullptr, 0, nullptr, nullptr);
    if (needed <= 1) return {};
    std::string out(static_cast<size_t>(needed - 1), '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide, -1, &out[0], needed, nullptr, nullptr);
    return out;
}

std::string GetDeviceFriendlyName(IMMDevice* dev) {
    if (!dev) return "<null>";
    IPropertyStore* store = nullptr;
    if (FAILED(dev->OpenPropertyStore(STGM_READ, &store)) || !store) {
        return "<unknown>";
    }
    static constexpr PROPERTYKEY kPkeyDeviceFriendlyName = {
        {0xa45c254e, 0xdf1c, 0x4efd, {0x80, 0x20, 0x67, 0xd1, 0x46, 0xa8, 0x50, 0xe0}},
        14
    };
    PROPVARIANT pv;
    PropVariantInit(&pv);
    std::string result = "<unknown>";
    if (SUCCEEDED(store->GetValue(kPkeyDeviceFriendlyName, &pv))) {
        if (pv.vt == VT_LPWSTR && pv.pwszVal) {
            result = WideToUtf8(pv.pwszVal);
        }
        PropVariantClear(&pv);
    }
    store->Release();
    return result;
}

std::wstring GetDeviceIdString(IMMDevice* dev) {
    if (!dev) return {};
    LPWSTR raw = nullptr;
    if (FAILED(dev->GetId(&raw)) || !raw) return {};
    std::wstring out(raw);
    CoTaskMemFree(raw);
    return out;
}

bool IsDeviceLostError(HRESULT hr) {
    return hr == AUDCLNT_E_DEVICE_INVALIDATED ||
           hr == AUDCLNT_E_ENDPOINT_CREATE_FAILED ||
           hr == AUDCLNT_E_SERVICE_NOT_RUNNING ||
           hr == AUDCLNT_E_RESOURCES_INVALIDATED ||
           hr == AUDCLNT_E_DEVICE_IN_USE;
}

void LogErr(const std::string& msg) {
    std::string line = "[wasapi-sink] " + msg + "\n";
    HANDLE h = GetStdHandle(STD_ERROR_HANDLE);
    if (h && h != INVALID_HANDLE_VALUE) {
        DWORD written = 0;
        WriteFile(h, line.data(), static_cast<DWORD>(line.size()), &written, nullptr);
    }
}

// Bounded byte ring buffer providing real-time backpressure to the stdin pipe.
class PcmRingBuffer {
public:
    explicit PcmRingBuffer(size_t capacity_bytes) : buf_(capacity_bytes), cap_(capacity_bytes) {}

    // Blocks until all bytes are written or stop is requested.
    bool PushAll(const uint8_t* data, size_t len) {
        size_t offset = 0;
        std::unique_lock<std::mutex> lock(mu_);
        while (offset < len) {
            cv_space_.wait(lock, [&] { return stopped_ || (cap_ - size_) > 0; });
            if (stopped_) return false;
            size_t avail = cap_ - size_;
            size_t to_copy = std::min(avail, len - offset);
            size_t first = std::min(to_copy, cap_ - write_pos_);
            std::memcpy(buf_.data() + write_pos_, data + offset, first);
            if (to_copy > first) {
                std::memcpy(buf_.data(), data + offset + first, to_copy - first);
            }
            write_pos_ = (write_pos_ + to_copy) % cap_;
            size_t prev_size = size_;
            size_ += to_copy;
            offset += to_copy;
            if (prev_size == 0) {
                cv_data_.notify_one();
            }
        }
        return true;
    }

    // Non-blocking pop of up to max_bytes, rounded down to block_align.
    size_t PopAligned(uint8_t* dst, size_t max_bytes, size_t block_align) {
        std::lock_guard<std::mutex> lock(mu_);
        size_t avail = (size_ / block_align) * block_align;
        size_t to_copy = std::min(avail, (max_bytes / block_align) * block_align);
        if (to_copy == 0) return 0;
        size_t first = std::min(to_copy, cap_ - read_pos_);
        std::memcpy(dst, buf_.data() + read_pos_, first);
        if (to_copy > first) {
            std::memcpy(dst + first, buf_.data(), to_copy - first);
        }
        read_pos_ = (read_pos_ + to_copy) % cap_;
        size_ -= to_copy;
        cv_space_.notify_one();
        return to_copy;
    }

    // Discard up to max_bytes (used when pacing through a temporary no-device blackout).
    size_t DiscardAligned(size_t max_bytes, size_t block_align) {
        std::lock_guard<std::mutex> lock(mu_);
        size_t avail = (size_ / block_align) * block_align;
        size_t to_drop = std::min(avail, (max_bytes / block_align) * block_align);
        if (to_drop == 0) return 0;
        read_pos_ = (read_pos_ + to_drop) % cap_;
        size_ -= to_drop;
        cv_space_.notify_one();
        return to_drop;
    }

    void MarkEof() {
        std::lock_guard<std::mutex> lock(mu_);
        eof_ = true;
        cv_data_.notify_all();
    }

    void Stop() {
        std::lock_guard<std::mutex> lock(mu_);
        stopped_ = true;
        eof_ = true;
        cv_space_.notify_all();
        cv_data_.notify_all();
    }

    bool WaitForInitialData(uint32_t timeout_ms) {
        std::unique_lock<std::mutex> lock(mu_);
        return cv_data_.wait_for(lock, std::chrono::milliseconds(timeout_ms),
                                 [&] { return size_ > 0 || eof_ || stopped_; });
    }

    bool IsDrainedEof(size_t block_align) const {
        std::lock_guard<std::mutex> lock(mu_);
        return eof_ && (size_ < block_align);
    }

    bool IsEof() const {
        std::lock_guard<std::mutex> lock(mu_);
        return eof_;
    }

    size_t BufferedBytes() const {
        std::lock_guard<std::mutex> lock(mu_);
        return size_;
    }

private:
    std::vector<uint8_t> buf_;
    size_t cap_ = 0;
    size_t read_pos_ = 0;
    size_t write_pos_ = 0;
    size_t size_ = 0;
    bool eof_ = false;
    bool stopped_ = false;
    mutable std::mutex mu_;
    std::condition_variable cv_space_;
    std::condition_variable cv_data_;
};

class EndpointNotifier final : public IMMNotificationClient {
public:
    explicit EndpointNotifier(HANDLE notify_event) : ref_count_(1), notify_event_(notify_event) {}

    void SetActiveDeviceId(const std::wstring& id) {
        std::lock_guard<std::mutex> lock(mu_);
        active_id_ = id;
    }

    bool ConsumeReopenRequest() {
        return reopen_requested_.exchange(false);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMNotificationClient)) {
            *ppv = static_cast<IMMNotificationClient*>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return static_cast<ULONG>(InterlockedIncrement(&ref_count_));
    }

    ULONG STDMETHODCALLTYPE Release() override {
        ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_count_));
        if (c == 0) delete this;
        return c;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR pwstrDeviceId, DWORD dwNewState) override {
        std::lock_guard<std::mutex> lock(mu_);
        bool trigger = false;
        if (active_id_.empty()) {
            if (dwNewState == DEVICE_STATE_ACTIVE) trigger = true;
        } else if (pwstrDeviceId && active_id_ == pwstrDeviceId && dwNewState != DEVICE_STATE_ACTIVE) {
            trigger = true;
        }
        if (trigger) {
            reopen_requested_.store(true);
            if (notify_event_) SetEvent(notify_event_);
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override { return S_OK; }
    HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR) override { return S_OK; }

    HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow flow, ERole role, LPCWSTR pwstrDefaultDeviceId) override {
        if (flow != eRender) return S_OK;
        if (role != eMultimedia && role != eConsole) return S_OK;
        std::wstring next_id = pwstrDefaultDeviceId ? std::wstring(pwstrDefaultDeviceId) : std::wstring();
        std::lock_guard<std::mutex> lock(mu_);
        if (next_id != active_id_) {
            reopen_requested_.store(true);
            if (notify_event_) SetEvent(notify_event_);
        }
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override { return S_OK; }

private:
    LONG ref_count_;
    HANDLE notify_event_;
    std::mutex mu_;
    std::wstring active_id_;
    std::atomic<bool> reopen_requested_{false};
};

struct ActiveRenderStream {
    IMMDevice* device = nullptr;
    IAudioClient* client = nullptr;
    IAudioRenderClient* render = nullptr;
    UINT32 buffer_frames = 0;
    std::wstring device_id;
    std::string friendly_name;
    bool started = false;

    void Close() {
        if (client && started) {
            client->Stop();
        }
        started = false;
        if (render) {
            render->Release();
            render = nullptr;
        }
        if (client) {
            client->Release();
            client = nullptr;
        }
        if (device) {
            device->Release();
            device = nullptr;
        }
        buffer_frames = 0;
        device_id.clear();
        friendly_name.clear();
    }

    ~ActiveRenderStream() { Close(); }
};

HRESULT OpenDefaultRenderStream(IMMDeviceEnumerator* enumerator,
                                const Options& opt,
                                HANDLE audio_event,
                                ActiveRenderStream& out) {
    out.Close();
    IMMDevice* dev = nullptr;
    HRESULT hr = enumerator->GetDefaultAudioEndpoint(eRender, eMultimedia, &dev);
    if (FAILED(hr) || !dev) {
        hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &dev);
        if (FAILED(hr) || !dev) {
            return FAILED(hr) ? hr : E_FAIL;
        }
    }

    IAudioClient* client = nullptr;
    hr = dev->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(&client));
    if (FAILED(hr) || !client) {
        dev->Release();
        return FAILED(hr) ? hr : E_FAIL;
    }

    WAVEFORMATEX wfx = BuildWaveFormat(opt);
    REFERENCE_TIME duration = static_cast<REFERENCE_TIME>(opt.buffer_ms) * 10000LL;
    DWORD flags = AUDCLNT_STREAMFLAGS_EVENTCALLBACK |
                  AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                  AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

    hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, duration, 0, &wfx, nullptr);
    if (FAILED(hr)) {
        client->Release();
        dev->Release();
        return hr;
    }

    hr = client->SetEventHandle(audio_event);
    if (FAILED(hr)) {
        client->Release();
        dev->Release();
        return hr;
    }

    UINT32 buffer_frames = 0;
    hr = client->GetBufferSize(&buffer_frames);
    if (FAILED(hr) || buffer_frames == 0) {
        client->Release();
        dev->Release();
        return FAILED(hr) ? hr : E_FAIL;
    }

    IAudioRenderClient* render = nullptr;
    hr = client->GetService(__uuidof(IAudioRenderClient), reinterpret_cast<void**>(&render));
    if (FAILED(hr) || !render) {
        client->Release();
        dev->Release();
        return FAILED(hr) ? hr : E_FAIL;
    }

    // Pre-fill silence so Start() has valid frames immediately.
    BYTE* data = nullptr;
    hr = render->GetBuffer(buffer_frames, &data);
    if (SUCCEEDED(hr) && data) {
        hr = render->ReleaseBuffer(buffer_frames, AUDCLNT_BUFFERFLAGS_SILENT);
    }
    if (FAILED(hr)) {
        render->Release();
        client->Release();
        dev->Release();
        return hr;
    }

    hr = client->Start();
    if (FAILED(hr)) {
        render->Release();
        client->Release();
        dev->Release();
        return hr;
    }

    out.device = dev;
    out.client = client;
    out.render = render;
    out.buffer_frames = buffer_frames;
    out.device_id = GetDeviceIdString(dev);
    out.friendly_name = GetDeviceFriendlyName(dev);
    out.started = true;
    return S_OK;
}

bool ParseArgs(int argc, char** argv, Options& opt) {
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a == "--self-test") {
            opt.self_test = true;
        } else if (a == "--rate" && i + 1 < argc) {
            int v = std::atoi(argv[++i]);
            if (v < 8000 || v > 384000) return false;
            opt.sample_rate = static_cast<uint32_t>(v);
        } else if (a == "--channels" && i + 1 < argc) {
            int v = std::atoi(argv[++i]);
            if (v < 1 || v > 8) return false;
            opt.channels = static_cast<uint16_t>(v);
        } else if (a == "--format" && i + 1 < argc) {
            std::string f = argv[++i];
            if (f == "s16" || f == "S16") opt.format = SampleFormat::S16;
            else if (f == "f32" || f == "F32") opt.format = SampleFormat::F32;
            else return false;
        } else if (a == "--buffer-ms" && i + 1 < argc) {
            int v = std::atoi(argv[++i]);
            if (v < 20 || v > 500) return false;
            opt.buffer_ms = static_cast<uint32_t>(v);
        } else {
            return false;
        }
    }
    return true;
}

int RunSelfTest() {
    // 1. Validate WAVEFORMATEX for both S16 and F32.
    Options s16_opt{};
    WAVEFORMATEX w16 = BuildWaveFormat(s16_opt);
    if (w16.wFormatTag != WAVE_FORMAT_PCM || w16.nChannels != 2 ||
        w16.nSamplesPerSec != 44100 || w16.wBitsPerSample != 16 || w16.nBlockAlign != 4) {
        LogErr("self-test failed: S16 WAVEFORMATEX mismatch");
        return 10;
    }

    Options f32_opt{};
    f32_opt.format = SampleFormat::F32;
    WAVEFORMATEX w32 = BuildWaveFormat(f32_opt);
    if (w32.wFormatTag != WAVE_FORMAT_IEEE_FLOAT || w32.nChannels != 2 ||
        w32.nSamplesPerSec != 44100 || w32.wBitsPerSample != 32 || w32.nBlockAlign != 8) {
        LogErr("self-test failed: F32 WAVEFORMATEX mismatch");
        return 11;
    }

    // 2. Validate PcmRingBuffer wrap-around, frame alignment, and EOF drain.
    PcmRingBuffer rb(32);
    uint8_t src1[24];
    for (uint8_t i = 0; i < 24; ++i) src1[i] = static_cast<uint8_t>(i + 1);
    if (!rb.PushAll(src1, sizeof(src1))) return 12;

    uint8_t dst1[16] = {};
    if (rb.PopAligned(dst1, sizeof(dst1), 8) != 16) return 13;
    if (std::memcmp(dst1, src1, 16) != 0) return 14;

    uint8_t src2[20];
    for (uint8_t i = 0; i < 20; ++i) src2[i] = static_cast<uint8_t>(100 + i);
    if (!rb.PushAll(src2, sizeof(src2))) return 15;
    rb.MarkEof();

    uint8_t dst2[24] = {};
    if (rb.PopAligned(dst2, sizeof(dst2), 8) != 24) return 16;
    if (std::memcmp(dst2, src1 + 16, 8) != 0 || std::memcmp(dst2 + 8, src2, 16) != 0) return 17;
    if (!rb.IsDrainedEof(8)) return 18;

    // 3. Validate COM + MMDeviceEnumerator + EndpointNotifier + WASAPI init/teardown (silent).
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr)) {
        LogErr("self-test failed: CoInitializeEx");
        return 20;
    }
    IMMDeviceEnumerator* enumerator = nullptr;
    hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                          __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr) || !enumerator) {
        CoUninitialize();
        LogErr("self-test failed: MMDeviceEnumerator");
        return 21;
    }

    HANDLE audio_ev = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HANDLE notify_ev = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    auto* notifier = new EndpointNotifier(notify_ev);
    hr = enumerator->RegisterEndpointNotificationCallback(notifier);
    if (FAILED(hr)) {
        notifier->Release();
        CloseHandle(audio_ev);
        CloseHandle(notify_ev);
        enumerator->Release();
        CoUninitialize();
        LogErr("self-test failed: RegisterEndpointNotificationCallback");
        return 22;
    }

    // Verify notification client triggers reopen on default-device change.
    notifier->SetActiveDeviceId(L"{old-id}");
    notifier->OnDefaultDeviceChanged(eRender, eMultimedia, L"{new-id}");
    if (!notifier->ConsumeReopenRequest()) {
        enumerator->UnregisterEndpointNotificationCallback(notifier);
        notifier->Release();
        CloseHandle(audio_ev);
        CloseHandle(notify_ev);
        enumerator->Release();
        CoUninitialize();
        LogErr("self-test failed: OnDefaultDeviceChanged did not trigger reopen");
        return 23;
    }

    // Verify silent WASAPI stream open + close on current default endpoint (if one exists).
    ActiveRenderStream stream;
    hr = OpenDefaultRenderStream(enumerator, f32_opt, audio_ev, stream);
    if (SUCCEEDED(hr)) {
        LogErr("self-test ok: opened silent F32 WASAPI stream on '" + stream.friendly_name +
               "' (buffer_frames=" + std::to_string(stream.buffer_frames) + ")");
        stream.Close();
    } else {
        LogErr("self-test ok (no active render endpoint right now, hr=0x" +
               std::to_string(static_cast<uint32_t>(hr)) + ")");
    }

    enumerator->UnregisterEndpointNotificationCallback(notifier);
    notifier->Release();
    CloseHandle(audio_ev);
    CloseHandle(notify_ev);
    enumerator->Release();
    CoUninitialize();
    return 0;
}

}  // namespace

int main(int argc, char** argv) {
    Options opt{};
    if (!ParseArgs(argc, argv, opt)) {
        LogErr("usage: wasapi-sink.exe [--rate 44100] [--channels 2] [--format s16|f32] [--buffer-ms 80] [--self-test]");
        return 2;
    }
    if (opt.self_test) {
        return RunSelfTest();
    }

    HANDLE h_stdin = GetStdHandle(STD_INPUT_HANDLE);
    if (!h_stdin || h_stdin == INVALID_HANDLE_VALUE) {
        LogErr("missing stdin handle");
        return 3;
    }

    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr)) {
        LogErr("CoInitializeEx failed");
        return 4;
    }

    IMMDeviceEnumerator* enumerator = nullptr;
    hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                          __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr) || !enumerator) {
        LogErr("failed to create MMDeviceEnumerator");
        CoUninitialize();
        return 5;
    }

    HANDLE audio_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    HANDLE notify_event = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    if (!audio_event || !notify_event) {
        if (audio_event) CloseHandle(audio_event);
        if (notify_event) CloseHandle(notify_event);
        enumerator->Release();
        CoUninitialize();
        return 6;
    }

    auto* notifier = new EndpointNotifier(notify_event);
    enumerator->RegisterEndpointNotificationCallback(notifier);

    const uint16_t block_align = BlockAlign(opt);
    const size_t ring_bytes = static_cast<size_t>(opt.sample_rate) * block_align * 150 / 1000;  // 150ms bounded buffer
    PcmRingBuffer ring(std::max<size_t>(ring_bytes, static_cast<size_t>(block_align) * 2048));

    // Dedicated stdin reader thread: blocks on bounded ring buffer to pace librespot at real-time.
    std::thread reader([&]() {
        std::vector<uint8_t> chunk(static_cast<size_t>(block_align) * 1024);
        for (;;) {
            DWORD bytes_read = 0;
            BOOL ok = ReadFile(h_stdin, chunk.data(), static_cast<DWORD>(chunk.size()), &bytes_read, nullptr);
            if (!ok || bytes_read == 0) {
                ring.MarkEof();
                break;
            }
            if (!ring.PushAll(chunk.data(), bytes_read)) {
                break;
            }
        }
    });

    DWORD mmcss_idx = 0;
    HANDLE mmcss_task = AvSetMmThreadCharacteristicsW(L"Pro Audio", &mmcss_idx);

    // Wait briefly for first PCM bytes before opening the endpoint (avoids grabbing a device on empty EOF).
    ring.WaitForInitialData(500);

    ActiveRenderStream stream;
    bool logged_no_device = false;
    LARGE_INTEGER qpc_freq{};
    QueryPerformanceFrequency(&qpc_freq);
    LARGE_INTEGER last_drain_qpc{};
    LARGE_INTEGER last_retry_qpc{};
    QueryPerformanceCounter(&last_drain_qpc);
    last_retry_qpc = last_drain_qpc;
    double drain_frame_accum = 0.0;

    auto try_open = [&]() -> bool {
        QueryPerformanceCounter(&last_retry_qpc);
        HRESULT open_hr = OpenDefaultRenderStream(enumerator, opt, audio_event, stream);
        if (SUCCEEDED(open_hr)) {
            notifier->SetActiveDeviceId(stream.device_id);
            logged_no_device = false;
            LogErr("opened: " + stream.friendly_name + " (" + std::to_string(opt.sample_rate) + "Hz " +
                   std::to_string(opt.channels) + "ch " + FormatName(opt.format) + ")");
            return true;
        }
        notifier->SetActiveDeviceId(L"");
        if (!logged_no_device) {
            char hexbuf[32];
            std::snprintf(hexbuf, sizeof(hexbuf), "0x%08lX", static_cast<unsigned long>(open_hr));
            LogErr(std::string("no active render endpoint (hr=") + hexbuf + "), pacing until device returns");
            logged_no_device = true;
        }
        QueryPerformanceCounter(&last_drain_qpc);
        drain_frame_accum = 0.0;
        return false;
    };

    if (!ring.IsDrainedEof(block_align)) {
        try_open();
    }

    int eof_silent_ticks = 0;

    for (;;) {
        if (notifier->ConsumeReopenRequest()) {
            if (stream.started) {
                LogErr("default/active audio endpoint changed, switching output...");
                stream.Close();
                notifier->SetActiveDeviceId(L"");
            }
            if (!ring.IsDrainedEof(block_align)) {
                try_open();
            }
        }

        if (!stream.started) {
            if (ring.IsDrainedEof(block_align)) break;

            // Real-time paced drain while waiting for an audio endpoint to return (e.g. DPMS wake).
            DWORD w = WaitForSingleObject(notify_event, 20);
            LARGE_INTEGER now{};
            QueryPerformanceCounter(&now);
            double elapsed_sec = static_cast<double>(now.QuadPart - last_drain_qpc.QuadPart) /
                                 static_cast<double>(qpc_freq.QuadPart);
            last_drain_qpc = now;
            if (elapsed_sec > 0.25) elapsed_sec = 0.25;
            drain_frame_accum += elapsed_sec * static_cast<double>(opt.sample_rate);
            size_t drop_frames = static_cast<size_t>(drain_frame_accum);
            if (drop_frames > 0) {
                drain_frame_accum -= static_cast<double>(drop_frames);
                ring.DiscardAligned(drop_frames * block_align, block_align);
            }

            double since_retry = static_cast<double>(now.QuadPart - last_retry_qpc.QuadPart) /
                                 static_cast<double>(qpc_freq.QuadPart);
            if (w == WAIT_OBJECT_0 || since_retry >= 0.25) {
                try_open();
            }
            continue;
        }

        HANDLE handles[2] = {audio_event, notify_event};
        DWORD wait_res = WaitForMultipleObjects(2, handles, FALSE, 100);
        if (wait_res == WAIT_OBJECT_0 + 1) {
            // Reopen will run at top of loop.
            continue;
        }

        UINT32 padding = 0;
        HRESULT rhr = stream.client->GetCurrentPadding(&padding);
        if (FAILED(rhr)) {
            if (IsDeviceLostError(rhr)) {
                LogErr("audio endpoint invalidated, reopening...");
                stream.Close();
                notifier->SetActiveDeviceId(L"");
                try_open();
                continue;
            }
            break;
        }

        UINT32 avail_frames = (padding < stream.buffer_frames) ? (stream.buffer_frames - padding) : 0;
        if (avail_frames == 0) {
            if (ring.IsDrainedEof(block_align) && padding == 0) break;
            continue;
        }

        BYTE* dst = nullptr;
        rhr = stream.render->GetBuffer(avail_frames, &dst);
        if (FAILED(rhr)) {
            if (IsDeviceLostError(rhr)) {
                LogErr("audio endpoint invalidated during GetBuffer, reopening...");
                stream.Close();
                notifier->SetActiveDeviceId(L"");
                try_open();
                continue;
            }
            break;
        }

        size_t need_bytes = static_cast<size_t>(avail_frames) * block_align;
        size_t got_bytes = ring.PopAligned(dst, need_bytes, block_align);
        DWORD release_flags = 0;
        if (got_bytes == 0) {
            release_flags = AUDCLNT_BUFFERFLAGS_SILENT;
        } else if (got_bytes < need_bytes) {
            std::memset(dst + got_bytes, 0, need_bytes - got_bytes);
        }

        rhr = stream.render->ReleaseBuffer(avail_frames, release_flags);
        if (FAILED(rhr)) {
            if (IsDeviceLostError(rhr)) {
                LogErr("audio endpoint invalidated during ReleaseBuffer, reopening...");
                stream.Close();
                notifier->SetActiveDeviceId(L"");
                try_open();
                continue;
            }
            break;
        }

        if (ring.IsDrainedEof(block_align)) {
            if (got_bytes == 0) {
                ++eof_silent_ticks;
                if (eof_silent_ticks >= 3) break;
            } else {
                eof_silent_ticks = 0;
            }
        }
    }

    stream.Close();
    ring.Stop();
    if (mmcss_task) AvRevertMmThreadCharacteristics(mmcss_task);
    enumerator->UnregisterEndpointNotificationCallback(notifier);
    notifier->Release();
    CloseHandle(audio_event);
    CloseHandle(notify_event);
    enumerator->Release();

    // Unblock reader if stdin is still open on abnormal exit.
    CancelSynchronousIo(reader.native_handle());
    if (reader.joinable()) reader.join();

    CoUninitialize();
    return 0;
}
