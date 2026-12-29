package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K05 售罄后重复预订无新增：A 订到，B 售罄，A 再订仍返回原 ID。 */
final class K05Case {

    private final ScenarioSupport s;

    K05Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K05";
        s.ensureSession();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 1);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ApiClient.ApiResponse a1 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", a1, false, false, null);
        ApiClient.ApiResponse b1 = s.api.reserve(s.cfg.apiBase, s.tokenB, r.seed.scheduleId());
        s.addAttempt(r, "B", "reserve", "direct", "POST", "/api/bus-line/reserve", b1, false, false, null);
        ApiClient.ApiResponse a2 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve-again", "direct", "POST", "/api/bus-line/reserve", a2, false, false, null);
        r.base.expectedWinnerCount = 1;
        r.base.expectLoserOutcome = "SOLD_OUT";
        s.finalizeRound(r);
        boolean inv = false;
        inv |= s.requireSuccess(a1, "A-reserve", reasons);
        inv |= s.requireOutcome(b1, "SOLD_OUT", "B-sold-out", reasons);
        inv |= s.requireSuccess(a2, "A-reserve-again", reasons);
        if (a1.success() && a2.success() && (a1.reservationId() == null || !a1.reservationId().equals(a2.reservationId()))) {
            inv = true;
            reasons.add("same-user-id-changed");
        }
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectedWinnerCount", 1, "expectedLoserOutcome", "SOLD_OUT"));
        s.recordScenario(caseId, passed,
                "单座班次：A 预订成功 X → B 再订 400 已售罄 → A 再订仍返回 X；只读对账仅 1 条有效记录、余座 0。",
                passed ? "1 轮 · 1 有效 / 0 无效" : "1 轮 · 0 有效 / 1 无效（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", inv ? 1 : 0, "expectedWinnerCount", 1,
                        "expectedLoserOutcome", "SOLD_OUT"));
    }
}
