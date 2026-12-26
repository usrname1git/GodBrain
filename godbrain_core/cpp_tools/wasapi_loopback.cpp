// GodBrain native Win32 WASAPI loopback recorder (per-process & system default).
// Uses Windows 10 2004+ / Windows 11 VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK to isolate
// a single player's audio tree (e.g. ShairportQt.exe / Spotify.exe) so ShareX clicks,
// Discord pings, and system notifications never bleed into recorded tracks.
//
// Build (x64 VS Developer shell):
//   cl /std:c++17 /EHsc /W4 /O2 /Fe:wasapi-loopback.exe wasapi_loopback.cpp /link ole32.lib mmdevapi.lib avrt.lib

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX

#include <windows.h>
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <audiopolicy.h>
#include <avrt.h>
#include <mmdeviceapi.h>
#include <objbase.h>
#include <tlhelp32.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

constexpr uint32_t kSampleRate = 48000;
constexpr uint16_t kChannels = 2;
constexpr uint16_t kBitsPerSample = 16;
constexpr uint16_t kBlockAlign = kChannels * (kBitsPerSample / 8);

std::atomic<bool> g_stop_requested{false};

BOOL WINAPI ConsoleCtrlHandler(DWORD ctrl_type) {
    if (ctrl_type == CTRL_C_EVENT || ctrl_type == CTRL_BREAK_EVENT || ctrl_type == CTRL_CLOSE_EVENT) {
        g_stop_requested.store(true);
        return TRUE;
    }
    return FALSE;
}

std::string WideToUtf8(const std::wstring& w) {
    if (w.empty()) return {};
    int needed = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string out(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), needed, nullptr, nullptr);
    return out;
}

std::wstring Utf8ToWide(const std::string& s) {
    if (s.empty()) return {};
    int needed = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (needed <= 0) return {};
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), needed);
    return out;
}

std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

std::string JsonEscape(const std::string& s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
        }
    }
    return out;
}

class WavWriter {
public:
    WavWriter() = default;
    ~WavWriter() { Close(); }

    bool Open(const fs::path& path) {
        Close();
        path_ = path;
        if (path_.has_parent_path()) {
            std::error_code ec;
            fs::create_directories(path_.parent_path(), ec);
        }
        stream_.open(path_, std::ios::binary | std::ios::trunc);
        if (!stream_.is_open()) return false;
        uint8_t header[44] = {};
        stream_.write(reinterpret_cast<const char*>(header), sizeof(header));
        data_bytes_ = 0;
        open_ = stream_.good();
        return open_;
    }

    bool WriteFrames(const int16_t* pcm, uint32_t frames) {
        if (!open_ || frames == 0) return open_;
        const uint64_t bytes = static_cast<uint64_t>(frames) * kBlockAlign;
        stream_.write(reinterpret_cast<const char*>(pcm), static_cast<std::streamsize>(bytes));
        data_bytes_ += bytes;
        return stream_.good();
    }

    bool WriteSilenceFrames(uint32_t frames) {
        if (!open_ || frames == 0) return open_;
        static const std::vector<int16_t> zeros(4096 * kChannels, 0);
        uint32_t remaining = frames;
        while (remaining > 0) {
            uint32_t chunk = std::min<uint32_t>(remaining, 4096);
            if (!WriteFrames(zeros.data(), chunk)) return false;
            remaining -= chunk;
        }
        return true;
    }

