#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <endpointvolume.h>
#include <functiondiscoverykeys_devpkey.h>
#include <mmsystem.h>
#include <ksmedia.h>
#include <wrl/client.h>
#include "../cpp_kernel/json.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

using Microsoft::WRL::ComPtr;
using json = nlohmann::json;

namespace {

constexpr uint32_t kTargetSampleRate = 16000;
constexpr uint16_t kTargetChannels = 1;
constexpr uint16_t kTargetBitsPerSample = 16;

struct ComScope {
    HRESULT hr;
    ComScope() : hr(CoInitializeEx(nullptr, COINIT_MULTITHREADED)) {}
    ~ComScope() {
        if (SUCCEEDED(hr)) CoUninitialize();
    }
    bool ok() const { return SUCCEEDED(hr) || hr == RPC_E_CHANGED_MODE; }
};

struct CoTaskMemDeleter {
    void operator()(void* ptr) const {
        if (ptr) CoTaskMemFree(ptr);
    }
};

std::string wide_to_utf8(const std::wstring& input) {
    if (input.empty()) return {};
    int needed = WideCharToMultiByte(CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
                                     nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string out(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
                        out.data(), needed, nullptr, nullptr);
    return out;
}

std::wstring utf8_to_wide(const std::string& input) {
    if (input.empty()) return {};
    int needed = MultiByteToWideChar(CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
                                     nullptr, 0);
    if (needed <= 0) return {};
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, input.data(), static_cast<int>(input.size()),
                        out.data(), needed);
    return out;
}

void check_hr(HRESULT hr, const char* context) {
    if (FAILED(hr)) {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "0x%08lX", static_cast<unsigned long>(hr));
        throw std::runtime_error(std::string(context) + " failed (" + buf + ")");
    }
}

bool file_exists(const std::wstring& path) {
    if (path.empty()) return false;
    DWORD attrs = GetFileAttributesW(path.c_str());
    return attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

std::vector<uint8_t> build_wav_bytes(const std::vector<int16_t>& samples, uint32_t sample_rate) {
    const uint32_t data_bytes = static_cast<uint32_t>(samples.size() * sizeof(int16_t));
    const uint32_t byte_rate = sample_rate * kTargetChannels * (kTargetBitsPerSample / 8);
    const uint16_t block_align = kTargetChannels * (kTargetBitsPerSample / 8);
    const uint32_t riff_size = 36 + data_bytes;

    std::vector<uint8_t> out;
    out.reserve(44 + data_bytes);
    auto push_bytes = [&out](const void* src, size_t n) {
        const auto* p = static_cast<const uint8_t*>(src);
        out.insert(out.end(), p, p + n);
    };
    auto push_u16 = [&push_bytes](uint16_t v) { push_bytes(&v, sizeof(v)); };
    auto push_u32 = [&push_bytes](uint32_t v) { push_bytes(&v, sizeof(v)); };

    push_bytes("RIFF", 4);
    push_u32(riff_size);
    push_bytes("WAVE", 4);
    push_bytes("fmt ", 4);
    push_u32(16);
    push_u16(1); // PCM
    push_u16(kTargetChannels);
    push_u32(sample_rate);
    push_u32(byte_rate);
    push_u16(block_align);
    push_u16(kTargetBitsPerSample);
    push_bytes("data", 4);
    push_u32(data_bytes);
    if (data_bytes > 0) {
        push_bytes(samples.data(), data_bytes);
    }
    return out;
}

float compute_rms(const std::vector<float>& mono) {
    if (mono.empty()) return 0.0f;
    double sum_sq = 0.0;
    for (float s : mono) {
        sum_sq += static_cast<double>(s) * static_cast<double>(s);
    }
    return static_cast<float>(std::sqrt(sum_sq / static_cast<double>(mono.size())));
}

std::vector<int16_t> resample_linear_to_pcm16(const std::vector<float>& mono,
                                              uint32_t src_rate,
                                              uint32_t dst_rate) {
    if (mono.empty() || src_rate == 0 || dst_rate == 0) return {};
    const double ratio = static_cast<double>(src_rate) / static_cast<double>(dst_rate);
    const size_t dst_count = static_cast<size_t>(
        std::max<double>(1.0, std::floor(static_cast<double>(mono.size()) / ratio)));
    std::vector<int16_t> out(dst_count);
    for (size_t i = 0; i < dst_count; ++i) {
        double src_pos = static_cast<double>(i) * ratio;
        size_t idx = static_cast<size_t>(src_pos);
        double frac = src_pos - static_cast<double>(idx);
        float a = mono[std::min(idx, mono.size() - 1)];
        float b = mono[std::min(idx + 1, mono.size() - 1)];
        float sample = static_cast<float>(a + (b - a) * frac);
        sample = std::clamp(sample, -1.0f, 1.0f);
        out[i] = static_cast<int16_t>(std::lrintf(sample * 32767.0f));
    }
    return out;
}

enum class SampleEncoding {
    Float32,
    Pcm16,
    Pcm32,
    Unsupported
};

SampleEncoding detect_encoding(const WAVEFORMATEX* wf) {
    if (!wf) return SampleEncoding::Unsupported;
    if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT && wf->wBitsPerSample == 32) {
        return SampleEncoding::Float32;
    }
    if (wf->wFormatTag == WAVE_FORMAT_PCM && wf->wBitsPerSample == 16) {
        return SampleEncoding::Pcm16;
    }
    if (wf->wFormatTag == WAVE_FORMAT_PCM && wf->wBitsPerSample == 32) {
        return SampleEncoding::Pcm32;
    }
    if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wf->cbSize >= 22) {
        const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf);
        if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) && wf->wBitsPerSample == 32) {
            return SampleEncoding::Float32;
        }
        if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) && wf->wBitsPerSample == 16) {
            return SampleEncoding::Pcm16;
        }
        if (IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) && wf->wBitsPerSample == 32) {
            return SampleEncoding::Pcm32;
        }
    }
    return SampleEncoding::Unsupported;
}

