package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K04 双座三名乘客并发（A 两次、B 一次），全部成功且各得其所。 */
final class K04Case {

    private final ScenarioSupport s;

    K04Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K04";
        s.ensureSession();
        ScenarioSupport.RoundRec r = s.newRound(caseId, 1, 2);
        List<String> reasons = new ArrayList<>();
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        final long sid = r.seed.scheduleId();
        List<RaceClient.Participant> parts = List.of(
                new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenA, sid)),
                new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenA, sid)),
                new RaceClient.Participant("B", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenB, sid)));
        RaceClient.RaceResult race = RaceClient.race(parts, s.cfg.barrierTimeoutMs, s.cfg.roundTimeoutMs);
        r.race = race;
        for (RaceClient.Outcome o : race.outcomes()) s.addRaceOutcome(r, o, "direct", false, false, null);
        r.base.expectedWinnerCount = 2;
        s.finalizeRound(r);
        boolean inv = !r.verdict.ok();
        boolean allSuccess = true;
        for (RaceClient.Outcome o : race.outcomes()) {
            String oc = o.outcome();
            if (!"SUCCESS".equals(oc)) {
                allSuccess = false;
                if (s.isTransient(oc)) reasons.add("transient:" + oc);
                else reasons.add("unexpected-outcome:" + oc + "/" + o.httpStatus());
            }
        }
        if (!race.overlapped()) reasons.add("no-overlap");
        // A 的两次成功必须同一 ID
        Long aId = null;
        for (RaceClient.Outcome o : race.outcomes()) {
            if ("A".equals(o.role()) && "SUCCESS".equals(o.outcome()) && o.response() != null) {
                if (aId == null) aId = o.response().reservationId();
                else if (o.response().reservationId() == null || !aId.equals(o.response().reservationId())) {
                    inv = true;
                    reasons.add("same-user-id-mismatch");
                }
            }
        }
        if (!allSuccess && !reasons.isEmpty()) {
            // 非瞬态异常结果若未被 Oracle 捕获，也视为本轮不成立（不计不变量违规，除非业务规则被违反）
        }
        s.addViolations(violations, seen, r.verdict);
        s.addReasonViolations(violations, seen, reasons);
        boolean passed = race.overlapped() && allSuccess && !inv && reasons.isEmpty() && r.verdict.ok();
        s.emitRound(r, passed, reasons, Map.of("expectedWinnerCount", 2, "concurrentParticipants", 3));
        s.recordScenario(caseId, passed,
                "双座班次并发 3 名乘客（A 两请求、B 一请求）：期望全部成功、A 两次同一 ID、A/B 各占 1 座；只读对账 2 条有效记录（A/B 各一）、余座 0。",
                passed ? "1 轮 · 1 有效 / 0 无效" : "1 轮 · 0 有效 / 1 无效（" + String.join("; ", reasons) + "）",
                violations, String.join("; ", reasons),
                Map.of("validRounds", passed ? 1 : 0, "invalidRounds", passed ? 0 : 1,
                        "invariantViolations", inv ? 1 : 0, "expectedWinnerCount", 2,
                        "requestOverlap", race.overlapped(), "windowOverlapMs", race.barrierWindowMs()));
    }
}