    // Truncate trailing frames (e.g. trailing silence in album split mode) before closing.
    bool Finalize(uint64_t trim_trailing_frames = 0) {
        if (!open_) return false;
        const uint64_t trim_bytes = trim_trailing_frames * kBlockAlign;
        if (trim_bytes < data_bytes_) {
            data_bytes_ -= trim_bytes;
        } else {
            data_bytes_ = 0;
        }
        const uint32_t data_chunk_size = static_cast<uint32_t>(std::min<uint64_t>(data_bytes_, 0xFFFFFF00ULL));
        const uint32_t riff_size = 36u + data_chunk_size;
        const uint32_t byte_rate = kSampleRate * kBlockAlign;

        uint8_t h[44] = {};
        std::memcpy(h + 0, "RIFF", 4);
        std::memcpy(h + 4, &riff_size, 4);
        std::memcpy(h + 8, "WAVE", 4);
        std::memcpy(h + 12, "fmt ", 4);
        uint32_t fmt_size = 16;
        uint16_t audio_fmt = 1;  // PCM
        std::memcpy(h + 16, &fmt_size, 4);
        std::memcpy(h + 20, &audio_fmt, 2);
        std::memcpy(h + 22, &kChannels, 2);
        std::memcpy(h + 24, &kSampleRate, 4);
        std::memcpy(h + 28, &byte_rate, 4);
        std::memcpy(h + 32, &kBlockAlign, 2);
        std::memcpy(h + 34, &kBitsPerSample, 2);
        std::memcpy(h + 36, "data", 4);
        std::memcpy(h + 40, &data_chunk_size, 4);

        stream_.seekp(0, std::ios::beg);
        stream_.write(reinterpret_cast<const char*>(h), sizeof(h));
        stream_.flush();
        stream_.close();
        open_ = false;

        if (trim_bytes > 0) {
            std::error_code ec;
            fs::resize_file(path_, 44ULL + data_chunk_size, ec);
        }
        return true;
    }

    void Close() {
        if (open_) {
            Finalize(0);
        }
    }

    uint64_t FramesWritten() const { return data_bytes_ / kBlockAlign; }
    double DurationSec() const { return static_cast<double>(FramesWritten()) / static_cast<double>(kSampleRate); }
    const fs::path& Path() const { return path_; }

private:
    fs::path path_;
    std::ofstream stream_;
    uint64_t data_bytes_ = 0;
    bool open_ = false;
};

double ComputeRmsDbfs(const int16_t* pcm, uint32_t frames) {
    if (!pcm || frames == 0) return -120.0;
    double sum_sq = 0.0;
    const size_t samples = static_cast<size_t>(frames) * kChannels;
    for (size_t i = 0; i < samples; ++i) {
        double v = static_cast<double>(pcm[i]) / 32768.0;
        sum_sq += v * v;
    }
    double rms = std::sqrt(sum_sq / static_cast<double>(samples));
    if (rms <= 1e-6) return -120.0;
    return 20.0 * std::log10(rms);
}

class ActivationHandler final : public IActivateAudioInterfaceCompletionHandler, public IAgileObject {
public:
    ActivationHandler() : ref_count_(1), event_(CreateEventW(nullptr, TRUE, FALSE, nullptr)) {}
    ~ActivationHandler() {
        if (client_) client_->Release();
        if (event_) CloseHandle(event_);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppv) override {
        if (!ppv) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IActivateAudioInterfaceCompletionHandler)) {
            *ppv = static_cast<IActivateAudioInterfaceCompletionHandler*>(this);
            AddRef();
            return S_OK;
        }
        if (riid == __uuidof(IAgileObject)) {
            *ppv = static_cast<IAgileObject*>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override { return static_cast<ULONG>(InterlockedIncrement(&ref_count_)); }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG c = static_cast<ULONG>(InterlockedDecrement(&ref_count_));
        if (c == 0) delete this;
        return c;
    }

    HRESULT STDMETHODCALLTYPE ActivateCompleted(IActivateAudioInterfaceAsyncOperation* op) override {
        HRESULT hr_act = E_FAIL;
        IUnknown* unk = nullptr;
        HRESULT hr = op->GetActivateResult(&hr_act, &unk);
        if (SUCCEEDED(hr) && SUCCEEDED(hr_act) && unk) {
            hr_act = unk->QueryInterface(__uuidof(IAudioClient), reinterpret_cast<void**>(&client_));
            unk->Release();
        }
        result_hr_ = SUCCEEDED(hr) ? hr_act : hr;
        SetEvent(event_);
        return S_OK;
    }

    HRESULT Wait(DWORD timeout_ms, IAudioClient** out_client) {
        if (!event_) return E_FAIL;
        DWORD w = WaitForSingleObject(event_, timeout_ms);
        if (w != WAIT_OBJECT_0) return HRESULT_FROM_WIN32(ERROR_TIMEOUT);
        if (FAILED(result_hr_) || !client_) return FAILED(result_hr_) ? result_hr_ : E_FAIL;
        client_->AddRef();
        *out_client = client_;
        return S_OK;
    }

