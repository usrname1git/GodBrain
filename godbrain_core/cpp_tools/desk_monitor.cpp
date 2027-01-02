#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <physicalmonitorenumerationapi.h>
#include <lowlevelmonitorconfigurationapi.h>
#include "../cpp_kernel/json.hpp"
#include <algorithm>
#include <array>
#include <charconv>
#include <cctype>
#include <iostream>
#include <map>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

using json = nlohmann::json;

enum class MonitorTarget { Dell, Samsung };

static MonitorTarget parse_target(const std::string& text) {
    if (text == "dell") return MonitorTarget::Dell;
    if (text == "samsung") return MonitorTarget::Samsung;
    throw std::runtime_error("Unsupported monitor target: " + text);
}

struct SamsungControl {
    const char* id;
    BYTE code;
    unsigned min_write;
};
static constexpr std::array<SamsungControl, 6> samsung_controls{{
    {"brightness", 0x10, 0},
    {"contrast", 0x12, 0},
    {"volume", 0x62, 0},
    {"red_gain", 0x16, 0},
    {"green_gain", 0x18, 0},
    {"blue_gain", 0x1A, 0}
}};

static const SamsungControl& find_samsung_control(const std::string& id) {
    for (const auto& control : samsung_controls) if (id == control.id) return control;
    throw std::runtime_error("Unsupported Samsung monitor control: " + id);
}

struct Preset {
    const char* id;
    const char* name;
    BYTE code;
    DWORD value;
    DWORD readback;
};
static constexpr std::array<Preset, 12> presets{{
    {"standard", "Standard", 0xDC, 0x00, 0x00},
    {"game1", "Game 1", 0xDC, 0x05, 0x04},
    {"comfortview", "ComfortView", 0xF0, 0x0C, 0x1D},
    {"game2", "Game 2", 0xF0, 0x0D, 0x1E},
    {"game3", "Game 3", 0xF0, 0x0E, 0x1F},
    {"fps", "FPS", 0xF0, 0x0F, 0x20},
    {"rts", "RTS", 0xF0, 0x10, 0x21},
    {"rpg", "RPG", 0xF0, 0x11, 0x22},
    {"sports", "Sports", 0xF0, 0x13, 0x2F},
    {"warm", "Warm", 0x14, 0x0B, 0x0E},
    {"cool", "Cool", 0x14, 0x08, 0x12},
    {"custom", "Custom Color", 0x14, 0x0C, 0x14}
}};

static unsigned number(const std::string& text, int base = 10) {
    unsigned value = 0;
    const auto result = std::from_chars(text.data(), text.data() + text.size(), value, base);
    if (text.empty() || result.ec != std::errc{} || result.ptr != text.data() + text.size())
        throw std::runtime_error("Invalid monitor value: " + text);
    return value;
}

static std::string group(const std::string& text, const std::string& name) {
    const std::string marker = name + "(";
    size_t begin = text.find(marker);
    if (begin == std::string::npos) throw std::runtime_error("Missing capability group: " + name);
    if (begin != 0 && text[begin - 1] != '(' && text[begin - 1] != ')' &&
        !std::isspace(static_cast<unsigned char>(text[begin - 1])))
        throw std::runtime_error("Invalid capability group boundary: " + name);
    if (text.find(marker, begin + marker.size()) != std::string::npos)
        throw std::runtime_error("Duplicate capability group: " + name);
    begin += marker.size();
    unsigned depth = 1;
    for (size_t i = begin; i < text.size(); ++i) {
        if (text[i] == '(') ++depth;
        if (text[i] == ')' && --depth == 0) return text.substr(begin, i - begin);
        if (depth > 8) throw std::runtime_error("Capability nesting is too deep");
    }
    throw std::runtime_error("Unclosed capability group: " + name);
}

struct Capabilities {
    std::string model;
    std::map<unsigned, std::vector<unsigned>> vcp;
    bool has(unsigned code) const { return vcp.count(code) != 0; }
    bool allows(unsigned code, unsigned value) const {
        const auto it = vcp.find(code);
        return it != vcp.end() &&
            std::find(it->second.begin(), it->second.end(), value) != it->second.end();
    }
};

static Capabilities parse_capabilities(const std::string& text) {
    if (text.empty() || text.size() > 16384) throw std::runtime_error("Invalid capability size");
    Capabilities result;
    result.model = group(text, "model");
    const std::string body = group(text, "vcp");
    size_t i = 0;
    auto spaces = [&]() { while (i < body.size() && std::isspace(static_cast<unsigned char>(body[i]))) ++i; };
    auto hex = [&]() {
        const size_t begin = i;
        while (i < body.size() && std::isxdigit(static_cast<unsigned char>(body[i]))) ++i;
        if (i == begin || i - begin > 4) throw std::runtime_error("Invalid VCP capability token");
        return number(body.substr(begin, i - begin), 16);
    };
    while (i < body.size()) {
        spaces();
        if (i == body.size()) break;
        const unsigned code = hex();
        if (code > 255 || result.vcp.count(code)) throw std::runtime_error("Invalid or duplicate VCP code");
        std::vector<unsigned> values;
        spaces();
        if (i < body.size() && body[i] == '(') {
            ++i;
            for (;;) {
                spaces();
                if (i == body.size()) throw std::runtime_error("Unclosed VCP values");
                if (body[i] == ')') { ++i; break; }
                values.push_back(hex());
            }
        }
        result.vcp.emplace(code, std::move(values));
    }
    return result;
}

static bool supported(const Capabilities& caps, const Preset& preset) {
    return caps.allows(preset.code, preset.value) && caps.allows(0xE2, preset.readback);
}

static const Preset& find_preset(const std::string& id) {
    for (const auto& preset : presets) if (id == preset.id) return preset;
    throw std::runtime_error("Unsupported color preset: " + id);
}

static void validate_change(const std::string& control, const std::string& value) {
    if (control == "preset") { find_preset(value); return; }
    if (control != "brightness" && control != "contrast" && control != "dark_stabilizer")
        throw std::runtime_error("Unsupported monitor control: " + control);
    const unsigned requested = number(value);
    if (control == "contrast" && requested < 25)
        throw std::runtime_error("Contrast must be between 25 and 100");
    if (requested > (control == "dark_stabilizer" ? 3u : 100u))
        throw std::runtime_error("Monitor value is outside the allowed range");
}

static void validate_change_for_target(MonitorTarget target, const std::string& control, const std::string& value) {
    if (target == MonitorTarget::Dell) {
        validate_change(control, value);
        return;
    }
    const auto& spec = find_samsung_control(control);
    const unsigned requested = number(value);
    if (control == "contrast" && requested < spec.min_write)
        throw std::runtime_error("Contrast must be between 25 and 100");
    if (requested < spec.min_write || requested > 100u)
        throw std::runtime_error("Monitor value is outside the allowed range");
}

static std::string win_error(const std::string& operation) {
    return operation + " failed (Windows error " + std::to_string(GetLastError()) + ")";
}

static bool dell_device(const std::wstring& id) {
    return id.size() >= 11 && _wcsnicmp(id.c_str(), L"MONITOR\\DEL", 11) == 0;
}

struct DisplayInterfaceInfo {
    std::string pnp;
    std::wstring reg_instance;
    std::string stable_id;
};