void append_frames_as_mono(const uint8_t* data,
                           uint32_t frames,
                           uint16_t channels,
                           SampleEncoding enc,
                           bool silent,
                           std::vector<float>& dst) {
    if (frames == 0 || channels == 0) return;
    const size_t base = dst.size();
    dst.resize(base + frames, 0.0f);
    if (silent || !data) return;

    const float inv_ch = 1.0f / static_cast<float>(channels);
    if (enc == SampleEncoding::Float32) {
        const auto* f = reinterpret_cast<const float*>(data);
        for (uint32_t i = 0; i < frames; ++i) {
            float sum = 0.0f;
            for (uint16_t c = 0; c < channels; ++c) {
                sum += f[static_cast<size_t>(i) * channels + c];
            }
            dst[base + i] = std::clamp(sum * inv_ch, -1.0f, 1.0f);
        }
    } else if (enc == SampleEncoding::Pcm16) {
        const auto* s = reinterpret_cast<const int16_t*>(data);
        for (uint32_t i = 0; i < frames; ++i) {
            float sum = 0.0f;
            for (uint16_t c = 0; c < channels; ++c) {
                sum += static_cast<float>(s[static_cast<size_t>(i) * channels + c]) / 32768.0f;
            }
            dst[base + i] = std::clamp(sum * inv_ch, -1.0f, 1.0f);
        }
    } else if (enc == SampleEncoding::Pcm32) {
        const auto* s = reinterpret_cast<const int32_t*>(data);
        for (uint32_t i = 0; i < frames; ++i) {
            float sum = 0.0f;
            for (uint16_t c = 0; c < channels; ++c) {
                sum += static_cast<float>(static_cast<double>(s[static_cast<size_t>(i) * channels + c]) / 2147483648.0);
            }
            dst[base + i] = std::clamp(sum * inv_ch, -1.0f, 1.0f);
        }
    }
}

std::string get_device_id(IMMDevice* dev) {
    LPWSTR raw = nullptr;
    check_hr(dev->GetId(&raw), "IMMDevice::GetId");
    std::unique_ptr<wchar_t, CoTaskMemDeleter> guard(raw);
    return wide_to_utf8(raw ? std::wstring(raw) : L"");
}

