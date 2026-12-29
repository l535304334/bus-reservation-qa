package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K10 管理员停止班次后：历史保留且状态 0、出发时刻不变、详情不再展示可预订班次。 */
final class K10Case {

    private final ScenarioSupport s;

    K10Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K10";
        s.ensureSession();
        String admin = s.adminToken();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 2);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ApiClient.ApiResponse a1 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", a1, false, false, null);
        ApiClient.ApiResponse b1 = s.api.reserve(s.cfg.apiBase, s.tokenB, r.seed.scheduleId());
        s.addAttempt(r, "B", "reserve", "direct", "POST", "/api/bus-line/reserve", b1, false, false, null);
        ApiClient.ApiResponse retire = s.api.retireSchedule(admin, r.seed.scheduleId());
        s.addAttempt(r, "Admin", "admin-retire", "direct", "DELETE", "/api/admin/bus/schedules/" + r.seed.scheduleId(),
                retire, false, false, null);
        r.base.expectedWinnerCount = 2;
        r.base.expectRetired = true;
        s.observeDetail(r, "A", s.tokenA);
        s.observeDetail(r, "B", s.tokenB);
        s.observeHistory(r, "A", s.tokenA);
        s.observeHistory(r, "B", s.tokenB);
        s.finalizeRound(r);
        boolean inv = false;
        inv |= s.requireSuccess(a1, "A-reserve", reasons);
        inv |= s.requireSuccess(b1, "B-reserve", reasons);
        inv |= s.requireSuccess(retire, "admin-retire", reasons);
        if (a1.success() && b1.success() && a1.reservationId() != null && a1.reservationId().equals(b1.reservationId())) {
            inv = true;
            reasons.add("A/B-same-reservationId");
        }
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectedWinnerCount", 2, "expectRetired", true,
                "retireEndpoint", "DELETE /api/admin/bus/schedules/" + r.seed.scheduleId(),
                "observations", s.observations(r)));
        s.recordScenario(caseId, passed,
                "双座班次：A、B 各成功预订后，管理员调用 DELETE /api/admin/bus/schedules/{id} 停运；A/B 再查详情与历史：历史保留且 status=0、出发时刻不变，详情不再出现该可预订班次，且互不可见对方 ID。",
                passed ? "1 轮 · 1 有效 / 0 无效" : "1 轮 · 0 有效 / 1 无效（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", inv ? 1 : 0, "expectedWinnerCount", 2,
                        "expectRetired", true, "observations", s.observations(r)));
    }
}