static DisplayInterfaceInfo parse_display_interface(const std::wstring& device_id) {
    const std::wstring prefix = L"\\\\?\\DISPLAY#";
    if (device_id.size() <= prefix.size() ||
        _wcsnicmp(device_id.c_str(), prefix.c_str(), prefix.size()) != 0)
        return {};
    const size_t pnp_end = device_id.find(L'#', prefix.size());
    if (pnp_end == std::wstring::npos || pnp_end == prefix.size() || (pnp_end - prefix.size()) > 32)
        return {};
    const size_t inst_start = pnp_end + 1;
    const size_t inst_end = device_id.find(L'#', inst_start);
    if (inst_end == std::wstring::npos || inst_end == inst_start || (inst_end - inst_start) > 128)
        return {};
    const std::wstring wpnp = device_id.substr(prefix.size(), pnp_end - prefix.size());
    const std::wstring winst = device_id.substr(inst_start, inst_end - inst_start);
    auto valid_part = [](const std::wstring& s) {
        for (const wchar_t ch : s) {
            if (ch == L'\\' || ch == L'/' || ch < 32 || ch > 126) return false;
        }
        return !s.empty();
    };
    if (!valid_part(wpnp) || !valid_part(winst)) return {};
    DisplayInterfaceInfo info;
    info.pnp.reserve(wpnp.size());
    for (const wchar_t ch : wpnp) info.pnp.push_back(static_cast<char>(std::toupper(static_cast<unsigned char>(ch))));
    info.reg_instance = L"DISPLAY\\" + wpnp + L"\\" + winst;
    info.stable_id = info.pnp + ":";
    for (const wchar_t ch : winst) info.stable_id.push_back(static_cast<char>(ch));
    return info;
}

static std::string vendor_name_from_pnp(const std::string& pnp) {
    if (pnp.size() < 3) return {};
    const std::string code = pnp.substr(0, 3);
    if (code == "DEL") return "Dell";
    if (code == "SAM") return "Samsung";
    if (code == "GSM") return "LG";
    if (code == "AUS" || code == "ACI") return "ASUS";
    if (code == "BNQ") return "BenQ";
    if (code == "AOC") return "AOC";
    if (code == "MSI") return "MSI";
    if (code == "GBT") return "Gigabyte";
    if (code == "ACR") return "Acer";
    if (code == "HWP" || code == "HPN") return "HP";
    if (code == "LEN") return "Lenovo";
    if (code == "PHL") return "Philips";
    if (code == "VSC") return "ViewSonic";
    if (code == "ENC") return "EIZO";
    if (code == "SNY") return "Sony";
    return {};
}

static unsigned min_contrast_for_monitor(const std::string& pnp, const std::string& model) {
    if (pnp.size() >= 3 && pnp.substr(0, 3) == "DEL") return 25u;
    if (model == "S2522HG") return 25u;
    return 0u;
}

static std::string friendly_monitor_name(const std::string& pnp, const std::string& model, unsigned index) {
    const std::string vendor = vendor_name_from_pnp(pnp);
    if (!vendor.empty() && !model.empty()) {
        if (model.size() >= vendor.size() && _strnicmp(model.c_str(), vendor.c_str(), vendor.size()) == 0)
            return model;
        return vendor + " " + model;
    }
    if (!model.empty()) return model;
    if (!vendor.empty()) return vendor + " Display " + std::to_string(index);
    if (!pnp.empty()) return pnp;
    return "Monitor " + std::to_string(index);
}

static std::string alias_for_monitor(const std::string& pnp, unsigned index) {
    const std::string vendor = vendor_name_from_pnp(pnp);
    if (!vendor.empty()) {
        std::string out;
        for (char c : vendor) out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
        return out;
    }
    return "mon" + std::to_string(index);
}

static void validate_generic_change(const std::string& control, const std::string& value, unsigned min_contrast) {
    const auto& spec = find_samsung_control(control);
    const unsigned requested = number(value);
    const unsigned min_allowed = (control == "contrast") ? min_contrast : spec.min_write;
    if (control == "contrast" && requested < min_allowed)
        throw std::runtime_error("Contrast must be between " + std::to_string(min_allowed) + " and 100");
    if (requested < min_allowed || requested > 100u)
        throw std::runtime_error("Monitor value is outside the allowed range");
}

static std::wstring samsung_interface_instance(const std::wstring& device_id) {
    const std::wstring prefix = L"\\\\?\\DISPLAY#SAM0D35#";
    if (device_id.size() <= prefix.size() ||
        _wcsnicmp(device_id.c_str(), prefix.c_str(), prefix.size()) != 0)
        return {};
    const size_t sep = device_id.find(L'#', prefix.size());
    if (sep == std::wstring::npos || sep == prefix.size()) return {};
    const std::wstring instance = device_id.substr(prefix.size(), sep - prefix.size());
    for (const wchar_t ch : instance) {
        if (ch == L'\\' || ch == L'/' || ch < 32) return {};
    }
    return L"DISPLAY\\SAM0D35\\" + instance;
}

static std::string edid_monitor_name(const std::vector<BYTE>& edid) {
    static constexpr std::array<BYTE, 8> header{0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00};
    if (edid.size() < 128 || !std::equal(header.begin(), header.end(), edid.begin()))
        throw std::runtime_error("Invalid monitor EDID header");
    for (const size_t offset : {54u, 72u, 90u, 108u}) {
        if (edid[offset] == 0x00 && edid[offset + 1] == 0x00 &&
            edid[offset + 2] == 0x00 && edid[offset + 3] == 0xFC && edid[offset + 4] == 0x00) {
            std::string name;
            for (size_t i = offset + 5; i < offset + 18; ++i) {
                const BYTE ch = edid[i];
                if (ch == 0x0A || ch == 0x00) break;
                if (ch < 32 || ch > 126) throw std::runtime_error("Invalid EDID monitor name character");
                name.push_back(static_cast<char>(ch));
            }
            while (!name.empty() && name.back() == ' ') name.pop_back();
            return name;
        }
    }
    return {};
}

static std::string read_edid_model_for_instance(const std::wstring& instance) {
    const std::wstring key_path = L"SYSTEM\\CurrentControlSet\\Enum\\" + instance + L"\\Device Parameters";
    HKEY key = nullptr;
    const LONG open_rc = RegOpenKeyExW(HKEY_LOCAL_MACHINE, key_path.c_str(), 0, KEY_READ, &key);
    if (open_rc != ERROR_SUCCESS)
        throw std::runtime_error("Open monitor EDID key failed (Windows error " + std::to_string(open_rc) + ")");
    struct KeyGuard {
        HKEY handle;
        ~KeyGuard() { if (handle) RegCloseKey(handle); }
    } guard{key};
    DWORD type = 0, size = 0;
    const LONG query_size = RegQueryValueExW(key, L"EDID", nullptr, &type, nullptr, &size);
    if (query_size != ERROR_SUCCESS || type != REG_BINARY || size < 128 || size > 4096)
        throw std::runtime_error("Monitor EDID is unavailable or invalid");
    std::vector<BYTE> bytes(size);
    const LONG query_data = RegQueryValueExW(key, L"EDID", nullptr, &type, bytes.data(), &size);
    if (query_data != ERROR_SUCCESS || type != REG_BINARY || size < 128)
        throw std::runtime_error("Read monitor EDID failed (Windows error " + std::to_string(query_data) + ")");
    bytes.resize(size);
    return edid_monitor_name(bytes);
}

template <typename Enumerate>
static std::wstring display_active_samsung_instance(const wchar_t* display, Enumerate enumerate) {
    std::wstring matched;
    for (DWORD index = 0; index < 32; ++index) {
        DISPLAY_DEVICEW device{};
        device.cb = sizeof(device);
        if (!enumerate(display, index, &device, EDD_GET_DEVICE_INTERFACE_NAME)) return matched;
        if (device.StateFlags & DISPLAY_DEVICE_ACTIVE) {
            const auto instance = samsung_interface_instance(device.DeviceID);
            if (!instance.empty()) {
                if (!matched.empty())
                    throw std::runtime_error("Multiple active Samsung C32F391 monitor identities: target is ambiguous");
                matched = instance;
            }
        }
    }
    throw std::runtime_error("Monitor identity enumeration exceeds its limit");
}

