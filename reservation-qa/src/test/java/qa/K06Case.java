package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K06 本人可见自己的 ID，另一人看不到该笔（详情 + 历史）。 */
final class K06Case {

    private final ScenarioSupport s;

    K06Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K06";
        s.ensureSession();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 1);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ApiClient.ApiResponse a1 = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", a1, false, false, null);
        ApiClient.ApiResponse b1 = s.api.reserve(s.cfg.apiBase, s.tokenB, r.seed.scheduleId());
        s.addAttempt(r, "B", "reserve", "direct", "POST", "/api/bus-line/reserve", b1, false, false, null);
        r.base.expectedWinnerCount = 1;
        r.base.expectLoserOutcome = "SOLD_OUT";
        s.observeDetail(r, "A", s.tokenA);
        s.observeDetail(r, "B", s.tokenB);
        s.observeHistory(r, "A", s.tokenA);
        s.observeHistory(r, "B", s.tokenB);
        s.finalizeRound(r);
        boolean inv = false;
        inv |= s.requireSuccess(a1, "A-reserve", reasons);
        inv |= s.requireOutcome(b1, "SOLD_OUT", "B-sold-out", reasons);
        if (a1.success() && a1.reservationId() == null) {
            inv = true;
            reasons.add("A-success-without-id");
        }
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectedWinnerCount", 1, "expectedLoserOutcome", "SOLD_OUT",
                "observations", s.observations(r)));
        s.recordScenario(caseId, passed,
                "单座班次：A 成功预订 X，B 售罄；A/B 各自查询 GET /api/bus-line/{lineId} 与 GET /api/bus-line/reservations：A 详情/历史可见 X 且状态 1、出发时刻不变，B 的详情/历史不得出现 X。",
                passed ? "1 轮 · 1 有效 / 0 无效" : "1 轮 · 0 有效 / 1 无效（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", inv ? 1 : 0, "expectedWinnerCount", 1,
                        "expectedLoserOutcome", "SOLD_OUT", "observations", s.observations(r)));
    }
}
