package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K02 同一乘客重复预订仅一笔：三次 /reserve 均返回同一 ID。 */
final class K02Case {

    private final ScenarioSupport s;

    K02Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K02";
        s.ensureSession();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 1);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ApiClient.ApiResponse a1 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", a1, false, false, null);
        ApiClient.ApiResponse a2 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve-again", "direct", "POST", "/api/bus-line/reserve", a2, false, false, null);
        ApiClient.ApiResponse a3 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve-again", "direct", "POST", "/api/bus-line/reserve", a3, false, false, null);
        r.base.expectedWinnerCount = 1;
        s.finalizeRound(r);
        boolean inv = false;
        inv |= s.requireSuccess(a1, "reserve#1", reasons);
        inv |= s.requireSuccess(a2, "reserve#2", reasons);
        inv |= s.requireSuccess(a3, "reserve#3", reasons);
        if (a1.success() && a2.success() && (a1.reservationId() == null || !a1.reservationId().equals(a2.reservationId()))) {
            inv = true;
            reasons.add("same-user-id-changed:1->2");
        }
        if (a1.success() && a3.success() && (a1.reservationId() == null || !a1.reservationId().equals(a3.reservationId()))) {
            inv = true;
            reasons.add("same-user-id-changed:1->3");
        }
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("preRegistered", 1, "targetValid", 1));
        s.recordScenario(caseId, passed,
                "同一用户在单座班次连续 3 次 POST /api/bus-line/reserve：期望全部 200 且返回同一 reservationId，只读对账仅 1 条有效记录、余座 0。",
                passed ? "1 轮 · 3 次提交均返回同一 ID" : "1 轮 · 未通过（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", r.verdict.ok() ? 0 : 1, "submits", 3,
                        "sameReservationId", a1.success() && a2.success() && a3.success()
                                && a1.reservationId() != null && a1.reservationId().equals(a2.reservationId())
                                && a1.reservationId().equals(a3.reservationId())));
    }
}