template <typename Enumerate>
static bool display_has_active_dell(const wchar_t* display, Enumerate enumerate) {
    unsigned matches = 0;
    for (DWORD index = 0; index < 32; ++index) {
        DISPLAY_DEVICEW device{};
        device.cb = sizeof(device);
        if (!enumerate(display, index, &device, 0)) return matches == 1;
        if ((device.StateFlags & DISPLAY_DEVICE_ACTIVE) && dell_device(device.DeviceID)) {
            if (++matches > 1)
                throw std::runtime_error("Multiple active Dell monitor identities: target is ambiguous");
        }
    }
    throw std::runtime_error("Monitor identity enumeration exceeds its limit");
}

struct PhysicalSet {
    std::vector<PHYSICAL_MONITOR> monitors;
    bool open = false;
    explicit PhysicalSet(HMONITOR monitor) {
        DWORD count = 0;
        if (!GetNumberOfPhysicalMonitorsFromHMONITOR(monitor, &count))
            throw std::runtime_error(win_error("Physical monitor count"));
        if (count == 0 || count > 16) throw std::runtime_error("Unexpected physical monitor count");
        monitors.resize(count);
        if (!GetPhysicalMonitorsFromHMONITOR(monitor, count, monitors.data()))
            throw std::runtime_error(win_error("Physical monitor enumeration"));
        open = true;
    }
    void close() {
        if (open) {
            const BOOL ok = DestroyPhysicalMonitors(static_cast<DWORD>(monitors.size()), monitors.data());
            open = false;
            if (!ok) throw std::runtime_error(win_error("Physical monitor handle cleanup"));
        }
    }
    ~PhysicalSet() {
        if (open && !DestroyPhysicalMonitors(static_cast<DWORD>(monitors.size()), monitors.data()))
            std::cerr << win_error("Physical monitor handle cleanup") << '\n';
    }
    PhysicalSet(const PhysicalSet&) = delete;
    PhysicalSet& operator=(const PhysicalSet&) = delete;
};

static BOOL CALLBACK collect_monitor(HMONITOR monitor, HDC, LPRECT, LPARAM data) {
    try {
        reinterpret_cast<std::vector<HMONITOR>*>(data)->push_back(monitor);
        return TRUE;
    } catch (const std::bad_alloc&) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return FALSE;
    }
}

struct Target {
    std::unique_ptr<PhysicalSet> owner;
    HANDLE handle = nullptr;
    bool selected = false; // Dxva2 handles are opaque; zero can be valid.
    Capabilities caps;
    std::string display;
    std::wstring topology;
    mutable bool read_failed = false;
};

static std::wstring topology_signature() {
    std::vector<HMONITOR> screens;
    if (!EnumDisplayMonitors(nullptr, nullptr, collect_monitor, reinterpret_cast<LPARAM>(&screens)))
        throw std::runtime_error(win_error("Display enumeration"));
    std::vector<std::wstring> identities;
    for (const auto screen : screens) {
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(screen, reinterpret_cast<MONITORINFO*>(&info)))
            throw std::runtime_error(win_error("Display identity"));
        std::wstring identity = std::to_wstring(reinterpret_cast<uintptr_t>(screen)) + L":" + info.szDevice;
        bool complete = false;
        for (DWORD index = 0; index < 32; ++index) {
            DISPLAY_DEVICEW device{};
            device.cb = sizeof(device);
            if (!EnumDisplayDevicesW(info.szDevice, index, &device, 0)) { complete = true; break; }
            if (device.StateFlags & DISPLAY_DEVICE_ACTIVE) {
                identity += L"|" + std::wstring(device.DeviceID) + L"|" + device.DeviceKey;
            }
        }
        if (!complete) throw std::runtime_error("Monitor identity enumeration exceeds its limit");
        identities.push_back(std::move(identity));
    }
    std::sort(identities.begin(), identities.end());
    std::wstring result;
    for (const auto& identity : identities) result += identity + L"\n";
    return result;
}

template <typename Discover>
static Target& session_target(std::unique_ptr<Target>& cached, const std::wstring& topology,
                              Discover discover) {
    if (!cached || cached->read_failed || cached->topology != topology) {
        if (cached && cached->owner) cached->owner->close();
        cached.reset();
        auto target = discover();
        target.topology = topology;
        cached = std::make_unique<Target>(std::move(target));
    }
    return *cached;
}

static bool match_physical_target(Target& target, HANDLE handle, Capabilities caps, const wchar_t* display) {
    if (caps.model != "S2522HG") return false;
    if (target.selected) throw std::runtime_error("Multiple Dell S2522HG monitors: target is ambiguous");
    target.handle = handle;
    target.caps = std::move(caps);
    for (const wchar_t* c = display; *c; ++c) target.display.push_back(static_cast<char>(*c));
    target.selected = true;
    return true;
}

static Target select_target() {
    std::vector<HMONITOR> screens;
    if (!EnumDisplayMonitors(nullptr, nullptr, collect_monitor, reinterpret_cast<LPARAM>(&screens)))
        throw std::runtime_error(win_error("Display enumeration"));
    Target target;
    for (const auto screen : screens) {
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(screen, reinterpret_cast<MONITORINFO*>(&info)))
            throw std::runtime_error(win_error("Display identity"));
        if (!display_has_active_dell(info.szDevice, EnumDisplayDevicesW)) continue;
        auto owner = std::make_unique<PhysicalSet>(screen);
        for (const auto& physical : owner->monitors) {
            DWORD length = 0;
            if (!GetCapabilitiesStringLength(physical.hPhysicalMonitor, &length))
                throw std::runtime_error(win_error("Monitor capabilities length"));
            if (length < 2 || length > 16384) throw std::runtime_error("Invalid monitor capability length");
            std::vector<char> text(length, '\0');
            if (!CapabilitiesRequestAndCapabilitiesReply(physical.hPhysicalMonitor, text.data(), length))
                throw std::runtime_error(win_error("Monitor capabilities"));
            if (std::find(text.begin(), text.end(), '\0') == text.end())
                throw std::runtime_error("Unterminated monitor capabilities");
            auto caps = parse_capabilities(text.data());
            match_physical_target(target, physical.hPhysicalMonitor, std::move(caps), info.szDevice);
        }
        if (target.selected && !target.owner) target.owner = std::move(owner);
        else owner->close();
    }
    if (!target.selected) throw std::runtime_error("Dell S2522HG not found; no monitor was changed");
    return target;
}

static Target select_samsung_target() {
    std::vector<HMONITOR> screens;
    if (!EnumDisplayMonitors(nullptr, nullptr, collect_monitor, reinterpret_cast<LPARAM>(&screens)))
        throw std::runtime_error(win_error("Display enumeration"));
    Target target;
    for (const auto screen : screens) {
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(screen, reinterpret_cast<MONITORINFO*>(&info)))
            throw std::runtime_error(win_error("Display identity"));
        const auto instance = display_active_samsung_instance(info.szDevice, EnumDisplayDevicesW);
        if (instance.empty()) continue;
        if (read_edid_model_for_instance(instance) != "C32F391") continue;
        auto owner = std::make_unique<PhysicalSet>(screen);
        if (owner->monitors.size() != 1)
            throw std::runtime_error("Samsung C32F391 physical monitor handle is ambiguous");
        if (target.selected)
            throw std::runtime_error("Multiple Samsung C32F391 monitors: target is ambiguous");
        target.handle = owner->monitors[0].hPhysicalMonitor;
        target.caps.model = "C32F391";
        for (const wchar_t* c = info.szDevice; *c; ++c) target.display.push_back(static_cast<char>(*c));
        target.selected = true;
        target.owner = std::move(owner);
    }
    if (!target.selected) throw std::runtime_error("Samsung C32F391 not found; no monitor was changed");
    return target;
}

