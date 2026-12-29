package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K09 新旧入口（/reserve 与 /purchase）交替提交语义一致。 */
final class K09Case {

    private final ScenarioSupport s;

    K09Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K09";
        s.ensureSession();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 2);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        ApiClient.ApiResponse aReserve = s.api.reserve(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "reserve", "direct", "POST", "/api/bus-line/reserve", aReserve, false, false, null);
        ApiClient.ApiResponse bPurchase = s.api.purchase(s.cfg.apiBase, s.tokenB, r.seed.scheduleId());
        s.addAttempt(r, "B", "purchase", "direct", "POST", "/api/bus-line/purchase", bPurchase, false, false, null);
        ApiClient.ApiResponse aPurchase = s.api.purchase(s.cfg.apiBase, s.tokenA, r.seed.scheduleId());
        s.addAttempt(r, "A", "purchase", "direct", "POST", "/api/bus-line/purchase", aPurchase, false, false, null);
        ApiClient.ApiResponse bReserve = s.api.reserve(s.cfg.apiBase, s.tokenB, r.seed.scheduleId());
        s.addAttempt(r, "B", "reserve", "direct", "POST", "/api/bus-line/reserve", bReserve, false, false, null);
        r.base.expectedWinnerCount = 2;
        s.finalizeRound(r);
        boolean inv = false;
        inv |= s.requireSuccess(aReserve, "A-reserve", reasons);
        inv |= s.requireSuccess(bPurchase, "B-purchase", reasons);
        inv |= s.requireSuccess(aPurchase, "A-purchase", reasons);
        inv |= s.requireSuccess(bReserve, "B-reserve", reasons);
        Long aId = aReserve.success() ? aReserve.reservationId() : null;
        Long bId = bPurchase.success() ? bPurchase.reservationId() : null;
        if (aId != null && bId != null && aId.equals(bId)) {
            inv = true;
            reasons.add("A/B-same-reservationId");
        }
        if (aId != null && aPurchase.success() && !aId.equals(aPurchase.reservationId())) {
            inv = true;
            reasons.add("A-reserve/purchase-id-mismatch");
        }
        if (bId != null && bReserve.success() && !bId.equals(bReserve.reservationId())) {
            inv = true;
            reasons.add("B-purchase/reserve-id-mismatch");
        }
        if (!r.verdict.ok()) inv = true;
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectedWinnerCount", 2, "endpoints", List.of("/api/bus-line/reserve", "/api/bus-line/purchase")));
        s.recordScenario(caseId, passed,
                "双座班次交替调用 POST /api/bus-line/reserve 与 /api/bus-line/purchase（A 先 reserve 后 purchase，B 先 purchase 后 reserve）：两入口语义一致、同一用户返回同一 ID、A/B 各占 1 座；只读对账 2 条有效记录、余座 0。",
                passed ? "1 轮 · 4 次提交均一致" : "1 轮 · 未通过（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", inv ? 1 : 0, "expectedWinnerCount", 2,
                        "submits", 4, "aReservationId", aId, "bReservationId", bId));
    }
}
