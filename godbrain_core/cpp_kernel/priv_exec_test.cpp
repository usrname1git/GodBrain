#include "priv_exec.h"

#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

void expect(bool cond, const char* msg) {
    if (!cond) {
        std::cerr << "FAIL: " << msg << "\n";
        ++g_failures;
    }
}

}  // namespace

int main() {
    int64_t fake_now = 1700000000;
    std::vector<priv_exec::ExecRequest> seen;
    const std::filesystem::path audit_file =
        std::filesystem::temp_directory_path() / ("priv_exec_test_" + priv_exec::random_hex(6) + ".jsonl");

    priv_exec::Engine engine(
        audit_file.string(),
        [&](const priv_exec::ExecRequest& req) {
            seen.push_back(req);
            priv_exec::RawProcessOutcome r;
            r.ok = true;
            r.exit_code = 0;
            r.stdout_text = std::string(priv_exec::privilege_name(req.privilege)) + ":" + req.command;
            return r;
        },
        [&]() { return fake_now; });

    // 1. User privilege runs directly when reasoning is present; blank reasoning rejected.
    {
        auto bad = engine.execute({{"command", "echo hi"}, {"privilege", "user"}, {"reasoning", "   "}});
        expect(bad.http_status == 400, "blank reasoning must be 400");
        auto ok = engine.execute({{"command", "echo hi"}, {"privilege", "user"}, {"reasoning", "smoke"}});
        expect(ok.http_status == 200 && ok.body.value("executed", false), "user exec should succeed");
        expect(seen.size() == 1, "runner called once for user");
    }

    // 2. Unleased TI stages a 1-shot ticket with exact SHA-256; wrong sha rejected; approve runs once; replay 404s.
    {
        auto staged = engine.execute({
            {"command", "reg query HKLM\\SYSTEM\\CurrentControlSet\\Services\\WpnService"},
            {"privilege", "ti"},
            {"shell", "cmd"},
            {"reasoning", "Inspect TI-owned service key"},
            {"caller", "copilot-cli"}
        });
        expect(staged.http_status == 403, "unleased ti must return 403");
        expect(staged.body.value("status", "") == "approval_required", "unleased ti must stage ticket");
        const std::string tid = staged.body.value("ticket_id", "");
        const std::string sha = staged.body.value("cmd_sha256", "");
        expect(tid.size() == 12 && sha.size() == 64, "ticket id and sha256 shape");

        auto mismatch = engine.approve_or_reject({{"ticket_id", tid}, {"sha256", "0000"}});
        expect(mismatch.http_status == 409, "wrong sha256 must fail 409 without consuming ticket");

        auto approved = engine.approve_or_reject({{"ticket_id", tid}, {"sha256", sha}});
        expect(approved.http_status == 200 && approved.body.value("executed", false), "matching approval executes");
        expect(seen.size() == 2 && seen.back().privilege == priv_exec::Privilege::Ti &&
               seen.back().shell == priv_exec::Shell::Cmd, "approved TI cmd ran");

        auto replay = engine.approve_or_reject({{"ticket_id", tid}, {"sha256", sha}});
        expect(replay.http_status == 404, "ticket must be one-shot (no replay)");
    }

    // 3. Timed + max_runs lease: narrowest lease chosen, max_runs auto-expires, time expiry auto-expires.
    {
        auto g_ti = engine.grant_lease({
            {"privilege", "ti"}, {"minutes", 10}, {"max_runs", 2}, {"reasoning", "BT and service repair"}
        });
        expect(g_ti.http_status == 200, "grant ti lease");
        auto g_adm = engine.grant_lease({
            {"privilege", "admin"}, {"minutes", 5}, {"max_runs", 1}, {"reasoning", "quick admin check"}
        });
        expect(g_adm.http_status == 200, "grant admin lease");

        // Admin request should use admin lease first, leaving TI lease untouched (2 remaining).
        auto r1 = engine.execute({{"command", "sc query bthserv"}, {"privilege", "admin"}, {"reasoning", "check bt"}});
        expect(r1.http_status == 200 && r1.body["lease"]["privilege"] == "admin", "narrowest lease preferred");

        // TI requests consume 2 runs, then 3rd stages a ticket.
        auto r2 = engine.execute({{"command", "sc sdshow bthserv"}, {"privilege", "ti"}, {"reasoning", "ti run 1"}});
        expect(r2.http_status == 200 && r2.body["lease"]["remaining_runs"] == 1, "ti lease decrements to 1");
        auto r3 = engine.execute({{"command", "takeown /F C:\\Temp\\x"}, {"privilege", "ti"}, {"reasoning", "ti run 2"}});
        expect(r3.http_status == 200 && r3.body["lease"]["remaining_runs"] == 0, "ti lease decrements to 0");
        auto r4 = engine.execute({{"command", "icacls C:\\Temp\\x"}, {"privilege", "ti"}, {"reasoning", "ti run 3"}});
        expect(r4.http_status == 403 && r4.body.value("status", "") == "approval_required", "depleted lease must fail closed");

        // Time expiry test + caller filter test.
        auto g_scoped = engine.grant_lease({
            {"privilege", "ti"}, {"minutes", 1}, {"caller", "aai"}, {"reasoning", "aai scoped window"}
        });
        expect(g_scoped.http_status == 200, "grant caller-scoped lease");
        auto wrong_caller = engine.execute({
            {"command", "whoami"}, {"privilege", "ti"}, {"caller", "other"}, {"reasoning", "wrong caller"}
        });
        expect(wrong_caller.http_status == 403, "caller filter must block mismatched caller");
        auto right_caller = engine.execute({
            {"command", "whoami"}, {"privilege", "ti"}, {"caller", "aai"}, {"reasoning", "right caller"}
        });
        expect(right_caller.http_status == 200, "caller filter allows matching caller");
        fake_now += 61;
        auto expired = engine.execute({
            {"command", "whoami"}, {"privilege", "ti"}, {"caller", "aai"}, {"reasoning", "after expiry"}
        });
        expect(expired.http_status == 403, "expired lease must fail closed");
    }

    // 4. Minimal catastrophe denylist blocks footguns even with active TI lease, allows reg/sc/icacls.
    {
        auto g = engine.grant_lease({{"privilege", "ti"}, {"minutes", 5}, {"reasoning", "test denylist"}});
        expect(g.http_status == 200, "grant lease for denylist check");
        for (const char* bad_cmd : {
                 "Format-Volume -DriveLetter C",
                 "Stop-Computer -Force",
                 "reg save HKLM\\SAM C:\\Temp\\sam.hiv",
                 "git push origin main"
             }) {
            auto denied = engine.execute({{"command", bad_cmd}, {"privilege", "ti"}, {"reasoning", "test"}});
            expect(denied.http_status == 403 && denied.body.value("status", "") == "denied",
                   "catastrophe command must be denied even under TI lease");
        }
        auto rev = engine.revoke_lease();
        expect(rev.http_status == 200 && rev.body.value("revoked_count", 0) == 1, "revoke all leases");
    }

    // 5. Verify OEM non-UTF-8 output (e.g. CP850 0xFF NBSP from tasklist) transcodes cleanly for JSON.
    {
        const std::string raw_oem = std::string("Mem Usage: 12") + static_cast<char>(0xFF) + "345 K";
        const std::string clean = priv_exec::normalize_utf8(raw_oem);
        expect(!clean.empty(), "normalize_utf8 returns non-empty string");
        const std::string dumped = priv_exec::json({{"out", clean}}).dump();
        expect(dumped.find("Mem Usage: 12") != std::string::npos, "normalized OEM text serializes to valid JSON");
    }

    // 6. Verify audit log exists and every line parses as JSON.
    {
        std::ifstream in(audit_file);
        std::string line;
        int lines = 0;
        while (std::getline(in, line)) {
            if (line.empty()) continue;
            auto parsed = priv_exec::json::parse(line, nullptr, false);
            expect(!parsed.is_discarded() && parsed.contains("event"), "audit line valid json");
            ++lines;
        }
        expect(lines >= 10, "audit log recorded lifecycle events");
        in.close();
        std::error_code ec;
        std::filesystem::remove(audit_file, ec);
    }

    if (g_failures == 0) {
        std::cout << "PASS: priv_exec_test (all assertions passed)\n";
        return 0;
    }
    std::cerr << "FAILED: " << g_failures << " assertion(s)\n";
    return 1;
}