static ULONGLONG last_samsung_ddc_ms = 0;
struct SamsungDdcPaceGuard {
    SamsungDdcPaceGuard() {
        const ULONGLONG now = GetTickCount64();
        if (last_samsung_ddc_ms != 0 && now >= last_samsung_ddc_ms && (now - last_samsung_ddc_ms) < 80) {
            Sleep(static_cast<DWORD>(80 - (now - last_samsung_ddc_ms)));
        }
    }
    ~SamsungDdcPaceGuard() {
        last_samsung_ddc_ms = GetTickCount64();
    }
};

static DWORD read_value(HANDLE monitor, BYTE code, DWORD* maximum = nullptr) {
    DWORD current = 0, max = 0;
    if (!GetVCPFeatureAndVCPFeatureReply(monitor, code, nullptr, &current, &max))
        throw std::runtime_error(win_error("Read VCP " + std::to_string(code)));
    if (maximum) *maximum = max;
    return current;
}

static DWORD read_samsung_value(HANDLE monitor, BYTE code, DWORD* maximum = nullptr) {
    SamsungDdcPaceGuard pace;
    return read_value(monitor, code, maximum);
}

static json samsung_feature(const Target& target, BYTE code) {
    try {
        DWORD maximum = 0;
        const DWORD value = read_samsung_value(target.handle, code, &maximum);
        if (maximum != 100 || value > maximum)
            throw std::runtime_error("Unexpected Samsung control range");
        return {{"supported", true}, {"current", value}, {"maximum", maximum}};
    } catch (const std::runtime_error& error) {
        target.read_failed = true;
        return {{"supported", false}, {"error", error.what()}};
    }
}

static json snapshot_samsung(const Target& target) {
    json result{{"schema_version", 1}, {"ok", true}, {"target", "samsung"},
        {"model", "Samsung C32F391"}, {"display", target.display}};
    for (const auto& control : samsung_controls) {
        result[control.id] = samsung_feature(target, control.code);
    }
    return result;
}

template <typename Read, typename SleepFn>
static void confirm_samsung_readback(HANDLE monitor, BYTE code, DWORD wanted, Read read, SleepFn sleep_fn) {
    std::string last_error;
    for (int attempt = 0; attempt < 5; ++attempt) {
        sleep_fn(100);
        try {
            const DWORD current = read(monitor, code);
            if (current == wanted) return;
            last_error.clear();
        } catch (const std::runtime_error& error) {
            last_error = error.what();
        }
    }
    if (!last_error.empty())
        throw std::runtime_error("Samsung monitor readback failed after write (" + last_error + "); refresh before retrying");
    throw std::runtime_error("Samsung monitor did not confirm the requested value; refresh before retrying");
}

static void apply_samsung_change(const Target& target, const std::string& control,
                                 const std::string& value, bool& may_have_changed) {
    validate_change_for_target(MonitorTarget::Samsung, control, value);
    const auto& spec = find_samsung_control(control);
    const auto state = samsung_feature(target, spec.code);
    if (state["supported"] != true) throw std::runtime_error(state["error"].get<std::string>());
    const DWORD wanted = number(value);
    {
        SamsungDdcPaceGuard pace;
        may_have_changed = true;
        if (!SetVCPFeature(target.handle, spec.code, wanted))
            throw std::runtime_error(win_error("Samsung monitor write"));
    }
    // Retry only the readback (including transient DDC/CI read errors), never the write.
    confirm_samsung_readback(target.handle, spec.code, wanted,
        [](HANDLE h, BYTE c) { return read_samsung_value(h, c); },
        [](DWORD ms) { Sleep(ms); });
}

static json operate_samsung(Target& target, const std::string& control, const std::string& value,
                            bool& may_have_changed) {
    const bool write = control != "read";
    if (write) apply_samsung_change(target, control, value, may_have_changed);
    auto result = snapshot_samsung(target);
    if (write) {
        if (result[control]["supported"] != true)
            throw std::runtime_error("The post-write snapshot could not read the changed Samsung control");
        if (result[control]["current"] != number(value))
            throw std::runtime_error("The Samsung monitor value changed again before confirmation; refresh");
        result["changed"] = {{"control", control}, {"requested", value}, {"verified", true}};
    }
    return result;
}

struct DiscoveredMonitor {
    unsigned index = 0;
    std::string id;
    std::string pnp;
    std::string model;
    std::string name;
    std::string alias;
    std::string display;
    bool primary = false;
    unsigned min_contrast = 0;
    std::unique_ptr<PhysicalSet> owner;
    HANDLE handle = nullptr;
    bool has_handle = false; // Dxva2 handles are opaque; zero (nullptr) is valid!
};

static DisplayInterfaceInfo active_display_interface(const wchar_t* display) {
    for (DWORD index = 0; index < 32; ++index) {
        DISPLAY_DEVICEW device{};
        device.cb = sizeof(device);
        if (!EnumDisplayDevicesW(display, index, &device, EDD_GET_DEVICE_INTERFACE_NAME)) break;
        if (device.StateFlags & DISPLAY_DEVICE_ACTIVE) {
            auto info = parse_display_interface(device.DeviceID);
            if (!info.stable_id.empty()) return info;
        }
    }
    return {};
}

static std::vector<DiscoveredMonitor> enumerate_all_monitors() {
    std::vector<HMONITOR> screens;
    if (!EnumDisplayMonitors(nullptr, nullptr, collect_monitor, reinterpret_cast<LPARAM>(&screens)))
        throw std::runtime_error(win_error("Display enumeration"));
    std::vector<DiscoveredMonitor> out;
    std::map<std::string, unsigned> alias_counts;
    unsigned idx = 0;
    for (const auto screen : screens) {
        MONITORINFOEXW info{};
        info.cbSize = sizeof(info);
        if (!GetMonitorInfoW(screen, reinterpret_cast<MONITORINFO*>(&info))) continue;
        ++idx;
        DiscoveredMonitor m;
        m.index = idx;
        m.primary = (info.dwFlags & MONITORINFOF_PRIMARY) != 0;
        for (const wchar_t* c = info.szDevice; *c; ++c) m.display.push_back(static_cast<char>(*c));

        const auto iface = active_display_interface(info.szDevice);
        m.pnp = iface.pnp;
        m.id = !iface.stable_id.empty() ? iface.stable_id : ("DISPLAY:" + std::to_string(idx));
        if (!iface.reg_instance.empty()) {
            try { m.model = read_edid_model_for_instance(iface.reg_instance); } catch (...) {}
        }
        try {
            auto owner = std::make_unique<PhysicalSet>(screen);
            if (!owner->monitors.empty()) {
                m.handle = owner->monitors[0].hPhysicalMonitor;
                m.has_handle = true;
                if (m.model.empty()) {
                    DWORD length = 0;
                    if (GetCapabilitiesStringLength(m.handle, &length) && length >= 2 && length <= 16384) {
                        std::vector<char> text(length + 1, '\0');
                        if (CapabilitiesRequestAndCapabilitiesReply(m.handle, text.data(), length)) {
                            text[length] = '\0';
                            try { m.model = parse_capabilities(text.data()).model; } catch (...) {}
                        }
                    }
                }
                m.owner = std::move(owner);
            }
        } catch (...) {}

        m.name = friendly_monitor_name(m.pnp, m.model, idx);
        m.min_contrast = min_contrast_for_monitor(m.pnp, m.model);
        std::string base_alias = alias_for_monitor(m.pnp, idx);
        unsigned seen = ++alias_counts[base_alias];
        m.alias = (seen == 1) ? base_alias : (base_alias + std::to_string(seen));
        out.push_back(std::move(m));
    }
    return out;
}