std::string get_device_name(IMMDevice* dev) {
    ComPtr<IPropertyStore> store;
    if (FAILED(dev->OpenPropertyStore(STGM_READ, &store)) || !store) {
        return "Unknown microphone";
    }
    PROPVARIANT var;
    PropVariantInit(&var);
    std::string result = "Unknown microphone";
    if (SUCCEEDED(store->GetValue(PKEY_Device_FriendlyName, &var))) {
        if (var.vt == VT_LPWSTR && var.pwszVal) {
            result = wide_to_utf8(var.pwszVal);
        }
    }
    PropVariantClear(&var);
    return result;
}

bool get_device_mute_and_volume(IMMDevice* dev, bool& muted, float& volume) {
    muted = false;
    volume = 0.0f;
    ComPtr<IAudioEndpointVolume> vol;
    if (FAILED(dev->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                             reinterpret_cast<void**>(vol.GetAddressOf()))) || !vol) {
        return false;
    }
    BOOL m = FALSE;
    if (SUCCEEDED(vol->GetMute(&m))) muted = (m != FALSE);
    float v = 0.0f;
    if (SUCCEEDED(vol->GetMasterVolumeLevelScalar(&v))) volume = v;
    return true;
}

ComPtr<IMMDeviceEnumerator> create_enumerator() {
    ComPtr<IMMDeviceEnumerator> enumerator;
    check_hr(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                              __uuidof(IMMDeviceEnumerator),
                              reinterpret_cast<void**>(enumerator.GetAddressOf())),
             "CoCreateInstance(MMDeviceEnumerator)");
    return enumerator;
}

json cmd_devices() {
    auto enumerator = create_enumerator();
    std::string default_id;
    ComPtr<IMMDevice> def_dev;
    if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &def_dev)) && def_dev) {
        default_id = get_device_id(def_dev.Get());
    }

    ComPtr<IMMDeviceCollection> col;
    check_hr(enumerator->EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, &col),
             "EnumAudioEndpoints");
    UINT count = 0;
    check_hr(col->GetCount(&count), "IMMDeviceCollection::GetCount");

    json devices = json::array();
    int hot = 0;
    int muted_count = 0;
    bool default_muted = false;
    std::string default_name;

    for (UINT i = 0; i < count; ++i) {
        ComPtr<IMMDevice> dev;
        if (FAILED(col->Item(i, &dev)) || !dev) continue;
        std::string id = get_device_id(dev.Get());
        std::string name = get_device_name(dev.Get());
        bool muted = false;
        float volume = 0.0f;
        get_device_mute_and_volume(dev.Get(), muted, volume);
        if (muted) ++muted_count; else ++hot;
        const bool is_def = (!default_id.empty() && id == default_id);
        if (is_def) {
            default_muted = muted;
            default_name = name;
        }
        devices.push_back({
            {"id", id},
            {"name", name},
            {"muted", muted},
            {"volume", static_cast<int>(std::lrintf(volume * 100.0f))},
            {"is_default", is_def}
        });
    }

    return {
        {"ok", true},
        {"count", static_cast<int>(count)},
        {"hot", hot},
        {"muted_count", muted_count},
        {"default_id", default_id},
        {"default_name", default_name},
        {"default_muted", default_muted},
        {"devices", devices}
    };
}

