// Level 13 Degree Capstone Exams — one Carmack/principal-level exam per track:
//   - PowerShell 7: Modular $PROFILE runtime with topological lazy-loading & hook isolation
//   - C++17 (/W4 /WX): Carmack-style fixed-point precalculated text-LUT raycaster & texture mapper
//   - Rust 2021 (-D warnings, zero unsafe): RFC 7541 HTTP/2 HPACK stateful header compressor/decompressor

export const SYSTEMS_CAPSTONE_COURSES = [
  {
    id: 'ps-modular-profile-engine-v1',
    track: 'powershell',
    discipline: 'PowerShell 7',
    level: 13,
    capstone: true,
    title: 'CAPSTONE: Modular $PROFILE engine with lazy loading & hook isolation',
    fileName: 'solution.ps1',
    prerequisites: ['ps-template-engine-v1'],
    brief: [
      'Degree Capstone Exam — build a pure, zero-side-effect modular PowerShell 7 `$PROFILE` runtime under `Set-StrictMode -Version Latest`.',
      'Define these 5 functions:',
      '1. `New-ProfileRuntime` — returns an initialized runtime hashtable/object tracking registered modules, loaded modules, aliases, alias override audit entries, command invocation counts, and isolated hook errors.',
      '2. `Register-ProfileModule -Runtime $rt -Name <string> -DependsOn <string[]> -Commands <hashtable> [-Aliases <hashtable>] [-Init <scriptblock>] [-PrePrompt <scriptblock>] [-PostCommand <scriptblock>] [-Force]`',
      '   - Reject empty or duplicate module names. `-Init` MUST NOT run during registration (strict lazy loading).',
      '   - Aliases map alias name -> canonical command name. Reject alias collisions by throwing unless `-Force` is passed; when `-Force` overrides an existing alias, record `[pscustomobject]@{ Alias; Previous; Current; Module }` in the runtime override log.',
      '3. `Invoke-ProfileCommand -Runtime $rt -Command <string> [-Args <object[]>]`',
      '   - Resolve aliases to canonical command name (throw if unknown).',
      '   - Lazily load the owning module and all transitive `-DependsOn` modules in strict topological order (dependencies before dependents; throw on missing dependency or dependency cycle). Each module `-Init` runs AT MOST ONCE.',
      '   - Execute the command scriptblock passing `@Args` (via `& $sb @Args`) and increment its invocation counter.',
      '   - Run registered `PostCommand` hooks (of already-loaded modules in load order) inside isolated `try/catch`; record hook exceptions in `HookErrors` without failing the command return value.',
      '4. `Invoke-ProfilePrompt -Runtime $rt` — execute `PrePrompt` hooks of registered modules in registration order inside isolated `try/catch` (recording errors in `HookErrors`) and join non-empty string outputs with `" "`.',
      '5. `Get-ProfileDiagnostics -Runtime $rt` — return `[pscustomobject]@{ RegisteredCount = [int]; LoadedModules = [string[]]; LazyModules = [string[]]; AliasOverrides = [object[]]; InvocationCounts = [hashtable]; HookErrors = [string[]] }`.',
    ].join('\n'),
    reference: `function New-ProfileRuntime {
    [CmdletBinding()]
    param()
    Set-StrictMode -Version Latest
    return @{
        Modules = [ordered]@{}
        Commands = @{}
        Aliases = @{}
        LoadedOrder = [System.Collections.Generic.List[string]]::new()
        LoadedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        AliasOverrides = [System.Collections.Generic.List[object]]::new()
        InvocationCounts = @{}
        HookErrors = [System.Collections.Generic.List[string]]::new()
    }
}

function Register-ProfileModule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Runtime,
        [Parameter(Mandatory)][string]$Name,
        [AllowEmptyCollection()][string[]]$DependsOn = @(),
        [Parameter(Mandatory)][hashtable]$Commands,
        [hashtable]$Aliases = @{},
        [scriptblock]$Init = $null,
        [scriptblock]$PrePrompt = $null,
        [scriptblock]$PostCommand = $null,
        [switch]$Force
    )
    Set-StrictMode -Version Latest
    if ([string]::IsNullOrWhiteSpace($Name)) { throw "Module name cannot be empty" }
    if ($Runtime.Modules.Contains($Name)) { throw "Duplicate module: $Name" }
    foreach ($cmdName in $Commands.Keys) {
        if ($Runtime.Commands.ContainsKey($cmdName) -and -not $Force) {
            throw "Command collision: $cmdName"
        }
    }
    foreach ($al in $Aliases.Keys) {
        if ($Runtime.Aliases.ContainsKey($al)) {
            if (-not $Force) { throw "Alias collision: $al" }
            $Runtime.AliasOverrides.Add([pscustomobject]@{
                Alias = [string]$al
                Previous = [string]$Runtime.Aliases[$al]
                Current = [string]$Aliases[$al]
                Module = $Name
            })
        }
    }
    $mod = @{
        Name = $Name
        DependsOn = [string[]]@($DependsOn)
        Commands = $Commands
        Aliases = $Aliases
        Init = $Init
        PrePrompt = $PrePrompt
        PostCommand = $PostCommand
    }
    $Runtime.Modules[$Name] = $mod
    foreach ($cmdName in $Commands.Keys) {
        $Runtime.Commands[[string]$cmdName] = @{ Module = $Name; Body = $Commands[$cmdName] }
    }
    foreach ($al in $Aliases.Keys) {
        $Runtime.Aliases[[string]$al] = [string]$Aliases[$al]
    }
}

function Invoke-ProfileCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Runtime,
        [Parameter(Mandatory)][string]$Command,
        [AllowEmptyCollection()][object[]]$Args = @()
    )
    Set-StrictMode -Version Latest
    $resolved = $Command
    if ($Runtime.Aliases.ContainsKey($resolved)) {
        $resolved = [string]$Runtime.Aliases[$resolved]
    }
    if (-not $Runtime.Commands.ContainsKey($resolved)) {
        throw "Unknown profile command: $Command"
    }
    $visiting = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $ensureLoaded = $null
    $ensureLoaded = {
        param([string]$modName)
        if ($Runtime.LoadedSet.Contains($modName)) { return }
        if (-not $Runtime.Modules.Contains($modName)) { throw "Missing dependency module: $modName" }
        if (-not $visiting.Add($modName)) { throw "Cyclic module dependency involving: $modName" }
        $m = $Runtime.Modules[$modName]
        foreach ($dep in $m.DependsOn) {
            & $ensureLoaded $dep
        }
        [void]$visiting.Remove($modName)
        if ($null -ne $m.Init) {
            & $m.Init $Runtime
        }
        [void]$Runtime.LoadedSet.Add($modName)
        $Runtime.LoadedOrder.Add($modName)
    }
    $entry = $Runtime.Commands[$resolved]
    & $ensureLoaded $entry.Module
    if (-not $Runtime.InvocationCounts.ContainsKey($resolved)) {
        $Runtime.InvocationCounts[$resolved] = 0
    }
    $Runtime.InvocationCounts[$resolved] = [int]$Runtime.InvocationCounts[$resolved] + 1
    $result = if ($Args.Count -gt 0) { & $entry.Body @Args } else { & $entry.Body }
    foreach ($modName in $Runtime.LoadedOrder) {
        $hook = $Runtime.Modules[$modName].PostCommand
        if ($null -ne $hook) {
            try {
                [void](& $hook $resolved $result)
            } catch {
                $Runtime.HookErrors.Add("$modName/PostCommand: $($_.Exception.Message)")
            }
        }
    }
    return $result
}

function Invoke-ProfilePrompt {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Runtime)
    Set-StrictMode -Version Latest
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($modName in $Runtime.Modules.Keys) {
        $hook = $Runtime.Modules[$modName].PrePrompt
        if ($null -ne $hook) {
            try {
                $txt = [string](& $hook $Runtime)
                if (-not [string]::IsNullOrWhiteSpace($txt)) { $parts.Add($txt.Trim()) }
            } catch {
                $Runtime.HookErrors.Add("$modName/PrePrompt: $($_.Exception.Message)")
            }
        }
    }
    return ($parts -join ' ')
}

function Get-ProfileDiagnostics {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Runtime)
    Set-StrictMode -Version Latest
    $lazy = [System.Collections.Generic.List[string]]::new()
    foreach ($modName in $Runtime.Modules.Keys) {
        if (-not $Runtime.LoadedSet.Contains($modName)) { $lazy.Add([string]$modName) }
    }
    return [pscustomobject]@{
        RegisteredCount = $Runtime.Modules.Count
        LoadedModules = [string[]]$Runtime.LoadedOrder.ToArray()
        LazyModules = [string[]]$lazy.ToArray()
        AliasOverrides = @($Runtime.AliasOverrides.ToArray())
        InvocationCounts = $Runtime.InvocationCounts.Clone()
        HookErrors = [string[]]$Runtime.HookErrors.ToArray()
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const mul = seed === 1 ? 3 : 7;
      return `Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\\solution.ps1"
$rt = New-ProfileRuntime
$initLog = [System.Collections.Generic.List[string]]::new()
Register-ProfileModule -Runtime $rt -Name 'core' -DependsOn @() -Init { param($r) $initLog.Add('core') } -Commands @{ 'Get-Base' = { param($x) [int]$x * ${mul} } } -Aliases @{ gb = 'Get-Base' } -PrePrompt { '[CORE]' }
Register-ProfileModule -Runtime $rt -Name 'net' -DependsOn @('core') -Init { param($r) $initLog.Add('net') } -Commands @{ 'Get-Score' = { param($x) (Invoke-ProfileCommand -Runtime $rt -Command 'gb' -Args @($x)) + 1 } } -Aliases @{ gs = 'Get-Score' } -PostCommand { param($c,$v) throw 'boom-hook' }
Register-ProfileModule -Runtime $rt -Name 'unused' -DependsOn @() -Init { param($r) $initLog.Add('unused') } -Commands @{ 'Get-Never' = { 'no' } } -PrePrompt { throw 'prompt-boom' }
if ($initLog.Count -ne 0) { throw "Modules initialized eagerly!" }
$threw = $false
try { Register-ProfileModule -Runtime $rt -Name 'dup' -DependsOn @() -Commands @{ 'Get-X' = { 1 } } -Aliases @{ gb = 'Get-X' } } catch { $threw = $true }
if (-not $threw) { throw "Alias collision not rejected" }
Register-ProfileModule -Runtime $rt -Name 'overrideMod' -DependsOn @() -Commands @{ 'Get-X' = { 99 } } -Aliases @{ gs = 'Get-X' } -Force
$v1 = Invoke-ProfileCommand -Runtime $rt -Command 'Get-Score' -Args @(4)
if ($v1 -ne (4 * ${mul} + 1)) { throw "Bad score: $v1" }
if (($initLog -join ',') -ne 'core,net') { throw "Bad init order: $($initLog -join ',')" }
$v2 = Invoke-ProfileCommand -Runtime $rt -Command 'gs'
if ($v2 -ne 99) { throw "Forced alias override failed: $v2" }
$prompt = Invoke-ProfilePrompt -Runtime $rt
if ($prompt -ne '[CORE]') { throw "Prompt isolation failed: $prompt" }
$diag = Get-ProfileDiagnostics -Runtime $rt
if ($diag.RegisteredCount -ne 4 -or ($diag.LazyModules -join ',') -ne 'unused') { throw "Lazy diagnostics wrong" }
if ($diag.AliasOverrides.Count -ne 1 -or $diag.HookErrors.Count -lt 2) { throw "Audit/HookErrors wrong" }
$rtCyc = New-ProfileRuntime
Register-ProfileModule -Runtime $rtCyc -Name 'a' -DependsOn @('b') -Commands @{ ca = { 1 } }
Register-ProfileModule -Runtime $rtCyc -Name 'b' -DependsOn @('a') -Commands @{ cb = { 2 } }
$cycThrew = $false
try { [void](Invoke-ProfileCommand -Runtime $rtCyc -Command 'ca') } catch { $cycThrew = $true }
if (-not $cycThrew) { throw "Cycle not rejected" }
Write-Output "PASS:${nonce}"
`;
    },
  },

  {
    id: 'cpp-carmack-lut-raycaster-v1',
    track: 'cpp',
    discipline: 'C++17 /W4 /WX',
    level: 13,
    capstone: true,
    title: 'CAPSTONE: Carmack fixed-point text-LUT raycaster & texture mapper',
    fileName: 'solution.hpp',
    prerequisites: ['cpp-wal-codec-v1'],
    brief: [
      'Degree Capstone Exam (Carmack track) — build a header-only C++17 precalculated text-LUT fixed-point DDA raycaster & wall texture mapper compiling under MSVC `/std:c++17 /EHsc /W4 /WX`.',
      'IMPORTANT: Define `LutTables`, `RayFrame`, and all three functions (`serialize_lut_text`, `parse_lut_text`, `render_fixed_raycast`) in the global namespace (mark free functions `inline`, do NOT wrap them inside a namespace or class).',
      'Types:',
      '- `struct LutTables { uint32_t angle_steps = 0; uint32_t tex_size = 0; std::vector<int32_t> sin_q16; std::vector<int32_t> cos_q16; std::vector<uint32_t> texels; };`',
      '- `struct RayFrame { uint32_t width = 0; uint32_t height = 0; std::vector<uint32_t> rgb; uint64_t fnv1a_checksum = 0; uint32_t hit_columns = 0; };`',
      'Functions:',
      '1. `std::string serialize_lut_text(uint32_t angle_steps, uint32_t tex_size)`',
      '   - Precomputes `angle_steps` (power of two >= 64) Q16.16 signed fixed-point `sin` and `cos` tables (`round(sin(2*pi*i/N)*65536)`) plus a `tex_size * tex_size` (power of two >= 8) deterministic RGB888 procedural texture (non-uniform brick/XOR pattern).',
      '   - Emits ASCII text with exact lines: `ANGLE_STEPS <N>`, `SIN <v0> <v1> ...`, `COS <v0> <v1> ...`, `TEX_SIZE <T>`, `TEX <hex0> <hex1> ...`.',
      '2. `std::optional<LutTables> parse_lut_text(std::string_view text)` — strictly parses and validates counts, power-of-two sizes, and value syntax (returns `std::nullopt` on malformed/truncated text).',
      '3. `RayFrame render_fixed_raycast(const LutTables& lut, const std::vector<uint8_t>& map, uint32_t map_w, uint32_t map_h, int32_t cam_x_q16, int32_t cam_y_q16, uint32_t cam_angle_idx, uint32_t screen_w, uint32_t screen_h)`',
      '   - Casts one ray per column across a ~60-degree FOV (angle spread `angle_steps / 6`) using ONLY integer/Q16.16 fixed-point DDA math with `lut.sin_q16` and `lut.cos_q16` (no `float`/`double` inside `render_fixed_raycast`!).',
      '   - Computes fisheye-corrected perpendicular distance (using `cos` of relative ray angle from `lut.cos_q16`), maps hit coordinates to texture `(u, v)` in `lut.texels`, applies side-face half-brightness shading (`(c >> 1) & 0x7F7F7Fu`) on Y-side hits, fills sky (`0x182436u`) above and floor (`0x262626u`) below.',
      '   - Computes 64-bit FNV-1a checksum (`offset=14695981039346656037ULL`, `prime=1099511628211ULL`) over all pixels (little-endian 4 bytes per pixel) and records `hit_columns`. Must handle axis-aligned rays (`dir == 0`) with zero division-by-zero.',
    ].join('\n'),
    reference: `#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <iomanip>
#include <optional>
#include <sstream>
#include <string>
#include <string_view>
#include <vector>

struct LutTables {
    uint32_t angle_steps = 0;
    uint32_t tex_size = 0;
    std::vector<int32_t> sin_q16;
    std::vector<int32_t> cos_q16;
    std::vector<uint32_t> texels;
};

struct RayFrame {
    uint32_t width = 0;
    uint32_t height = 0;
    std::vector<uint32_t> rgb;
    uint64_t fnv1a_checksum = 0;
    uint32_t hit_columns = 0;
};

namespace carmack_detail {
inline bool is_pow2(uint32_t v) { return v != 0 && (v & (v - 1u)) == 0; }

inline uint64_t fnv1a_pixels(const std::vector<uint32_t>& px) {
    uint64_t h = 14695981039346656037ULL;
    for (uint32_t c : px) {
        for (int b = 0; b < 4; ++b) {
            h ^= static_cast<uint64_t>((c >> (b * 8)) & 0xFFu);
            h *= 1099511628211ULL;
        }
    }
    return h;
}
} // namespace carmack_detail

inline std::string serialize_lut_text(uint32_t angle_steps, uint32_t tex_size) {
    if (!carmack_detail::is_pow2(angle_steps) || angle_steps < 64u ||
        !carmack_detail::is_pow2(tex_size) || tex_size < 8u) {
        return "";
    }
    constexpr double kTwoPi = 6.283185307179586476925286766559;
    std::ostringstream oss;
    oss << "ANGLE_STEPS " << angle_steps << "\\n";
    oss << "SIN";
    for (uint32_t i = 0; i < angle_steps; ++i) {
        const double rad = kTwoPi * static_cast<double>(i) / static_cast<double>(angle_steps);
        const int32_t s = static_cast<int32_t>(std::llround(std::sin(rad) * 65536.0));
        oss << ' ' << s;
    }
    oss << "\\nCOS";
    for (uint32_t i = 0; i < angle_steps; ++i) {
        const double rad = kTwoPi * static_cast<double>(i) / static_cast<double>(angle_steps);
        const int32_t c = static_cast<int32_t>(std::llround(std::cos(rad) * 65536.0));
        oss << ' ' << c;
    }
    oss << "\\nTEX_SIZE " << tex_size << "\\nTEX" << std::hex << std::uppercase;
    for (uint32_t y = 0; y < tex_size; ++y) {
        for (uint32_t x = 0; x < tex_size; ++x) {
            const uint32_t xk = ((x * 255u) / tex_size) ^ ((y * 255u) / tex_size);
            const bool mortar = (y % 4u == 0u) || (((x + ((y / 4u) & 1u) * 4u) % 8u) == 0u);
            const uint32_t r = mortar ? 0x40u : (0x90u + (xk & 0x5Fu));
            const uint32_t g = mortar ? 0x44u : (0x50u + ((xk >> 1) & 0x4Fu));
            const uint32_t b = mortar ? 0x48u : (0x38u + ((x * 13u + y * 7u) & 0x3Fu));
            const uint32_t rgb = ((r & 0xFFu) << 16) | ((g & 0xFFu) << 8) | (b & 0xFFu);
            oss << ' ' << std::setw(6) << std::setfill('0') << rgb;
        }
    }
    oss << "\\n";
    return oss.str();
}

inline std::optional<LutTables> parse_lut_text(std::string_view text) {
    std::istringstream iss{std::string(text)};
    LutTables lut;
    std::string tok;
    if (!(iss >> tok) || tok != "ANGLE_STEPS" || !(iss >> lut.angle_steps)) return std::nullopt;
    if (!carmack_detail::is_pow2(lut.angle_steps) || lut.angle_steps < 64u || lut.angle_steps > 65536u) return std::nullopt;
    if (!(iss >> tok) || tok != "SIN") return std::nullopt;
    lut.sin_q16.resize(lut.angle_steps);
    for (uint32_t i = 0; i < lut.angle_steps; ++i) {
        if (!(iss >> lut.sin_q16[i])) return std::nullopt;
    }
    if (!(iss >> tok) || tok != "COS") return std::nullopt;
    lut.cos_q16.resize(lut.angle_steps);
    for (uint32_t i = 0; i < lut.angle_steps; ++i) {
        if (!(iss >> lut.cos_q16[i])) return std::nullopt;
    }
    if (!(iss >> tok) || tok != "TEX_SIZE" || !(iss >> lut.tex_size)) return std::nullopt;
    if (!carmack_detail::is_pow2(lut.tex_size) || lut.tex_size < 8u || lut.tex_size > 256u) return std::nullopt;
    if (!(iss >> tok) || tok != "TEX") return std::nullopt;
    const size_t total = static_cast<size_t>(lut.tex_size) * static_cast<size_t>(lut.tex_size);
    lut.texels.resize(total);
    for (size_t i = 0; i < total; ++i) {
        if (!(iss >> std::hex >> lut.texels[i])) return std::nullopt;
    }
    if (iss >> tok) return std::nullopt;
    return lut;
}

inline RayFrame render_fixed_raycast(
    const LutTables& lut,
    const std::vector<uint8_t>& map,
    uint32_t map_w,
    uint32_t map_h,
    int32_t cam_x_q16,
    int32_t cam_y_q16,
    uint32_t cam_angle_idx,
    uint32_t screen_w,
    uint32_t screen_h) {
    RayFrame frame;
    frame.width = screen_w;
    frame.height = screen_h;
    frame.rgb.assign(static_cast<size_t>(screen_w) * static_cast<size_t>(screen_h), 0x182436u);
    if (screen_w == 0 || screen_h == 0 || map_w == 0 || map_h == 0 ||
        map.size() < static_cast<size_t>(map_w) * static_cast<size_t>(map_h) ||
        lut.angle_steps == 0 || lut.tex_size == 0 ||
        lut.sin_q16.size() != lut.angle_steps || lut.cos_q16.size() != lut.angle_steps ||
        lut.texels.size() != static_cast<size_t>(lut.tex_size) * static_cast<size_t>(lut.tex_size)) {
        frame.fnv1a_checksum = carmack_detail::fnv1a_pixels(frame.rgb);
        return frame;
    }
    const uint32_t ang_mask = lut.angle_steps - 1u;
    const uint32_t tex_mask = lut.tex_size - 1u;
    const int64_t fov_steps = static_cast<int64_t>(lut.angle_steps / 6u);
    constexpr int64_t kOneQ16 = 65536LL;
    constexpr int64_t kInfQ16 = 0x3FFFFFFF0000LL;

    for (uint32_t col = 0; col < screen_w; ++col) {
        for (uint32_t y = screen_h / 2u; y < screen_h; ++y) {
            frame.rgb[static_cast<size_t>(y) * screen_w + col] = 0x262626u;
        }
        const int64_t rel = (screen_w > 1u)
            ? ((static_cast<int64_t>(col) * fov_steps) / static_cast<int64_t>(screen_w - 1u)) - (fov_steps / 2)
            : 0;
        const uint32_t ray_ang = static_cast<uint32_t>(static_cast<int64_t>(cam_angle_idx) + rel) & ang_mask;
        const uint32_t rel_ang = static_cast<uint32_t>(rel) & ang_mask;
        const int64_t dir_x = lut.cos_q16[ray_ang];
        const int64_t dir_y = lut.sin_q16[ray_ang];

        int32_t map_x = cam_x_q16 >> 16;
        int32_t map_y = cam_y_q16 >> 16;
        const int64_t frac_x = static_cast<int64_t>(cam_x_q16) - (static_cast<int64_t>(map_x) << 16);
        const int64_t frac_y = static_cast<int64_t>(cam_y_q16) - (static_cast<int64_t>(map_y) << 16);

        const int64_t abs_dx = dir_x < 0 ? -dir_x : dir_x;
        const int64_t abs_dy = dir_y < 0 ? -dir_y : dir_y;
        const int64_t delta_x = (abs_dx == 0) ? kInfQ16 : ((kOneQ16 * kOneQ16) / abs_dx);
        const int64_t delta_y = (abs_dy == 0) ? kInfQ16 : ((kOneQ16 * kOneQ16) / abs_dy);

        int32_t step_x = 0;
        int64_t side_x = kInfQ16;
        if (dir_x < 0) {
            step_x = -1;
            side_x = (frac_x * delta_x) >> 16;
        } else if (dir_x > 0) {
            step_x = 1;
            side_x = ((kOneQ16 - frac_x) * delta_x) >> 16;
        }

        int32_t step_y = 0;
        int64_t side_y = kInfQ16;
        if (dir_y < 0) {
            step_y = -1;
            side_y = (frac_y * delta_y) >> 16;
        } else if (dir_y > 0) {
            step_y = 1;
            side_y = ((kOneQ16 - frac_y) * delta_y) >> 16;
        }

        bool hit = false;
        int side = 0;
        for (uint32_t iter = 0; iter < (map_w + map_h) * 2u; ++iter) {
            if (side_x < side_y) {
                side_x += delta_x;
                map_x += step_x;
                side = 0;
            } else {
                side_y += delta_y;
                map_y += step_y;
                side = 1;
            }
            if (map_x < 0 || map_y < 0 || static_cast<uint32_t>(map_x) >= map_w || static_cast<uint32_t>(map_y) >= map_h) {
                break;
            }
            if (map[static_cast<size_t>(map_y) * map_w + static_cast<size_t>(map_x)] != 0u) {
                hit = true;
                break;
            }
        }
        if (!hit) continue;
        ++frame.hit_columns;

        const int64_t raw_dist = (side == 0) ? (side_x - delta_x) : (side_y - delta_y);
        const int64_t cos_rel = lut.cos_q16[rel_ang];
        int64_t perp_dist = (raw_dist * (cos_rel > 0 ? cos_rel : 1)) >> 16;
        if (perp_dist < 256) perp_dist = 256;

        const int64_t line_h = (static_cast<int64_t>(screen_h) << 16) / perp_dist;
        const int64_t half_screen = static_cast<int64_t>(screen_h / 2u);
        const int64_t draw_start_raw = half_screen - (line_h / 2);
        const int64_t draw_end_raw = half_screen + (line_h / 2);
        const uint32_t draw_start = static_cast<uint32_t>(std::max<int64_t>(0, draw_start_raw));
        const uint32_t draw_end = static_cast<uint32_t>(std::min<int64_t>(static_cast<int64_t>(screen_h), draw_end_raw));

        const int64_t hit_coord = (side == 0)
            ? (static_cast<int64_t>(cam_y_q16) + ((raw_dist * dir_y) >> 16))
            : (static_cast<int64_t>(cam_x_q16) + ((raw_dist * dir_x) >> 16));
        const uint32_t frac_u = static_cast<uint32_t>(hit_coord & 0xFFFFLL);
        const uint32_t tex_x = ((frac_u * lut.tex_size) >> 16) & tex_mask;

        const int64_t span = std::max<int64_t>(1, line_h);
        for (uint32_t y = draw_start; y < draw_end; ++y) {
            const int64_t rel_y = static_cast<int64_t>(y) - draw_start_raw;
            const uint32_t tex_y = static_cast<uint32_t>((rel_y * static_cast<int64_t>(lut.tex_size)) / span) & tex_mask;
            uint32_t color = lut.texels[static_cast<size_t>(tex_y) * lut.tex_size + tex_x];
            if (side == 1) color = (color >> 1) & 0x7F7F7Fu;
            frame.rgb[static_cast<size_t>(y) * screen_w + col] = color;
        }
    }

    frame.fnv1a_checksum = carmack_detail::fnv1a_pixels(frame.rgb);
    return frame;
}
`,
    harness(seed, nonce = String(seed)) {
      const angle = seed === 1 ? 0 : 96;
      const cx = seed === 1 ? '98304' : '163840';
      return `#include <iostream>
#include <unordered_set>
#include <vector>
#include "solution.hpp"
int main() {
    auto txt = serialize_lut_text(256, 16);
    if (txt.empty()) return 1;
    auto lut = parse_lut_text(txt);
    if (!lut || lut->angle_steps != 256 || lut->tex_size != 16) return 2;
    if (lut->sin_q16[0] != 0 || lut->cos_q16[0] != 65536 || lut->sin_q16[64] != 65536) return 3;
    if (parse_lut_text("ANGLE_STEPS 100\\n").has_value()) return 4;
    std::vector<uint8_t> map = {
        1,1,1,1,1,1,
        1,0,0,0,0,1,
        1,0,1,0,0,1,
        1,0,0,0,0,1,
        1,0,0,1,0,1,
        1,1,1,1,1,1
    };
    auto f1 = render_fixed_raycast(*lut, map, 6, 6, ${cx}, 98304, ${angle}, 64, 48);
    auto f2 = render_fixed_raycast(*lut, map, 6, 6, ${cx}, 98304, ${angle}, 64, 48);
    if (f1.hit_columns != 64 || f1.rgb.size() != 64u * 48u) return 5;
    if (f1.fnv1a_checksum == 0 || f1.fnv1a_checksum != f2.fnv1a_checksum) return 6;
    std::unordered_set<uint32_t> palette(f1.rgb.begin(), f1.rgb.end());
    if (palette.size() < 8) return 7; // must render genuine textured wall variance + sky/floor
    auto f_axis = render_fixed_raycast(*lut, map, 6, 6, 98304, 98304, 64, 32, 24);
    if (f_axis.hit_columns != 32) return 8;
    std::cout << "PASS:${nonce}\\n";
    return 0;
}
`;
    },
  },

  {
    id: 'rust-hpack-codec-v1',
    track: 'rust',
    discipline: 'Rust 2021 -D warnings',
    level: 13,
    capstone: true,
    title: 'CAPSTONE: RFC 7541 HTTP/2 HPACK stateful header compressor/decompressor',
    fileName: 'solution.rs',
    prerequisites: ['rust-sql-where-v1'],
    brief: [
      'Degree Capstone Exam — build a zero-`unsafe`, zero-dependency RFC 7541 HTTP/2 HPACK stateful codec compiling cleanly with `rustc --edition=2021 -D warnings`.',
      'Public API:',
      '- `pub fn encode_prefix_int(value: u64, prefix_bits: u8, first_byte_mask: u8, out: &mut Vec<u8>) -> Result<(), String>` (supports `prefix_bits` 1..=8; reject out of range).',
      '- `pub fn decode_prefix_int(buf: &[u8], prefix_bits: u8) -> Result<(u64, usize), String>` (strict overflow & truncation checks).',
      '- `pub struct HpackEncoder` and `pub struct HpackDecoder`:',
      '  - `pub fn new(max_table_size: usize) -> Self`',
      '  - `pub fn set_max_table_size(&mut self, new_max: usize)` (on encoder: emits dynamic table size update `0x20` on next encode; on both: evicts oldest dynamic entries until `current_size <= new_max`).',
      '  - `pub fn dynamic_table_len(&self) -> usize` and `pub fn dynamic_table_size(&self) -> usize` (RFC 7541 §4.1 entry size = `name.len() + value.len() + 32`).',
      '  - `HpackEncoder::encode(&mut self, headers: &[(&str, &str)]) -> Vec<u8>` — uses RFC 7541 static table indices (at least `:authority`(1), `:method GET`(2), `:method POST`(3), `:path /`(4), `:scheme https`(7), `:status 200`(8)) + dynamic table (exact match => indexed `0x80`; name match or new header => literal with incremental indexing `0x40`, inserting into dynamic table).',
      '  - `HpackDecoder::decode(&mut self, block: &[u8]) -> Result<Vec<(String, String)>, String>` — decodes indexed (`0x80`), literal incremental indexing (`0x40`), literal without indexing (`0x00`/`0x10`), and dynamic table size updates (`0x20`, rejecting updates exceeding configured protocol limit); rejects index 0 or out-of-bounds indices.',
    ].join('\n'),
    reference: `use std::collections::VecDeque;

const STATIC_TABLE: &[(&str, &str)] = &[
    (":authority", ""),
    (":method", "GET"),
    (":method", "POST"),
    (":path", "/"),
    (":path", "/index.html"),
    (":scheme", "http"),
    (":scheme", "https"),
    (":status", "200"),
    (":status", "204"),
    (":status", "206"),
    (":status", "304"),
    (":status", "400"),
    (":status", "404"),
    (":status", "500"),
    ("accept-charset", ""),
    ("accept-encoding", "gzip, deflate"),
    ("accept-language", ""),
    ("accept-ranges", ""),
    ("accept", ""),
    ("access-control-allow-origin", ""),
    ("age", ""),
    ("allow", ""),
    ("authorization", ""),
    ("cache-control", ""),
    ("content-disposition", ""),
    ("content-encoding", ""),
    ("content-language", ""),
    ("content-length", ""),
    ("content-location", ""),
    ("content-range", ""),
    ("content-type", ""),
    ("cookie", ""),
    ("date", ""),
    ("etag", ""),
    ("expect", ""),
    ("expires", ""),
    ("from", ""),
    ("host", ""),
    ("if-match", ""),
    ("if-modified-since", ""),
    ("if-none-match", ""),
    ("if-range", ""),
    ("if-unmodified-since", ""),
    ("last-modified", ""),
    ("link", ""),
    ("location", ""),
    ("max-forwards", ""),
    ("proxy-authenticate", ""),
    ("proxy-authorization", ""),
    ("range", ""),
    ("referer", ""),
    ("refresh", ""),
    ("retry-after", ""),
    ("server", ""),
    ("set-cookie", ""),
    ("strict-transport-security", ""),
    ("transfer-encoding", ""),
    ("user-agent", ""),
    ("vary", ""),
    ("via", ""),
    ("www-authenticate", ""),
];

pub fn encode_prefix_int(value: u64, prefix_bits: u8, first_byte_mask: u8, out: &mut Vec<u8>) -> Result<(), String> {
    if prefix_bits == 0 || prefix_bits > 8 {
        return Err("prefix_bits out of range".to_string());
    }
    let max_prefix = if prefix_bits == 8 { 255u64 } else { (1u64 << prefix_bits) - 1 };
    if value < max_prefix {
        out.push(first_byte_mask | (value as u8));
        return Ok(());
    }
    out.push(first_byte_mask | (max_prefix as u8));
    let mut rem = value - max_prefix;
    while rem >= 128 {
        out.push(((rem & 0x7F) as u8) | 0x80);
        rem >>= 7;
    }
    out.push(rem as u8);
    Ok(())
}

pub fn decode_prefix_int(buf: &[u8], prefix_bits: u8) -> Result<(u64, usize), String> {
    if prefix_bits == 0 || prefix_bits > 8 {
        return Err("prefix_bits out of range".to_string());
    }
    if buf.is_empty() {
        return Err("empty buffer for prefix int".to_string());
    }
    let max_prefix = if prefix_bits == 8 { 255u64 } else { (1u64 << prefix_bits) - 1 };
    let first = u64::from(buf[0]) & max_prefix;
    if first < max_prefix {
        return Ok((first, 1));
    }
    let mut val = max_prefix;
    let mut shift = 0u32;
    let mut idx = 1usize;
    loop {
        if idx >= buf.len() {
            return Err("truncated prefix int".to_string());
        }
        let b = buf[idx];
        idx += 1;
        if shift >= 64 {
            return Err("prefix int shift overflow".to_string());
        }
        let add = u64::from(b & 0x7F)
            .checked_shl(shift)
            .ok_or_else(|| "prefix int shift overflow".to_string())?;
        val = val.checked_add(add).ok_or_else(|| "prefix int overflow".to_string())?;
        if (b & 0x80) == 0 {
            return Ok((val, idx));
        }
        shift += 7;
    }
}

struct DynamicTable {
    entries: VecDeque<(String, String)>,
    size: usize,
    max_size: usize,
}

impl DynamicTable {
    fn new(max_size: usize) -> Self {
        Self { entries: VecDeque::new(), size: 0, max_size }
    }

    fn entry_size(name: &str, value: &str) -> usize {
        name.len().saturating_add(value.len()).saturating_add(32)
    }

    fn evict(&mut self) {
        while self.size > self.max_size {
            if let Some((n, v)) = self.entries.pop_back() {
                self.size = self.size.saturating_sub(Self::entry_size(&n, &v));
            } else {
                self.size = 0;
                break;
            }
        }
    }

    fn set_max_size(&mut self, new_max: usize) {
        self.max_size = new_max;
        self.evict();
    }

    fn insert(&mut self, name: String, value: String) {
        let esz = Self::entry_size(&name, &value);
        if esz > self.max_size {
            self.entries.clear();
            self.size = 0;
            return;
        }
        while self.size + esz > self.max_size {
            if let Some((n, v)) = self.entries.pop_back() {
                self.size = self.size.saturating_sub(Self::entry_size(&n, &v));
            } else {
                break;
            }
        }
        self.entries.push_front((name, value));
        self.size += esz;
    }

    fn get_indexed(&self, index: usize) -> Result<(&str, &str), String> {
        if index == 0 {
            return Err("HPACK index 0 is invalid".to_string());
        }
        if index <= STATIC_TABLE.len() {
            let (n, v) = STATIC_TABLE[index - 1];
            return Ok((n, v));
        }
        let dyn_idx = index - STATIC_TABLE.len() - 1;
        self.entries
            .get(dyn_idx)
            .map(|(n, v)| (n.as_str(), v.as_str()))
            .ok_or_else(|| format!("HPACK index out of range: {index}"))
    }

    fn find(&self, name: &str, value: &str) -> (Option<usize>, Option<usize>) {
        let mut name_only = None;
        for (i, &(sn, sv)) in STATIC_TABLE.iter().enumerate() {
            if sn == name {
                if sv == value {
                    return (Some(i + 1), Some(i + 1));
                }
                if name_only.is_none() {
                    name_only = Some(i + 1);
                }
            }
        }
        for (i, (dn, dv)) in self.entries.iter().enumerate() {
            let idx = STATIC_TABLE.len() + 1 + i;
            if dn == name {
                if dv == value {
                    return (Some(idx), Some(idx));
                }
                if name_only.is_none() {
                    name_only = Some(idx);
                }
            }
        }
        (None, name_only)
    }
}

fn encode_string(s: &str, out: &mut Vec<u8>) {
    let bytes = s.as_bytes();
    let _ = encode_prefix_int(bytes.len() as u64, 7, 0x00, out);
    out.extend_from_slice(bytes);
}

fn decode_string(buf: &[u8]) -> Result<(String, usize), String> {
    if buf.is_empty() {
        return Err("empty buffer for string".to_string());
    }
    if (buf[0] & 0x80) != 0 {
        return Err("huffman strings not enabled in raw mode".to_string());
    }
    let (len_u64, consumed) = decode_prefix_int(buf, 7)?;
    let len = usize::try_from(len_u64).map_err(|_| "string length overflow".to_string())?;
    if buf.len().saturating_sub(consumed) < len {
        return Err("truncated string payload".to_string());
    }
    let s = std::str::from_utf8(&buf[consumed..consumed + len])
        .map_err(|_| "invalid utf8 in header string".to_string())?
        .to_string();
    Ok((s, consumed + len))
}

pub struct HpackEncoder {
    table: DynamicTable,
    pending_size_update: Option<usize>,
}

impl HpackEncoder {
    pub fn new(max_table_size: usize) -> Self {
        Self { table: DynamicTable::new(max_table_size), pending_size_update: None }
    }

    pub fn set_max_table_size(&mut self, new_max: usize) {
        self.table.set_max_size(new_max);
        self.pending_size_update = Some(new_max);
    }

    pub fn dynamic_table_len(&self) -> usize {
        self.table.entries.len()
    }

    pub fn dynamic_table_size(&self) -> usize {
        self.table.size
    }

    pub fn encode(&mut self, headers: &[(&str, &str)]) -> Vec<u8> {
        let mut out = Vec::new();
        if let Some(sz) = self.pending_size_update.take() {
            let _ = encode_prefix_int(sz as u64, 5, 0x20, &mut out);
        }
        for &(name, value) in headers {
            let (exact, name_idx) = self.table.find(name, value);
            if let Some(idx) = exact {
                let _ = encode_prefix_int(idx as u64, 7, 0x80, &mut out);
            } else if let Some(nidx) = name_idx {
                let _ = encode_prefix_int(nidx as u64, 6, 0x40, &mut out);
                encode_string(value, &mut out);
                self.table.insert(name.to_string(), value.to_string());
            } else {
                out.push(0x40);
                encode_string(name, &mut out);
                encode_string(value, &mut out);
                self.table.insert(name.to_string(), value.to_string());
            }
        }
        out
    }
}

pub struct HpackDecoder {
    table: DynamicTable,
    protocol_max_size: usize,
}

impl HpackDecoder {
    pub fn new(max_table_size: usize) -> Self {
        Self { table: DynamicTable::new(max_table_size), protocol_max_size: max_table_size }
    }

    pub fn set_max_table_size(&mut self, new_max: usize) {
        self.protocol_max_size = new_max;
        self.table.set_max_size(new_max);
    }

    pub fn dynamic_table_len(&self) -> usize {
        self.table.entries.len()
    }

    pub fn dynamic_table_size(&self) -> usize {
        self.table.size
    }

    pub fn decode(&mut self, block: &[u8]) -> Result<Vec<(String, String)>, String> {
        let mut out = Vec::new();
        let mut pos = 0usize;
        let mut seen_header = false;
        while pos < block.len() {
            let b = block[pos];
            if (b & 0x80) != 0 {
                seen_header = true;
                let (idx, used) = decode_prefix_int(&block[pos..], 7)?;
                pos += used;
                let (n, v) = self.table.get_indexed(usize::try_from(idx).map_err(|_| "idx overflow".to_string())?)?;
                out.push((n.to_string(), v.to_string()));
            } else if (b & 0xC0) == 0x40 {
                seen_header = true;
                let (nidx, used) = decode_prefix_int(&block[pos..], 6)?;
                pos += used;
                let name = if nidx == 0 {
                    let (s, u) = decode_string(&block[pos..])?;
                    pos += u;
                    s
                } else {
                    self.table.get_indexed(usize::try_from(nidx).map_err(|_| "idx overflow".to_string())?)?.0.to_string()
                };
                let (value, u) = decode_string(&block[pos..])?;
                pos += u;
                self.table.insert(name.clone(), value.clone());
                out.push((name, value));
            } else if (b & 0xE0) == 0x20 {
                if seen_header {
                    return Err("dynamic table size update after header".to_string());
                }
                let (sz, used) = decode_prefix_int(&block[pos..], 5)?;
                pos += used;
                let new_sz = usize::try_from(sz).map_err(|_| "size overflow".to_string())?;
                if new_sz > self.protocol_max_size {
                    return Err("size update exceeds protocol limit".to_string());
                }
                self.table.set_max_size(new_sz);
            } else {
                seen_header = true;
                let (nidx, used) = decode_prefix_int(&block[pos..], 4)?;
                pos += used;
                let name = if nidx == 0 {
                    let (s, u) = decode_string(&block[pos..])?;
                    pos += u;
                    s
                } else {
                    self.table.get_indexed(usize::try_from(nidx).map_err(|_| "idx overflow".to_string())?)?.0.to_string()
                };
                let (value, u) = decode_string(&block[pos..])?;
                pos += u;
                out.push((name, value));
            }
        }
        Ok(out)
    }
}
`,
    harness(seed, nonce = String(seed)) {
      const host = seed === 1 ? 'autom8ed.me' : 'godbrain.local';
      return `mod solution;
use solution::{decode_prefix_int, encode_prefix_int, HpackDecoder, HpackEncoder};
fn main() {
    let mut ib = Vec::new();
    encode_prefix_int(1337, 5, 0x20, &mut ib).unwrap();
    let (v, used) = decode_prefix_int(&ib, 5).unwrap();
    assert_eq!((v, used), (1337, ib.len()));
    assert!(decode_prefix_int(&[], 5).is_err());

    let mut enc = HpackEncoder::new(256);
    let mut dec = HpackDecoder::new(256);
    let h1 = [(":method", "GET"), (":scheme", "https"), (":path", "/"), (":authority", "${host}"), ("x-custom", "alpha-1")];
    let b1 = enc.encode(&h1);
    let d1 = dec.decode(&b1).unwrap();
    assert_eq!(d1.len(), h1.len());
    assert_eq!(d1[3], (":authority".into(), "${host}".into()));
    assert_eq!(d1[4], ("x-custom".into(), "alpha-1".into()));

    let b2 = enc.encode(&h1);
    assert!(b2.len() < b1.len(), "Second frame must compress using dynamic table");
    assert_eq!(dec.decode(&b2).unwrap(), d1);
    assert!(enc.dynamic_table_len() > 0 && enc.dynamic_table_size() > 0);
    assert_eq!(dec.dynamic_table_len(), enc.dynamic_table_len());

    dec.set_max_table_size(256);
    enc.set_max_table_size(64);
    let b3 = enc.encode(&[(":status", "200"), ("x-custom", "beta-2")]);
    assert_eq!(dec.decode(&b3).unwrap(), vec![(":status".into(), "200".into()), ("x-custom".into(), "beta-2".into())]);
    assert!(dec.dynamic_table_size() <= 64);
    assert!(dec.decode(&[0x80]).is_err()); // index 0 illegal
    println!("PASS:${nonce}");
}
`;
    },
  },
];