static json probe_generic_vcp(HANDLE handle, bool has_handle, BYTE code) {
    if (!has_handle) return {{"supported", false}, {"error", "No physical DDC/CI handle"}};
    try {
        DWORD maximum = 0;
        const DWORD value = read_samsung_value(handle, code, &maximum);
        if (maximum == 0 || maximum > 100 || value > maximum)
            throw std::runtime_error("Unexpected VCP range");
        return {{"supported", true}, {"current", value}, {"maximum", maximum}};
    } catch (const std::runtime_error& error) {
        return {{"supported", false}, {"error", error.what()}};
    }
}

static json snapshot_generic(const DiscoveredMonitor& m) {
    const json b = probe_generic_vcp(m.handle, m.has_handle, 0x10);
    const json c = probe_generic_vcp(m.handle, m.has_handle, 0x12);
    const json v = probe_generic_vcp(m.handle, m.has_handle, 0x62);
    const bool ddc_ok = (b["supported"] == true || c["supported"] == true || v["supported"] == true);
    return {
        {"schema_version", 1},
        {"ok", true},
        {"index", m.index},
        {"id", m.id},
        {"pnp", m.pnp},
        {"model", m.model},
        {"name", m.name},
        {"alias", m.alias},
        {"display", m.display},
        {"primary", m.primary},
        {"min_contrast", m.min_contrast},
        {"ddc_supported", ddc_ok},
        {"brightness", b},
        {"contrast", c},
        {"volume", v},
    };
}

static json discover_all_json() {
    auto list = enumerate_all_monitors();
    json arr = json::array();
    for (auto& m : list) {
        arr.push_back(snapshot_generic(m));
        if (m.owner) m.owner->close();
    }
    return {{"schema_version", 1}, {"ok", true}, {"monitors", arr}};
}

static json operate_generic(const std::string& target_id, unsigned target_index,
                            const std::string& control, const std::string& value,
                            bool& may_have_changed) {
    auto list = enumerate_all_monitors();
    DiscoveredMonitor* found = nullptr;
    for (auto& m : list) {
        if (!target_id.empty()) {
            if (_stricmp(m.id.c_str(), target_id.c_str()) == 0 ||
                _stricmp(m.alias.c_str(), target_id.c_str()) == 0) {
                found = &m;
                break;
            }
        } else if (target_index > 0 && m.index == target_index) {
            found = &m;
            break;
        }
    }
    if (!found) {
        for (auto& m : list) if (m.owner) m.owner->close();
        throw std::runtime_error("Requested monitor was not found; run --discover to refresh");
    }
    const bool write = (control != "read");
    if (write) {
        validate_generic_change(control, value, found->min_contrast);
        if (!found->has_handle) throw std::runtime_error("Monitor does not expose a DDC/CI handle");
        const auto& spec = find_samsung_control(control);
        const json state = probe_generic_vcp(found->handle, found->has_handle, spec.code);
        if (state["supported"] != true) throw std::runtime_error(state["error"].get<std::string>());
        const DWORD wanted = number(value);
        {
            SamsungDdcPaceGuard pace;
            may_have_changed = true;
            if (!SetVCPFeature(found->handle, spec.code, wanted))
                throw std::runtime_error(win_error("Monitor DDC/CI write"));
        }
        confirm_samsung_readback(found->handle, spec.code, wanted,
            [](HANDLE h, BYTE c) { return read_samsung_value(h, c); },
            [](DWORD ms) { Sleep(ms); });
    }
    json result = snapshot_generic(*found);
    if (write) {
        if (result.contains(control) && result[control]["supported"] == true) {
            if (result[control]["current"] != number(value))
                throw std::runtime_error("Monitor value changed again before confirmation; refresh");
        }
        result["changed"] = {{"control", control}, {"requested", value}, {"verified", true}};
    }
    for (auto& m : list) if (m.owner) m.owner->close();
    return result;
}

static DWORD dark_level(DWORD wire_value) {
    if (wire_value < 0x30 || wire_value > 0x33)
        throw std::runtime_error("Unknown Dark Stabilizer gaming reply");
    return wire_value - 0x30;
}

static bool supports_dark(const Capabilities& caps) {
    for (unsigned value = 0x30; value <= 0x33; ++value)
        if (!caps.allows(0xF4, value)) return false;
    return true;
}

static bool supports_dark_cycle(const Capabilities& caps) {
    return caps.model == "S2522HG" && caps.has(0xE3);
}

template <typename Write>
static void cycle_dark(const Capabilities& caps, HANDLE monitor, bool& may_have_changed, Write write) {
    if (!supports_dark_cycle(caps))
        throw std::runtime_error("Dark Stabilizer cycling is not advertised by the Dell S2522HG");
    may_have_changed = true;
    if (!write(monitor, 0xE3, 0x10))
        throw std::runtime_error(win_error("Dark Stabilizer cycle command"));
}

static DWORD read_dark(HANDLE monitor) {
    // F4=3F selects a read. The separate E3 cycle cannot establish the current level.
    if (!SetVCPFeature(monitor, 0xF4, 0x3F))
        throw std::runtime_error(win_error("Select Dark Stabilizer read"));
    Sleep(100);
    return dark_level(read_value(monitor, 0xF4));
}

template <typename Read = decltype(&read_value)>
static json feature(const Target& target, BYTE code, bool continuous, Read read = read_value) {
    if (code == 0xF4 && !supports_dark(target.caps))
        return {{"supported", false}, {"error", "Absolute Dark Stabilizer levels are not advertised. The separate cycle action does not report a current level."}};
    if (!target.caps.has(code)) return {{"supported", false}, {"error", "Control is not advertised by this monitor"}};
    try {
        DWORD maximum = 0;
        const DWORD value = code == 0xF4 ? read_dark(target.handle) : read(target.handle, code, &maximum);
        if (continuous && (maximum != 100 || value > maximum))
            throw std::runtime_error("Unexpected brightness/contrast range");
        return {{"supported", true}, {"current", value},
            {"maximum", continuous ? maximum : (code == 0xF4 ? 3u : 255u)}};
    } catch (const std::runtime_error& error) {
        target.read_failed = true;
        return {{"supported", false}, {"error", error.what()}};
    }
}

static json snapshot(const Target& target) {
    json result{{"schema_version", 1}, {"ok", true}, {"model", "Dell S2522HG"}, {"display", target.display},
        {"brightness", feature(target, 0x10, true)}, {"contrast", feature(target, 0x12, true)},
        {"dark_stabilizer", feature(target, 0xF4, false)}, {"preset", feature(target, 0xE2, false)},
        {"dark_stabilizer_cycle", {{"supported", supports_dark_cycle(target.caps)},
            {"readback_available", false}, {"current", nullptr}}},
        {"presets", json::array()}};
    if (!supports_dark_cycle(target.caps))
        result["dark_stabilizer_cycle"]["error"] = "Dell S2522HG E3 cycling is not advertised";
    for (const auto& preset : presets) {
        if (!supported(target.caps, preset)) continue;
        result["presets"].push_back({{"id", preset.id}, {"name", preset.name}});
        if (result["preset"]["supported"] == true && result["preset"]["current"] == preset.readback) {
            result["preset"]["id"] = preset.id;
            result["preset"]["name"] = preset.name;
        }
    }
    return result;
}