json cmd_mute(const std::string& target, bool set_muted) {
    auto enumerator = create_enumerator();
    int changed = 0;
    std::string affected_name;

    auto apply_one = [&](IMMDevice* dev) {
        ComPtr<IAudioEndpointVolume> vol;
        check_hr(dev->Activate(__uuidof(IAudioEndpointVolume), CLSCTX_ALL, nullptr,
                               reinterpret_cast<void**>(vol.GetAddressOf())),
                 "Activate(IAudioEndpointVolume)");
        check_hr(vol->SetMute(set_muted ? TRUE : FALSE, nullptr), "SetMute");
        affected_name = get_device_name(dev);
        ++changed;
    };

    if (target == "all") {
        ComPtr<IMMDeviceCollection> col;
        check_hr(enumerator->EnumAudioEndpoints(eCapture, DEVICE_STATE_ACTIVE, &col),
                 "EnumAudioEndpoints");
        UINT count = 0;
        check_hr(col->GetCount(&count), "GetCount");
        for (UINT i = 0; i < count; ++i) {
            ComPtr<IMMDevice> dev;
            if (SUCCEEDED(col->Item(i, &dev)) && dev) apply_one(dev.Get());
        }
    } else if (target.empty() || target == "default") {
        ComPtr<IMMDevice> dev;
        check_hr(enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &dev),
                 "GetDefaultAudioEndpoint");
        apply_one(dev.Get());
    } else {
        ComPtr<IMMDevice> dev;
        std::wstring wid = utf8_to_wide(target);
        check_hr(enumerator->GetDevice(wid.c_str(), &dev), "GetDevice");
        apply_one(dev.Get());
    }

    return {
        {"ok", true},
        {"target", target.empty() ? "default" : target},
        {"muted", set_muted},
        {"changed", changed},
        {"device_name", affected_name}
    };
}

json cmd_record(const std::string& out_path,
                const std::string& device_id,
                int max_sec,
                int silence_ms,
                int start_timeout_ms,
                float min_rms,
                const std::string& stop_file,
                uint32_t target_rate = kTargetSampleRate) {
    if (out_path.empty()) throw std::runtime_error("record requires --out <wav>");
    max_sec = std::clamp(max_sec, 1, 600);
    silence_ms = std::clamp(silence_ms, 0, 10000);
    start_timeout_ms = std::clamp(start_timeout_ms, 0, 30000);
    target_rate = std::clamp(target_rate, 8000u, 48000u);

    auto enumerator = create_enumerator();
    ComPtr<IMMDevice> dev;
    if (device_id.empty() || device_id == "default") {
        check_hr(enumerator->GetDefaultAudioEndpoint(eCapture, eConsole, &dev),
                 "GetDefaultAudioEndpoint");
    } else {
        std::wstring wid = utf8_to_wide(device_id);
        check_hr(enumerator->GetDevice(wid.c_str(), &dev), "GetDevice");
    }

    const std::string dev_name = get_device_name(dev.Get());
    bool dev_muted = false;
    float dev_vol = 0.0f;
    get_device_mute_and_volume(dev.Get(), dev_muted, dev_vol);

    ComPtr<IAudioClient> client;
    check_hr(dev->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                           reinterpret_cast<void**>(client.GetAddressOf())),
             "Activate(IAudioClient)");

    WAVEFORMATEX* raw_wf = nullptr;
    check_hr(client->GetMixFormat(&raw_wf), "GetMixFormat");
    std::unique_ptr<WAVEFORMATEX, CoTaskMemDeleter> wf(raw_wf);

    const SampleEncoding enc = detect_encoding(wf.get());
    if (enc == SampleEncoding::Unsupported) {
        throw std::runtime_error("Unsupported WASAPI capture mix format");
    }

    const REFERENCE_TIME buffer_duration = 10000000; // 1 second
    check_hr(client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, buffer_duration, 0, wf.get(), nullptr),
             "IAudioClient::Initialize");

    ComPtr<IAudioCaptureClient> capture;
    check_hr(client->GetService(__uuidof(IAudioCaptureClient),
                                reinterpret_cast<void**>(capture.GetAddressOf())),
             "GetService(IAudioCaptureClient)");

    check_hr(client->Start(), "IAudioClient::Start");

    const std::wstring stop_wpath = utf8_to_wide(stop_file);
    std::vector<float> captured;
    captured.reserve(static_cast<size_t>(wf->nSamplesPerSec) * static_cast<size_t>(max_sec));

    const uint64_t t_start = GetTickCount64();
    uint64_t last_voice_tick = t_start;
    bool speech_detected = false;
    float peak_rms = 0.0f;
    std::string stopped_by = "max_sec";

    std::vector<float> chunk;
    chunk.reserve(4096);

    while (true) {
        Sleep(20);
        uint32_t packet_len = 0;
        while (SUCCEEDED(capture->GetNextPacketSize(&packet_len)) && packet_len > 0) {
            BYTE* data = nullptr;
            uint32_t frames = 0;
            DWORD flags = 0;
            HRESULT hr = capture->GetBuffer(&data, &frames, &flags, nullptr, nullptr);
            if (FAILED(hr)) break;

            chunk.clear();
            const bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0;
            append_frames_as_mono(data, frames, wf->nChannels, enc, silent, chunk);
            capture->ReleaseBuffer(frames);

            const float rms = compute_rms(chunk);
            if (rms > peak_rms) peak_rms = rms;
            if (rms >= min_rms) {
                speech_detected = true;
                last_voice_tick = GetTickCount64();
            }
            captured.insert(captured.end(), chunk.begin(), chunk.end());
        }

        const uint64_t now = GetTickCount64();
        const uint64_t elapsed = now - t_start;

        if (!stop_wpath.empty() && file_exists(stop_wpath)) {
            stopped_by = "stop_file";
            break;
        }
        if (elapsed >= static_cast<uint64_t>(max_sec) * 1000ULL) {
            stopped_by = "max_sec";
            break;
        }
        if (speech_detected && silence_ms > 0 &&
            (now - last_voice_tick) >= static_cast<uint64_t>(silence_ms)) {
            stopped_by = "silence";
            break;
        }
        if (!speech_detected && start_timeout_ms > 0 && elapsed >= static_cast<uint64_t>(start_timeout_ms)) {
            stopped_by = "no_speech_timeout";
            break;
        }
    }

    client->Stop();

    const std::vector<int16_t> pcm16 = resample_linear_to_pcm16(captured, wf->nSamplesPerSec, target_rate);
    const std::vector<uint8_t> wav = build_wav_bytes(pcm16, target_rate);

    std::ofstream file(utf8_to_wide(out_path), std::ios::binary | std::ios::trunc);
    if (!file) throw std::runtime_error("Cannot open output WAV file for writing");
    file.write(reinterpret_cast<const char*>(wav.data()), static_cast<std::streamsize>(wav.size()));
    file.close();
    if (!file) throw std::runtime_error("Failed writing output WAV file");

    const uint64_t duration_ms = pcm16.empty()
        ? 0ULL
        : static_cast<uint64_t>((pcm16.size() * 1000ULL) / target_rate);

    return {
        {"ok", true},
        {"path", out_path},
        {"device_name", dev_name},
        {"muted", dev_muted},
        {"sample_rate", target_rate},
        {"src_sample_rate", wf->nSamplesPerSec},
        {"duration_ms", duration_ms},
        {"peak_rms", peak_rms},
        {"speech_detected", speech_detected},
        {"stopped_by", stopped_by},
        {"bytes", wav.size()}
    };
}