private:
    LONG ref_count_;
    HANDLE event_;
    HRESULT result_hr_ = E_FAIL;
    IAudioClient* client_ = nullptr;
};

struct ProcEntry {
    DWORD pid = 0;
    std::string name;
    bool active_session = false;
};

struct ProcInfo {
    std::string name;
    DWORD parent_pid = 0;
};

std::map<DWORD, ProcInfo> SnapshotProcesses() {
    std::map<DWORD, ProcInfo> out;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return out;
    PROCESSENTRY32W pe{};
    pe.dwSize = sizeof(pe);
    if (Process32FirstW(snap, &pe)) {
        do {
            out[pe.th32ProcessID] = {WideToUtf8(pe.szExeFile), pe.th32ParentProcessID};
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return out;
}

void PropagateChildAudioSessions(const std::map<DWORD, ProcInfo>& procs, std::set<DWORD>& active_pids) {
    std::vector<DWORD> parents;
    for (DWORD pid : active_pids) {
        auto it = procs.find(pid);
        if (it != procs.end() && ToLowerAscii(it->second.name) == "wasapi-sink.exe" && it->second.parent_pid != 0) {
            if (procs.count(it->second.parent_pid) > 0) {
                parents.push_back(it->second.parent_pid);
            }
        }
    }
    for (DWORD ppid : parents) {
        active_pids.insert(ppid);
    }
}

std::set<DWORD> ActiveAudioSessionPids() {
    std::set<DWORD> pids;
    IMMDeviceEnumerator* enumerator = nullptr;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator)))) {
        return pids;
    }
    IMMDevice* device = nullptr;
    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) && device) {
        IAudioSessionManager2* mgr = nullptr;
        if (SUCCEEDED(device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
                                       reinterpret_cast<void**>(&mgr))) && mgr) {
            IAudioSessionEnumerator* sess_enum = nullptr;
            if (SUCCEEDED(mgr->GetSessionEnumerator(&sess_enum)) && sess_enum) {
                int count = 0;
                if (SUCCEEDED(sess_enum->GetCount(&count))) {
                    for (int i = 0; i < count; ++i) {
                        IAudioSessionControl* ctrl = nullptr;
                        if (SUCCEEDED(sess_enum->GetSession(i, &ctrl)) && ctrl) {
                            IAudioSessionControl2* ctrl2 = nullptr;
                            if (SUCCEEDED(ctrl->QueryInterface(__uuidof(IAudioSessionControl2),
                                                               reinterpret_cast<void**>(&ctrl2))) && ctrl2) {
                                DWORD pid = 0;
                                if (SUCCEEDED(ctrl2->GetProcessId(&pid)) && pid != 0) {
                                    pids.insert(pid);
                                }
                                ctrl2->Release();
                            }
                            ctrl->Release();
                        }
                    }
                }
                sess_enum->Release();
            }
            mgr->Release();
        }
        device->Release();
    }
    enumerator->Release();
    return pids;
}

int ListAudioProcessesJson() {
    auto procs = SnapshotProcesses();
    auto active_pids = ActiveAudioSessionPids();
    PropagateChildAudioSessions(procs, active_pids);
    static const std::set<std::string> kKnownPlayers = {
        "librespot.exe", "shairportqt.exe", "spotify.exe", "ncspot.exe", "tuify.exe",
        "brave.exe", "chrome.exe", "msedge.exe", "firefox.exe",
        "vlc.exe", "foobar2000.exe", "musicbee.exe", "applemusic.exe", "tidal.exe"
    };
    std::map<std::string, ProcEntry> dedup;
    for (const auto& kv : procs) {
        std::string low = ToLowerAscii(kv.second.name);
        if (low == "wasapi-sink.exe" && procs.count(kv.second.parent_pid) > 0) {
            continue;
        }
        bool is_active = active_pids.count(kv.first) > 0;
        if (is_active || kKnownPlayers.count(low) > 0) {
            auto it = dedup.find(low);
            if (it == dedup.end() || (!it->second.active_session && is_active)) {
                dedup[low] = {kv.first, kv.second.name, is_active};
            }
        }
    }
    std::vector<ProcEntry> list;
    list.reserve(dedup.size());
    for (const auto& kv : dedup) list.push_back(kv.second);
    std::sort(list.begin(), list.end(), [](const ProcEntry& a, const ProcEntry& b) {
        if (a.active_session != b.active_session) return a.active_session > b.active_session;
        if (a.name != b.name) return ToLowerAscii(a.name) < ToLowerAscii(b.name);
        return a.pid < b.pid;
    });
    std::cout << "{\"processes\":[";
    for (size_t i = 0; i < list.size(); ++i) {
        if (i > 0) std::cout << ",";
        std::cout << "{\"pid\":" << list[i].pid
                  << ",\"name\":\"" << JsonEscape(list[i].name)
                  << "\",\"active\":" << (list[i].active_session ? "true" : "false") << "}";
    }
    std::cout << "]}\n";
    return 0;
}