static void apply_change(const Target& target, const std::string& control, const std::string& value,
                         bool& may_have_changed) {
    validate_change(control, value);
    BYTE code = control == "brightness" ? 0x10 : control == "contrast" ? 0x12 : 0xF4;
    BYTE read_code = code;
    DWORD wanted = 0, expected = 0;
    if (control == "preset") {
        const auto& preset = find_preset(value);
        if (!supported(target.caps, preset)) throw std::runtime_error("Preset is not advertised by this monitor");
        code = preset.code; read_code = 0xE2; wanted = preset.value; expected = preset.readback;
        read_value(target.handle, read_code);
    } else {
        const auto state = feature(target, code, control != "dark_stabilizer");
        if (state["supported"] != true) throw std::runtime_error(state["error"].get<std::string>());
        wanted = expected = number(value);
        if (control == "dark_stabilizer") wanted += 0x30;
    }
    may_have_changed = true;
    if (!SetVCPFeature(target.handle, code, wanted)) throw std::runtime_error(win_error("Monitor write"));
    // Retry only the readback, never the write.
    for (int attempt = 0; attempt < 5; ++attempt) {
        Sleep(100);
        const DWORD current = control == "dark_stabilizer" ?
            read_dark(target.handle) : read_value(target.handle, read_code);
        if (current == expected) return;
    }
    throw std::runtime_error("Monitor did not confirm the requested value; refresh before retrying");
}

struct OperationLock {
    HANDLE handle = nullptr;
    OperationLock() {
        handle = CreateMutexW(nullptr, FALSE, L"Local\\GodBrain.DeskMonitor.v1");
        if (!handle) throw std::runtime_error(win_error("Monitor operation lock"));
        const DWORD wait = WaitForSingleObject(handle, 0);
        if (wait != WAIT_OBJECT_0 && wait != WAIT_ABANDONED) {
            CloseHandle(handle); handle = nullptr;
            throw std::runtime_error("Another monitor operation is running; try again after it finishes");
        }
    }
    ~OperationLock() { if (handle) { ReleaseMutex(handle); CloseHandle(handle); } }
};