json cmd_play(const std::string& wav_path) {
    if (wav_path.empty()) throw std::runtime_error("play requires --in <wav>");
    std::wstring wpath = utf8_to_wide(wav_path);
    if (!file_exists(wpath)) throw std::runtime_error("WAV file not found");
    BOOL ok = PlaySoundW(wpath.c_str(), nullptr, SND_FILENAME | SND_SYNC | SND_NODEFAULT);
    if (!ok) throw std::runtime_error("PlaySoundW failed");
    return {
        {"ok", true},
        {"path", wav_path}
    };
}

int run_self_test() {
    // 1. Resample + downmix check (48kHz -> 16kHz sine wave)
    std::vector<float> mono48(4800, 0.0f);
    for (size_t i = 0; i < mono48.size(); ++i) {
        mono48[i] = 0.5f * std::sin(2.0f * 3.14159265f * 440.0f * static_cast<float>(i) / 48000.0f);
    }
    const float rms = compute_rms(mono48);
    if (rms < 0.30f || rms > 0.40f) {
        std::cerr << "FAIL: unexpected RMS " << rms << "\n";
        return 1;
    }
    const auto pcm16 = resample_linear_to_pcm16(mono48, 48000, kTargetSampleRate);
    if (pcm16.size() != 1600) {
        std::cerr << "FAIL: expected 1600 samples, got " << pcm16.size() << "\n";
        return 1;
    }
    // 2. WAV header framing check
    const auto wav = build_wav_bytes(pcm16, kTargetSampleRate);
    if (wav.size() != 44 + 1600 * 2) {
        std::cerr << "FAIL: unexpected WAV size " << wav.size() << "\n";
        return 1;
    }
    if (std::memcmp(wav.data(), "RIFF", 4) != 0 || std::memcmp(wav.data() + 8, "WAVE", 4) != 0) {
        std::cerr << "FAIL: invalid WAV header\n";
        return 1;
    }
    // 3. Stereo float32 downmix check
    const float stereo[4] = {0.5f, -0.5f, 0.8f, 0.4f};
    std::vector<float> mixed;
    append_frames_as_mono(reinterpret_cast<const uint8_t*>(stereo), 2, 2, SampleEncoding::Float32, false, mixed);
    if (mixed.size() != 2 || std::fabs(mixed[0]) > 1e-5f || std::fabs(mixed[1] - 0.6f) > 1e-5f) {
        std::cerr << "FAIL: stereo downmix mismatch\n";
        return 1;
    }
    // 4. Silent buffer flag produces zeros
    std::vector<float> silent_out;
    append_frames_as_mono(reinterpret_cast<const uint8_t*>(stereo), 2, 2, SampleEncoding::Float32, true, silent_out);
    if (silent_out.size() != 2 || silent_out[0] != 0.0f || silent_out[1] != 0.0f) {
        std::cerr << "FAIL: silent flag did not zero output\n";
        return 1;
    }
    std::cout << json({{"ok", true}, {"self_test", "passed"}}).dump() << "\n";
    return 0;
}

} // namespace

