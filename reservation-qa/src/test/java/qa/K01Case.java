package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K01 未认证/伪造令牌预订被拒绝且零写入。 */
final class K01Case {

    private final ScenarioSupport s;

    K01Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K01";
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 1);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        // 无 token（模拟未登录；不携带任何凭证）
        ApiClient.ApiResponse resp = s.api.reserve(s.cfg.apiBase, null, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", resp, false, false, null);
        r.base.expectZeroWrites = true;
        r.base.expectedWinnerCount = 0;
        r.base.expectLoserOutcome = "UNAUTHENTICATED";
        s.finalizeRound(r);
        boolean inv = s.requireOutcome(resp, "UNAUTHENTICATED", "unauth-reserve", reasons);
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectZeroWrites", true, "expectedOutcome", "UNAUTHENTICATED",
                "expectedWinnerCount", 0, "loginRequired", false));
        s.recordScenario(caseId, passed,
                "不带令牌调用 POST /api/bus-line/reserve，期望 401/UNAUTHENTICATED，且只读对账有效记录数与余座不变。",
                passed ? "1 轮 · 1 有效 / 0 无效" : "1 轮 · 0 有效 / 1 无效（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", r.verdict.ok() ? 0 : 1, "expectedOutcome", "UNAUTHENTICATED",
                        "expectedZeroWrites", true));
    }
}