static json self_test() {
    const auto caps = parse_capabilities("(prot(monitor)model(S2522HG)vcp(10 12 14(05 08 0B 0C) DC(00 05) F0(0D 0E 0C 0F 10 11 13) E2(00 20 21 22 2F 04 1E 1F 1D 0E 12 14) E3 F4(30 31 32 33)))");
    auto check = [](bool ok) { if (!ok) throw std::runtime_error("Offline monitor assertion failed"); };
    check(caps.model == "S2522HG" && caps.has(0xE3) && caps.vcp.at(0xE3).empty());
    check(supports_dark(caps));
    for (unsigned level = 0; level <= 3; ++level) check(dark_level(0x30 + level) == level);
    for (const auto& preset : presets) check(supported(caps, preset));
    check(find_preset("game2").code == 0xF0 && find_preset("game2").value == 0x0D &&
        find_preset("game2").readback == 0x1E);
    check(dell_device(L"MONITOR\\DELA1C2\\fixture") && !dell_device(L"MONITOR\\SAM1234\\fixture"));
    auto rejects = [&](auto action) {
        bool rejected = false;
        try { action(); } catch (const std::runtime_error&) { rejected = true; }
        check(rejected);
    };
    validate_change("brightness", "0"); validate_change("brightness", "100");
    rejects([]() { validate_change("brightness", "101"); });
    validate_change("contrast", "25"); validate_change("contrast", "100");
    for (unsigned value = 0; value < 25; ++value)
        rejects([&]() { validate_change("contrast", std::to_string(value)); });
    rejects([]() { validate_change("contrast", "101"); });
    bool unsafe_changed = false;
    rejects([&]() { apply_change(Target{}, "contrast", "24", unsafe_changed); });
    check(!unsafe_changed);
    auto monitor_ids = [&](const std::vector<std::pair<std::wstring, DWORD>>& identities) {
        return display_has_active_dell(L"fixture", [&](const wchar_t*, DWORD index,
                                                     DISPLAY_DEVICEW* device, DWORD) {
            if (index >= identities.size()) return FALSE;
            std::copy(identities[index].first.begin(), identities[index].first.end(), device->DeviceID);
            device->StateFlags = identities[index].second;
            return TRUE;
        });
    };
    check(monitor_ids({{L"MONITOR\\SAM1234\\stale", 2},
                       {L"MONITOR\\DELA1C2\\active", DISPLAY_DEVICE_ACTIVE | 2}}));
    check(!monitor_ids({{L"MONITOR\\DELA1C2\\stale", 2},
                        {L"MONITOR\\SAM1234\\active", DISPLAY_DEVICE_ACTIVE | 2}}));
    check(monitor_ids({{L"MONITOR\\DELA1C2\\stale", 2},
                       {L"MONITOR\\DELA1C2\\active", DISPLAY_DEVICE_ACTIVE | 2}}));
    check(!monitor_ids({}));
    rejects([&]() { monitor_ids({{L"MONITOR\\DELA1C2\\first", DISPLAY_DEVICE_ACTIVE},
                                 {L"MONITOR\\DELA1C2\\second", DISPLAY_DEVICE_ACTIVE}}); });
    rejects([]() {
        display_has_active_dell(L"fixture", [](const wchar_t*, DWORD, DISPLAY_DEVICEW*, DWORD) {
            return TRUE;
        });
    });
    for (unsigned level = 0; level <= 3; ++level) validate_change("dark_stabilizer", std::to_string(level));
    rejects([]() { validate_change("dark_stabilizer", "4"); });
    rejects([]() { dark_level(0x3F); });
    rejects([]() { dark_level(0x21); });
    rejects([]() { validate_change("dark_stabilizer", "65535"); });
    rejects([]() { validate_change("brightness", "-1"); });
    rejects([]() { validate_change("brightness", "50junk"); });
    rejects([]() { validate_change("brightness", "50.5"); });
    rejects([]() { validate_change("input", "1"); });
    rejects([]() { validate_change("preset", "hdr"); });
    rejects([]() { parse_capabilities("model(S2522HG)vcp(10(ZZ))"); });
    rejects([]() { parse_capabilities("model(S2522HG)vcp(10"); });
    rejects([]() { parse_capabilities("model(S2522HG)vcp(10 10)"); });
    rejects([]() { parse_capabilities("wrongmodel(S2522HG)vcp(10)"); });
    check(!supported(parse_capabilities("model(S2522HG)vcp(E2(1E) F0(0E))"), find_preset("game2")));
    check(!supports_dark(parse_capabilities("model(S2522HG)vcp(E3 F4(30 31))")));
    const auto legacy = parse_capabilities("model(S2522HG)vcp(10 12 E3)");
    check(supports_dark_cycle(legacy) && !supports_dark(legacy));
    Target zero_handle;
    check(!match_physical_target(zero_handle, nullptr, parse_capabilities("model(OTHER)vcp(E3)"), L"fixture"));
    check(!zero_handle.selected);
    check(match_physical_target(zero_handle, nullptr, legacy, L"fixture"));
    check(zero_handle.selected && zero_handle.handle == nullptr && zero_handle.display == "fixture");
    rejects([&]() { match_physical_target(zero_handle, nullptr, legacy, L"duplicate"); });
    unsigned writes = 0;
    bool changed = false;
    auto write = [&](HANDLE, BYTE code, DWORD value) {
        ++writes;
        check(code == 0xE3 && value == 0x10);
        return TRUE;
    };
    cycle_dark(legacy, nullptr, changed, write);
    check(writes == 1 && changed);
    writes = 0; changed = false;
    rejects([&]() { cycle_dark(parse_capabilities("model(S2522HG)vcp(10)"), nullptr, changed, write); });
    rejects([&]() { cycle_dark(parse_capabilities("model(OTHER)vcp(E3)"), nullptr, changed, write); });
    check(writes == 0 && !changed);
    rejects([&]() {
        cycle_dark(legacy, nullptr, changed, [&](HANDLE, BYTE code, DWORD value) {
            ++writes;
            check(code == 0xE3 && value == 0x10);
            SetLastError(ERROR_GEN_FAILURE);
            return FALSE;
        });
    });
    check(writes == 1 && changed);
    std::unique_ptr<Target> cached;
    unsigned discoveries = 0;
    auto discover = [&]() { ++discoveries; return Target{}; };
    session_target(cached, L"first", discover);
    session_target(cached, L"first", discover);
    check(discoveries == 1);
    session_target(cached, L"changed", discover);
    check(discoveries == 2);
    cached.reset();
    session_target(cached, L"changed", discover);
    check(discoveries == 3);
    cached->caps = legacy;
    unsigned reads = 0;
    const auto failed = feature(*cached, 0x10, true, [&](HANDLE, BYTE, DWORD*) -> DWORD {
        ++reads;
        throw std::runtime_error("Fixture advertised VCP read failed");
    });
    check(failed["supported"] == false && failed["error"] == "Fixture advertised VCP read failed");
    check(cached->read_failed);
    session_target(cached, L"changed", discover);
    check(discoveries == 4 && !cached->read_failed);
    cached->caps = legacy;
    const auto unreadable = feature(*cached, 0xF4, false, [&](HANDLE, BYTE, DWORD*) -> DWORD {
        ++reads; return 0;
    });
    check(unreadable["supported"] == false && reads == 1 && !cached->read_failed);
    const auto readable = feature(*cached, 0x12, true, [&](HANDLE, BYTE, DWORD* maximum) -> DWORD {
        ++reads; *maximum = 100; return 75;
    });
    check(readable["supported"] == true && readable["current"] == 75 && !cached->read_failed);
    session_target(cached, L"changed", discover);
    check(discoveries == 4);
    const auto refreshed = feature(*cached, 0x12, true, [&](HANDLE, BYTE, DWORD* maximum) -> DWORD {
        ++reads; *maximum = 100; return 60;
    });
    check(refreshed["current"] == 60 && reads == 3 && discoveries == 4);

    // Samsung C32F391 offline checks: EDID parsing, interface matching, bounds, independent cache.
    check(parse_target("dell") == MonitorTarget::Dell && parse_target("samsung") == MonitorTarget::Samsung);
    rejects([]() { parse_target("other"); });
    check(samsung_interface_instance(L"\\\\?\\DISPLAY#SAM0D35#5&5d15bda&0&UID4355#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}") ==
        L"DISPLAY\\SAM0D35\\5&5d15bda&0&UID4355");
    check(samsung_interface_instance(L"\\\\?\\DISPLAY#DELA1C2#5&5d15bda&0&UID4353#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}").empty());
    check(samsung_interface_instance(L"\\\\?\\DISPLAY#SAM0D35#bad\\path#guid").empty());
    std::vector<BYTE> edid(128, 0);
    edid[1] = edid[2] = edid[3] = edid[4] = edid[5] = edid[6] = 0xFF;
    edid[72 + 3] = 0xFC;
    const std::string model_name = "C32F391\n     ";
    for (size_t i = 0; i < model_name.size(); ++i) edid[72 + 5 + i] = static_cast<BYTE>(model_name[i]);
    check(edid_monitor_name(edid) == "C32F391");
    edid[0] = 0x01;
    rejects([&]() { edid_monitor_name(edid); });
    auto samsung_ids = [&](const std::vector<std::pair<std::wstring, DWORD>>& identities) {
        return display_active_samsung_instance(L"fixture", [&](const wchar_t*, DWORD index,
                                                               DISPLAY_DEVICEW* device, DWORD flags) {
            check(flags == EDD_GET_DEVICE_INTERFACE_NAME);
            if (index >= identities.size()) return FALSE;
            std::copy(identities[index].first.begin(), identities[index].first.end(), device->DeviceID);
            device->StateFlags = identities[index].second;
            return TRUE;
        });
    };
    check(samsung_ids({{L"\\\\?\\DISPLAY#SAM0D35#stale#g", 2},
                       {L"\\\\?\\DISPLAY#SAM0D35#active1#g", DISPLAY_DEVICE_ACTIVE}}) ==
        L"DISPLAY\\SAM0D35\\active1");
    check(samsung_ids({{L"\\\\?\\DISPLAY#DELA1C2#active#g", DISPLAY_DEVICE_ACTIVE}}).empty());
    rejects([&]() {
        samsung_ids({{L"\\\\?\\DISPLAY#SAM0D35#one#g", DISPLAY_DEVICE_ACTIVE},
                     {L"\\\\?\\DISPLAY#SAM0D35#two#g", DISPLAY_DEVICE_ACTIVE}});
    });
    for (const auto& ctrl : {"brightness", "contrast", "volume", "red_gain", "green_gain", "blue_gain"}) {
        validate_change_for_target(MonitorTarget::Samsung, ctrl, "0");
        validate_change_for_target(MonitorTarget::Samsung, ctrl, "100");
        rejects([&]() { validate_change_for_target(MonitorTarget::Samsung, ctrl, "101"); });
    }
    rejects([]() { validate_change_for_target(MonitorTarget::Samsung, "preset", "standard"); });
    rejects([]() { validate_change_for_target(MonitorTarget::Samsung, "dark_stabilizer", "1"); });
    rejects([]() { validate_change_for_target(MonitorTarget::Dell, "volume", "50"); });
    rejects([]() { validate_change_for_target(MonitorTarget::Dell, "red_gain", "50"); });
    std::unique_ptr<Target> cached_dell_fixture, cached_samsung_fixture;
    unsigned dell_disc = 0, sam_disc = 0;
    session_target(cached_dell_fixture, L"topo1", [&]() { ++dell_disc; return Target{}; });
    session_target(cached_samsung_fixture, L"topo1", [&]() { ++sam_disc; return Target{}; });
    session_target(cached_dell_fixture, L"topo1", [&]() { ++dell_disc; return Target{}; });
    session_target(cached_samsung_fixture, L"topo1", [&]() { ++sam_disc; return Target{}; });
    check(dell_disc == 1 && sam_disc == 1);
    // Transient Samsung readback errors should be retried without extra writes.
    unsigned read_attempts = 0, sleeps = 0;
    confirm_samsung_readback(nullptr, 0x10, 42,
        [&](HANDLE, BYTE) -> DWORD {
            ++read_attempts;
            if (read_attempts <= 2) throw std::runtime_error("transient DDC/CI I2C NACK");
            return read_attempts == 3 ? 40u : 42u;
        },
        [&](DWORD ms) { check(ms == 100); ++sleeps; });
    check(read_attempts == 4 && sleeps == 4);
    unsigned fail_attempts = 0;
    rejects([&]() {
        confirm_samsung_readback(nullptr, 0x10, 42,
            [&](HANDLE, BYTE) -> DWORD { ++fail_attempts; throw std::runtime_error("persistent read error"); },
            [](DWORD) {});
    });
    check(fail_attempts == 5);

    // Universal EDID discovery & generic VESA DDC/CI offline checks
    const auto lg_iface = parse_display_interface(L"\\\\?\\DISPLAY#GSM5B8F#5&12345&0&UID256#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}");
    check(lg_iface.pnp == "GSM5B8F" && lg_iface.reg_instance == L"DISPLAY\\GSM5B8F\\5&12345&0&UID256" &&
          lg_iface.stable_id == "GSM5B8F:5&12345&0&UID256");
    check(vendor_name_from_pnp("GSM5B8F") == "LG");
    check(vendor_name_from_pnp("AUS27A1") == "ASUS");
    check(vendor_name_from_pnp("DELA1C2") == "Dell");
    check(min_contrast_for_monitor("DELA1C2", "S2522HG") == 25u);
    check(min_contrast_for_monitor("GSM5B8F", "27GP850") == 0u);
    check(friendly_monitor_name("GSM5B8F", "27GP850", 1) == "LG 27GP850");
    check(friendly_monitor_name("DELA1C2", "DELL S2522HG", 1) == "DELL S2522HG");
    check(parse_display_interface(L"\\\\?\\DISPLAY#BAD\\ID#inst#guid").stable_id.empty());
    validate_generic_change("brightness", "0", 0u);
    validate_generic_change("contrast", "0", 0u);
    validate_generic_change("contrast", "25", 25u);
    rejects([]() { validate_generic_change("contrast", "24", 25u); });
    rejects([]() { validate_generic_change("brightness", "101", 0u); });

    return {{"schema_version", 1}, {"ok", true}, {"self_test", "passed"}};
}