int main(int argc, char** argv) {
    try {
        if (argc < 2) {
            std::cerr << "Usage: desk-voice.exe [--self-test | devices | mute | record | play]\n";
            return 2;
        }
        const std::string cmd = argv[1];
        if (cmd == "--self-test") {
            return run_self_test();
        }

        ComScope com;
        if (!com.ok()) {
            throw std::runtime_error("COM initialization failed");
        }

        auto get_arg = [&](const std::string& flag, const std::string& fallback = "") -> std::string {
            for (int i = 2; i + 1 < argc; ++i) {
                if (flag == argv[i]) return argv[i + 1];
            }
            return fallback;
        };

        if (cmd == "devices") {
            std::cout << cmd_devices().dump() << "\n";
            return 0;
        }
        if (cmd == "mute") {
            const std::string target = get_arg("--device", "default");
            const std::string state = get_arg("--state", "");
            if (state != "mute" && state != "unmute") {
                throw std::runtime_error("mute requires --state mute|unmute");
            }
            std::cout << cmd_mute(target, state == "mute").dump() << "\n";
            return 0;
        }
        if (cmd == "record") {
            const std::string out_path = get_arg("--out");
            const std::string dev_id = get_arg("--device", "default");
            const int max_sec = std::stoi(get_arg("--max-sec", "15"));
            const int silence_ms = std::stoi(get_arg("--silence-ms", "1400"));
            const int start_timeout_ms = std::stoi(get_arg("--start-timeout-ms", "5000"));
            const float min_rms = std::stof(get_arg("--min-rms", "0.012"));
            const std::string stop_file = get_arg("--stop-file", "");
            const uint32_t rate = static_cast<uint32_t>(std::stoul(get_arg("--rate", "16000")));
            std::cout << cmd_record(out_path, dev_id, max_sec, silence_ms, start_timeout_ms, min_rms, stop_file, rate).dump() << "\n";
            return 0;
        }
        if (cmd == "play") {
            const std::string wav_path = get_arg("--in");
            std::cout << cmd_play(wav_path).dump() << "\n";
            return 0;
        }

        throw std::runtime_error("Unknown command: " + cmd);
    } catch (const std::exception& exc) {
        std::cout << json({{"ok", false}, {"error", exc.what()}}).dump() << "\n";
        std::cerr << exc.what() << "\n";
        return 1;
    }
}