DWORD FindPidByProcessName(const std::string& target_name) {
    std::string want = ToLowerAscii(target_name);
    if (want.size() < 4 || want.substr(want.size() - 4) != ".exe") {
        want += ".exe";
    }
    auto procs = SnapshotProcesses();
    auto active_pids = ActiveAudioSessionPids();
    PropagateChildAudioSessions(procs, active_pids);
    DWORD fallback_pid = 0;
    for (const auto& kv : procs) {
        if (ToLowerAscii(kv.second.name) == want) {
            if (active_pids.count(kv.first) > 0) return kv.first;
            if (fallback_pid == 0) fallback_pid = kv.first;
        }
    }
    return fallback_pid;
}

HRESULT CreateProcessLoopbackClient(DWORD target_pid, IAudioClient** out_client) {
    AUDIOCLIENT_ACTIVATION_PARAMS params{};
    params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    params.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE;
    params.ProcessLoopbackParams.TargetProcessId = target_pid;

    PROPVARIANT activate_params{};
    activate_params.vt = VT_BLOB;
    activate_params.blob.cbSize = sizeof(params);
    activate_params.blob.pBlobData = reinterpret_cast<BYTE*>(&params);

    auto* handler = new ActivationHandler();
    IActivateAudioInterfaceAsyncOperation* async_op = nullptr;
    HRESULT hr = ActivateAudioInterfaceAsync(
        VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK,
        __uuidof(IAudioClient),
        &activate_params,
        handler,
        &async_op);
    if (FAILED(hr)) {
        handler->Release();
        return hr;
    }
    hr = handler->Wait(10000, out_client);
    if (async_op) async_op->Release();
    handler->Release();
    return hr;
}

HRESULT CreateSystemLoopbackClient(IAudioClient** out_client) {
    IMMDeviceEnumerator* enumerator = nullptr;
    HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                                  __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
    if (FAILED(hr)) return hr;
    IMMDevice* device = nullptr;
    hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
    enumerator->Release();
    if (FAILED(hr)) return hr;
    hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(out_client));
    device->Release();
    return hr;
}

bool StopFileTriggered(const fs::path& stop_file) {
    if (stop_file.empty()) return false;
    std::error_code ec;
    return fs::exists(stop_file, ec);
}

// Offline unit test for WAV writer + RMS + silence-gap split logic.
int RunSelfTest() {
    fs::path tmp = fs::temp_directory_path() / "godbrain_wasapi_selftest.wav";
    std::vector<int16_t> loud(4800 * kChannels, 8000);
    std::vector<int16_t> quiet(4800 * kChannels, 0);
    double loud_db = ComputeRmsDbfs(loud.data(), 4800);
    double quiet_db = ComputeRmsDbfs(quiet.data(), 4800);
    if (!(loud_db > -15.0 && loud_db < -10.0)) {
        std::cerr << "FAIL loud_db=" << loud_db << "\n";
        return 1;
    }
    if (quiet_db > -100.0) {
        std::cerr << "FAIL quiet_db=" << quiet_db << "\n";
        return 1;
    }
    {
        WavWriter w;
        if (!w.Open(tmp)) { std::cerr << "FAIL open\n"; return 1; }
        if (!w.WriteFrames(loud.data(), 4800)) { std::cerr << "FAIL write loud\n"; return 1; }
        if (!w.WriteSilenceFrames(2400)) { std::cerr << "FAIL write silence\n"; return 1; }
        if (!w.Finalize(2400)) { std::cerr << "FAIL finalize trim\n"; return 1; }
    }
    auto sz = fs::file_size(tmp);
    std::error_code ec;
    fs::remove(tmp, ec);
    const uint64_t expect = 44ULL + 4800ULL * kBlockAlign;
    if (sz != expect) {
        std::cerr << "FAIL wav size expected=" << expect << " got=" << sz << "\n";
        return 1;
    }
    std::cout << "SELF_TEST_OK loud_db=" << loud_db << " quiet_db=" << quiet_db << " wav_bytes=" << sz << "\n";
    return 0;
}