static json operate(Target& target, const std::string& control, const std::string& value,
                    bool& may_have_changed) {
    const bool write = control != "read" && control != "dark_stabilizer_cycle";
    if (write) apply_change(target, control, value, may_have_changed);
    if (control == "dark_stabilizer_cycle")
        cycle_dark(target.caps, target.handle, may_have_changed, SetVCPFeature);
    auto result = snapshot(target);
    if (control == "dark_stabilizer_cycle") {
        result["action"] = {{"control", control}, {"command_accepted", true},
            {"state_verified", false}, {"current", nullptr}, {"vcp_code", 0xE3},
            {"value", 0x10}, {"write_count", 1}};
    }
    if (write) {
        if (result[control]["supported"] != true)
            throw std::runtime_error("The post-write snapshot could not read the changed control");
        const DWORD expected = control == "preset" ? find_preset(value).readback : number(value);
        if (result[control]["current"] != expected)
            throw std::runtime_error("The monitor value changed again before confirmation; refresh");
        result["changed"] = {{"control", control}, {"requested", value}, {"verified", true}};
    }
    return result;
}

static int serve() {
    std::unique_ptr<Target> cached_dell;
    std::unique_ptr<Target> cached_samsung;
    std::string line;
    while (std::getline(std::cin, line)) {
        bool may_have_changed = false;
        bool hardware_phase = false;
        MonitorTarget which = MonitorTarget::Dell;
        try {
            if (line.size() > 1024) throw std::runtime_error("Monitor request is too large");
            const auto request = json::parse(line);
            if (!request.is_object() || !request.contains("control") || !request["control"].is_string())
                throw std::runtime_error("Invalid monitor session request");
            for (const auto& item : request.items()) {
                if (item.key() != "control" && item.key() != "value" && item.key() != "target")
                    throw std::runtime_error("Invalid monitor session request");
                if (!item.value().is_string())
                    throw std::runtime_error("Invalid monitor session request");
            }
            which = parse_target(request.value("target", std::string{"dell"}));
            const auto control = request["control"].get<std::string>();
            const auto value = request.value("value", std::string{});
            if (control == "read") {
                if (!value.empty()) throw std::runtime_error("Read/cycle takes no value");
            } else if (control == "dark_stabilizer_cycle") {
                if (which != MonitorTarget::Dell)
                    throw std::runtime_error("Dark Stabilizer cycling is only supported on Dell S2522HG");
                if (!value.empty()) throw std::runtime_error("Read/cycle takes no value");
            } else {
                validate_change_for_target(which, control, value);
            }
            hardware_phase = true;
            OperationLock lock;
            const auto topology = topology_signature();
            auto& slot = which == MonitorTarget::Dell ? cached_dell : cached_samsung;
            auto& target = session_target(slot, topology, [&]() {
                auto found = which == MonitorTarget::Dell ? select_target() : select_samsung_target();
                if (topology_signature() != topology)
                    throw std::runtime_error("Display topology changed during discovery; refresh");
                return found;
            });
            const auto reply = which == MonitorTarget::Dell
                ? operate(target, control, value, may_have_changed)
                : operate_samsung(target, control, value, may_have_changed);
            std::cout << reply.dump() << '\n' << std::flush;
        } catch (const std::exception& error) {
            if (hardware_phase) {
                auto& slot = which == MonitorTarget::Dell ? cached_dell : cached_samsung;
                slot.reset();
            }
            std::cout << json{{"schema_version", 1}, {"ok", false}, {"error", error.what()},
                {"may_have_changed", may_have_changed}}.dump() << '\n' << std::flush;
        }
    }
    if (cached_dell && cached_dell->owner) cached_dell->owner->close();
    if (cached_samsung && cached_samsung->owner) cached_samsung->owner->close();
    return 0;
}

int main(int argc, char** argv) {
    bool may_have_changed = false;
    try {
        if (argc == 2 && std::string(argv[1]) == "--self-test") {
            std::cout << self_test().dump() << '\n'; return 0;
        }
        if (argc == 2 && std::string(argv[1]) == "--serve") return serve();
        if (argc == 2 && std::string(argv[1]) == "--discover") {
            OperationLock lock;
            std::cout << discover_all_json().dump() << '\n';
            return 0;
        }
        if (argc >= 4 && (std::string(argv[1]) == "--target-id" || std::string(argv[1]) == "--target-index")) {
            const bool by_id = (std::string(argv[1]) == "--target-id");
            const std::string target_id = by_id ? std::string(argv[2]) : std::string{};
            const unsigned target_index = by_id ? 0u : number(argv[2]);
            if (!by_id && (target_index < 1u || target_index > 16u))
                throw std::runtime_error("Monitor index must be between 1 and 16");
            const int rem = argc - 3;
            const bool write = rem == 3 && std::string(argv[3]) == "--set";
            const bool read = rem == 1 && std::string(argv[3]) == "--read";
            if (!write && !read)
                throw std::runtime_error("Usage: desk-monitor --target-id ID | --target-index N --read | --set CONTROL VALUE");
            if (write) validate_generic_change(argv[4], argv[5], 0u);
            OperationLock lock;
            auto result = operate_generic(target_id, target_index, write ? argv[4] : "read", write ? argv[5] : "", may_have_changed);
            std::cout << result.dump() << '\n';
            return 0;
        }
        int argi = 1;
        MonitorTarget which = MonitorTarget::Dell;
        if (argc >= 4 && std::string(argv[1]) == "--target") {
            which = parse_target(argv[2]);
            argi = 3;
        }
        const int rem = argc - argi;
        const bool write = rem == 3 && std::string(argv[argi]) == "--set";
        const bool cycle = rem == 1 && std::string(argv[argi]) == "--cycle-dark";
        const bool read = rem == 1 && std::string(argv[argi]) == "--read";
        if (!write && !cycle && !read)
            throw std::runtime_error("Usage: desk-monitor [--target dell|samsung] --read | --cycle-dark | --set CONTROL VALUE | --serve | --self-test");
        if (cycle && which != MonitorTarget::Dell)
            throw std::runtime_error("Dark Stabilizer cycling is only supported on Dell S2522HG");
        if (write) validate_change_for_target(which, argv[argi + 1], argv[argi + 2]);
        OperationLock lock;
        auto target = which == MonitorTarget::Dell ? select_target() : select_samsung_target();
        auto result = which == MonitorTarget::Dell
            ? operate(target, write ? argv[argi + 1] : cycle ? "dark_stabilizer_cycle" : "read",
                      write ? argv[argi + 2] : "", may_have_changed)
            : operate_samsung(target, write ? argv[argi + 1] : "read",
                              write ? argv[argi + 2] : "", may_have_changed);
        target.owner->close();
        std::cout << result.dump() << '\n';
        return 0;
    } catch (const std::exception& error) {
        std::cout << json{{"schema_version", 1}, {"ok", false}, {"error", error.what()},
            {"may_have_changed", may_have_changed}}.dump() << '\n';
        return 1;
    }
}