struct Options {
    std::wstring out_file;
    std::wstring out_dir;
    std::string process_name;
    DWORD pid = 0;
    double seconds = 0.0;
    bool split_silence = false;
    double silence_sec = 2.2;
    double silence_db = -48.0;
    double min_track_sec = 20.0;
    double max_idle_sec = 20.0;
    std::wstring stop_file;
    std::wstring split_file;
    bool list_audio_procs = false;
    bool self_test = false;
};

bool ParseArgs(int argc, wchar_t** argv, Options& opt) {
    for (int i = 1; i < argc; ++i) {
        std::string a = WideToUtf8(argv[i]);
        auto need_wval = [&](std::wstring& dst) -> bool {
            if (i + 1 >= argc) return false;
            dst = argv[++i];
            return true;
        };
        auto need_val = [&](std::string& dst) -> bool {
            if (i + 1 >= argc) return false;
            dst = WideToUtf8(argv[++i]);
            return true;
        };
        if (a == "--out") { if (!need_wval(opt.out_file)) return false; }
        else if (a == "--out-dir") { if (!need_wval(opt.out_dir)) return false; }
        else if (a == "--process") { if (!need_val(opt.process_name)) return false; }
        else if (a == "--pid") {
            std::string v; if (!need_val(v)) return false;
            opt.pid = static_cast<DWORD>(std::strtoul(v.c_str(), nullptr, 10));
        } else if (a == "--seconds") {
            std::string v; if (!need_val(v)) return false;
            opt.seconds = std::atof(v.c_str());
        } else if (a == "--split-silence") {
            opt.split_silence = true;
        } else if (a == "--silence-sec") {
            std::string v; if (!need_val(v)) return false;
            double sv = std::atof(v.c_str());
            opt.silence_sec = (sv <= 0.0) ? 0.0 : std::max(0.4, sv);
        } else if (a == "--silence-db") {
            std::string v; if (!need_val(v)) return false;
            opt.silence_db = std::atof(v.c_str());
        } else if (a == "--min-track-sec") {
            std::string v; if (!need_val(v)) return false;
            opt.min_track_sec = std::max(3.0, std::atof(v.c_str()));
        } else if (a == "--max-idle-sec") {
            std::string v; if (!need_val(v)) return false;
            opt.max_idle_sec = std::max(3.0, std::atof(v.c_str()));
        } else if (a == "--stop-file") {
            if (!need_wval(opt.stop_file)) return false;
        } else if (a == "--split-file") {
            if (!need_wval(opt.split_file)) return false;
        } else if (a == "--list-audio-procs") {
            opt.list_audio_procs = true;
        } else if (a == "--self-test") {
            opt.self_test = true;
        } else {
            std::cerr << "Unknown argument: " << a << "\n";
            return false;
        }
    }
    return true;
}

}  // namespace

int wmain(int argc, wchar_t** argv) {
    Options opt;
    if (!ParseArgs(argc, argv, opt)) {
        std::cerr << "Usage: wasapi-loopback.exe [--list-audio-procs | --self-test | "
                     "--out file.wav --seconds N | --out-dir dir --split-silence] "
                     "[--process ShairportQt.exe | --pid N] [--stop-file path]\n";
        return 2;
    }
    if (opt.self_test) {
        return RunSelfTest();
    }

    SetConsoleCtrlHandler(ConsoleCtrlHandler, TRUE);

    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr)) {
        std::cerr << "CoInitializeEx failed: 0x" << std::hex << hr << "\n";
        return 1;
    }

    if (opt.list_audio_procs) {
        int rc = ListAudioProcessesJson();
        CoUninitialize();
        return rc;
    }

    if (!opt.split_silence && (opt.out_file.empty() || opt.seconds <= 0.0)) {
        std::cerr << "Fixed mode requires --out <path.wav> and --seconds <N>.\n";
        CoUninitialize();
        return 2;
    }
    if (opt.split_silence && opt.out_dir.empty()) {
        std::cerr << "Split mode requires --out-dir <dir>.\n";
        CoUninitialize();
        return 2;
    }

    DWORD target_pid = opt.pid;
    if (target_pid == 0 && !opt.process_name.empty()) {
        target_pid = FindPidByProcessName(opt.process_name);
        if (target_pid == 0) {
            std::cerr << "Process not found: " << opt.process_name << "\n";
            CoUninitialize();
            return 3;
        }
    }

    IAudioClient* client = nullptr;
    std::string mode_label = "system-default";
    if (target_pid != 0) {
        hr = CreateProcessLoopbackClient(target_pid, &client);
        mode_label = "process-pid-" + std::to_string(target_pid);
        if (!opt.process_name.empty()) mode_label += "(" + opt.process_name + ")";
    } else {
        hr = CreateSystemLoopbackClient(&client);
    }
    if (FAILED(hr) || !client) {
        std::cerr << "Failed to create WASAPI loopback client (" << mode_label << "): 0x" << std::hex << hr << "\n";
        CoUninitialize();
        return 4;
    }

    WAVEFORMATEX wfx{};
    wfx.wFormatTag = WAVE_FORMAT_PCM;
    wfx.nChannels = kChannels;
    wfx.nSamplesPerSec = kSampleRate;
    wfx.wBitsPerSample = kBitsPerSample;
    wfx.nBlockAlign = kBlockAlign;
    wfx.nAvgBytesPerSec = kSampleRate * kBlockAlign;

    constexpr REFERENCE_TIME kBufferDuration = 2000000;  // 200 ms
    const DWORD stream_flags =
        AUDCLNT_STREAMFLAGS_LOOPBACK |
        AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
        AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;

    hr = client->Initialize(AUDCLNT_SHAREMODE_SHARED, stream_flags, kBufferDuration, 0, &wfx, nullptr);
    if (FAILED(hr)) {
        std::cerr << "IAudioClient::Initialize failed: 0x" << std::hex << hr << "\n";
        client->Release();
        CoUninitialize();
        return 5;
    }

    IAudioCaptureClient* capture = nullptr;
    hr = client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(&capture));
    if (FAILED(hr) || !capture) {
        std::cerr << "GetService(IAudioCaptureClient) failed: 0x" << std::hex << hr << "\n";
        client->Release();
        CoUninitialize();
        return 6;
    }

    DWORD task_idx = 0;
    HANDLE mmcss = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_idx);

    hr = client->Start();
    if (FAILED(hr)) {
        std::cerr << "IAudioClient::Start failed: 0x" << std::hex << hr << "\n";
        if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
        capture->Release();
        client->Release();
        CoUninitialize();
        return 7;
    }

    const fs::path stop_path = opt.stop_file.empty() ? fs::path{} : fs::path(opt.stop_file);
    uint64_t discontinuities = 0;

    if (!opt.split_silence) {
        WavWriter writer;
        if (!writer.Open(fs::path(opt.out_file))) {
            std::cerr << "Failed to open output WAV: " << WideToUtf8(opt.out_file) << "\n";
            client->Stop();
            if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
            capture->Release();
            client->Release();
            CoUninitialize();
            return 8;
        }

        // Exact marker expected by Show-DeskMenu.ps1 Record & Play readiness probe.
        std::cout << "record loopback " << mode_label << " " << static_cast<int>(std::round(opt.seconds))
                  << "s native-wasapi 48000Hz\n" << std::flush;

        const uint64_t target_frames = static_cast<uint64_t>(std::llround(opt.seconds * kSampleRate));
        ULONGLONG last_packet_tick = GetTickCount64();

        while (writer.FramesWritten() < target_frames && !g_stop_requested.load() && !StopFileTriggered(stop_path)) {
            UINT32 packet_frames = 0;
            hr = capture->GetNextPacketSize(&packet_frames);
            if (FAILED(hr)) break;
            if (packet_frames == 0) {
                // Process loopback yields 0 packets while target process is completely silent;
                // advance clock with silence frames if idle for >50ms so fixed-duration capture finishes on time.
                ULONGLONG now = GetTickCount64();
                if (now - last_packet_tick >= 50) {
                    uint32_t pad = static_cast<uint32_t>(std::min<uint64_t>(
                        static_cast<uint64_t>((now - last_packet_tick) * kSampleRate / 1000),
                        target_frames - writer.FramesWritten()));
                    if (pad > 0) {
                        writer.WriteSilenceFrames(pad);
                        last_packet_tick = now;
                    }
                }
                Sleep(5);
                continue;
            }
            while (packet_frames > 0 && writer.FramesWritten() < target_frames) {
                BYTE* data = nullptr;
                UINT32 frames = 0;
                DWORD flags = 0;
                hr = capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
                if (FAILED(hr)) break;
                last_packet_tick = GetTickCount64();
                if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
                    ++discontinuities;
                }
                uint32_t take = static_cast<uint32_t>(std::min<uint64_t>(frames, target_frames - writer.FramesWritten()));
                if (flags & AUDCLNT_BUFFERFLAGS_SILENT) {
                    writer.WriteSilenceFrames(take);
                } else {
                    writer.WriteFrames(reinterpret_cast<const int16_t*>(data), take);
                }
                capture->ReleaseBuffer(frames);
                hr = capture->GetNextPacketSize(&packet_frames);
                if (FAILED(hr)) break;
            }
        }
        writer.Finalize(0);
        std::cout << "{\"event\":\"capture_done\",\"path\":\"" << JsonEscape(WideToUtf8(opt.out_file))
                  << "\",\"duration_sec\":" << writer.DurationSec()
                  << ",\"discontinuities\":" << discontinuities << "}\n" << std::flush;
    } else {
        fs::path out_dir(opt.out_dir);
        std::error_code ec;
        fs::create_directories(out_dir, ec);

        std::cout << "{\"event\":\"listening\",\"mode\":\"" << JsonEscape(mode_label)
                  << "\",\"out_dir\":\"" << JsonEscape(WideToUtf8(opt.out_dir)) << "\"}\n" << std::flush;

        int track_idx = 0;
        bool recording_track = false;
        WavWriter writer;
        uint64_t silent_frames = 0;
        uint64_t track_discont = 0;
        ULONGLONG last_audio_tick = GetTickCount64();
        ULONGLONG idle_after_track_start = 0;
        const fs::path split_path = opt.split_file.empty() ? fs::path{} : fs::path(opt.split_file);
        const bool auto_silence_split = (opt.silence_sec > 0.0);
        const uint64_t silence_split_frames = auto_silence_split
            ? static_cast<uint64_t>(std::llround(opt.silence_sec * kSampleRate))
            : UINT64_MAX;
        const uint64_t min_track_frames = static_cast<uint64_t>(std::llround(opt.min_track_sec * kSampleRate));

        auto consume_split_file = [&]() -> bool {
            if (split_path.empty()) return false;
            std::error_code s_ec;
            if (!fs::exists(split_path, s_ec)) return false;
            fs::remove(split_path, s_ec);
            return true;
        };

        auto finish_current_track = [&](uint64_t trim_frames) {
            if (!recording_track) return;
            const uint64_t effective = (writer.FramesWritten() > trim_frames) ? (writer.FramesWritten() - trim_frames) : 0;
            fs::path p = writer.Path();
            if (effective >= min_track_frames) {
                writer.Finalize(trim_frames);
                std::cout << "{\"event\":\"track_done\",\"index\":" << track_idx
                          << ",\"path\":\"" << JsonEscape(WideToUtf8(p.wstring()))
                          << "\",\"duration_sec\":" << writer.DurationSec()
                          << ",\"discontinuities\":" << track_discont << "}\n" << std::flush;
                idle_after_track_start = GetTickCount64();
            } else {
                const double eff_sec = static_cast<double>(effective) / static_cast<double>(kSampleRate);
                writer.Close();
                std::error_code rm_ec;
                fs::remove(p, rm_ec);
                std::cout << "{\"event\":\"track_discarded\",\"index\":" << track_idx
                          << ",\"duration_sec\":" << eff_sec << "}\n" << std::flush;
                --track_idx;
            }
            recording_track = false;
            silent_frames = 0;
            track_discont = 0;
        };

        while (!g_stop_requested.load() && !StopFileTriggered(stop_path)) {
            if (consume_split_file()) {
                if (recording_track) {
                    finish_current_track(silent_frames);
                }
            }
            UINT32 packet_frames = 0;
            hr = capture->GetNextPacketSize(&packet_frames);
            if (FAILED(hr)) break;

            if (packet_frames == 0) {
                ULONGLONG now = GetTickCount64();
                if (recording_track && (now - last_audio_tick) >= 40) {
                    uint32_t pad = static_cast<uint32_t>((now - last_audio_tick) * kSampleRate / 1000);
                    writer.WriteSilenceFrames(pad);
                    silent_frames += pad;
                    last_audio_tick = now;
                    if (auto_silence_split && silent_frames >= silence_split_frames) {
                        finish_current_track(silent_frames);
                    }
                } else if (!recording_track && auto_silence_split && track_idx > 0 && idle_after_track_start > 0) {
                    if ((now - idle_after_track_start) >= static_cast<ULONGLONG>(opt.max_idle_sec * 1000.0)) {
                        break;
                    }
                }
                Sleep(5);
                continue;
            }

            while (packet_frames > 0 && !g_stop_requested.load() && !StopFileTriggered(stop_path)) {
                if (consume_split_file() && recording_track) {
                    finish_current_track(silent_frames);
                }
                BYTE* data = nullptr;
                UINT32 frames = 0;
                DWORD flags = 0;
                hr = capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
                if (FAILED(hr)) break;
                last_audio_tick = GetTickCount64();
                if (flags & AUDCLNT_BUFFERFLAGS_DATA_DISCONTINUITY) {
                    ++discontinuities;
                    ++track_discont;
                }
                const bool is_silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 ||
                                       (ComputeRmsDbfs(reinterpret_cast<const int16_t*>(data), frames) < opt.silence_db);

                if (!recording_track) {
                    if (!is_silent) {
                        ++track_idx;
                        char fname[64];
                        std::snprintf(fname, sizeof(fname), "track_%02d.wav", track_idx);
                        fs::path tpath = out_dir / fname;
                        if (writer.Open(tpath)) {
                            recording_track = true;
                            silent_frames = 0;
                            track_discont = 0;
                            idle_after_track_start = 0;
                            writer.WriteFrames(reinterpret_cast<const int16_t*>(data), frames);
                            std::cout << "{\"event\":\"track_start\",\"index\":" << track_idx
                                      << ",\"path\":\"" << JsonEscape(WideToUtf8(tpath.wstring())) << "\"}\n" << std::flush;
                        }
                    }
                } else {
                    if (is_silent) {
                        if (flags & AUDCLNT_BUFFERFLAGS_SILENT) writer.WriteSilenceFrames(frames);
                        else writer.WriteFrames(reinterpret_cast<const int16_t*>(data), frames);
                        silent_frames += frames;
                        if (auto_silence_split && silent_frames >= silence_split_frames) {
                            finish_current_track(silent_frames);
                        }
                    } else {
                        silent_frames = 0;
                        writer.WriteFrames(reinterpret_cast<const int16_t*>(data), frames);
                    }
                }

                capture->ReleaseBuffer(frames);
                hr = capture->GetNextPacketSize(&packet_frames);
                if (FAILED(hr)) break;
            }
        }
        if (recording_track) {
            finish_current_track(silent_frames);
        }
        std::cout << "{\"event\":\"album_done\",\"tracks\":" << track_idx
                  << ",\"discontinuities\":" << discontinuities << "}\n" << std::flush;
    }

    client->Stop();
    if (mmcss) AvRevertMmThreadCharacteristics(mmcss);
    capture->Release();
    client->Release();
    CoUninitialize();
    return 0;
}
