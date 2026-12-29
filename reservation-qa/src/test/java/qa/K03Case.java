package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K03 单座 30 轮并发竞争（A、A、B 抢一座，三请求窗口重叠）。 */
final class K03Case {

    private final ScenarioSupport s;

    K03Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K03";
        s.ensureSession();
        int target = s.cfg.k03Rounds;
        int planned = s.cfg.k03Rounds;
        int maxRounds = target + s.cfg.maxExtraRounds;
        int roundsRun = 0;
        int valid = 0;
        int invalid = 0;
        int invViol = 0;
        int nonOverlapRounds = 0;
        int timeoutRounds = 0;
        int rateLimitedRounds = 0;
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        List<String> allReasons = new ArrayList<>();
        Set<String> reasonSet = new LinkedHashSet<>();

        while (valid < target && roundsRun < maxRounds) {
            roundsRun++;
            ScenarioSupport.RoundRec r = s.newRound(caseId, roundsRun, 1);
            if (s.explainScheduleId == null) s.explainScheduleId = r.seed.scheduleId();
            List<String> reasons = new ArrayList<>();
            final long sid = r.seed.scheduleId();
            // 计划 K03：A、A、B 抢一座（A1/A2 为同一乘客的两次并发请求，B 为另一乘客）
            List<RaceClient.Participant> parts = List.of(
                    new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenA, sid)),
                    new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenA, sid)),
                    new RaceClient.Participant("B", "initial", () -> s.api.reserve(s.cfg.apiBase, s.tokenB, sid)));
            RaceClient.RaceResult race = RaceClient.race(parts, s.cfg.barrierTimeoutMs, s.cfg.roundTimeoutMs);
            r.race = race;
            for (RaceClient.Outcome o : race.outcomes()) s.addRaceOutcome(r, o, "direct", false, false, null);
            r.base.expectedWinnerCount = 1;
            r.base.expectLoserOutcome = "SOLD_OUT";
            s.finalizeRound(r);

            int succ = 0;
            int sold = 0;
            int other = 0;
            int aSuccess = 0;
            boolean aWon = false;
            boolean bWon = false;
            boolean aSameId = true;
            boolean roundTimeout = false;
            boolean roundRateLimited = false;
            Long aId = null;
            for (RaceClient.Outcome o : race.outcomes()) {
                String oc = o.outcome();
                if ("SUCCESS".equals(oc)) {
                    succ++;
                    if ("A".equals(o.role())) {
                        aSuccess++;
                        aWon = true;
                        Long rid = o.response() == null ? null : o.response().reservationId();
                        if (aId == null) aId = rid;
                        else if (rid == null || !aId.equals(rid)) aSameId = false;
                    } else {
                        bWon = true;
                    }
                } else if ("SOLD_OUT".equals(oc)) {
                    sold++;
                } else {
                    other++;
                    if ("TIMEOUT".equals(oc)) roundTimeout = true;
                    if ("RATE_LIMITED".equals(oc)) roundRateLimited = true;
                }
            }
            if (roundTimeout) timeoutRounds++;
            if (roundRateLimited) rateLimitedRounds++;
            boolean inv = false;
            if (!race.overlapped()) {
                nonOverlapRounds++;
                reasons.add("no-overlap");
            }
            if (other > 0) {
                // 超时/断连/429/5xx 属无效轮次原因；其余非预期业务结果按不变量违规处理
                String ocOther = null;
                for (RaceClient.Outcome o : race.outcomes()) {
                    if (!"SUCCESS".equals(o.outcome()) && !"SOLD_OUT".equals(o.outcome()) && !s.isTransient(o.outcome())) {
                        ocOther = o.outcome() + "/" + o.httpStatus();
                    }
                }
                if (ocOther != null) {
                    inv = true;
                    reasons.add("unexpected-outcome:" + ocOther);
                } else {
                    reasons.add("transient-outcome:" + other);
                }
            } else {
                // 三请求均正常完成时的唯一获胜者模式：
                // A 赢 → A1、A2 均 200 且同 ID，B 400 已售罄；B 赢 → 仅 B 200，A1、A2 均 400 已售罄
                if (aWon && bWon) {
                    inv = true;
                    reasons.add("both-roles-won");
                } else if (aWon) {
                    if (aSuccess != 2 || !aSameId || sold != 1) {
                        inv = true;
                        reasons.add("A-win-pattern:succA=" + aSuccess + ",sameId=" + aSameId + ",sold=" + sold);
                    }
                } else if (bWon) {
                    if (succ != 1 || sold != 2) {
                        inv = true;
                        reasons.add("B-win-pattern:succ=" + succ + ",sold=" + sold);
                    }
                } else {
                    inv = true;
                    reasons.add("no-winner:sold=" + sold);
                }
            }
            if (!r.verdict.ok()) {
                inv = true;
                s.addViolations(violations, seen, r.verdict);
            }
            if (inv) invViol++;
            s.addReasonViolations(violations, seen, reasons);
            for (String x : reasons) if (reasonSet.add(x)) allReasons.add(x);
            boolean roundValid = reasons.isEmpty() && !inv;
            if (roundValid) valid++;
            else invalid++;
            s.emitRound(r, roundValid, reasons, Map.of("preRegistered", planned, "targetValid", target));
        }

        boolean passed = valid >= target && invViol == 0;
        String summary = (passed ? "" : "未通过：") + valid + "/" + target + " 有效；总 " + roundsRun + " 轮（补跑 "
                + Math.max(0, roundsRun - planned) + "）；无效 " + invalid + "；不变量违规 " + invViol;
        s.recordScenario(caseId, passed,
                "单座班次 30 个有效独立轮次，每轮 A、A、B 三请求并发 /reserve（A1/A2 为同一乘客两次独立请求，三请求窗口重叠）：A 赢则 A1/A2 均 200 且同 ID、B 400 已售罄；B 赢则仅 B 200、A1/A2 均 400 已售罄；只读对账新增恰 1 条有效记录、余座 0；保留全部无效轮次（无重叠/超时/429 补跑，不覆盖失败）。",
                summary, violations, String.join("; ", allReasons),
                Map.of("validRounds", valid, "invalidRounds", invalid, "invariantViolations", invViol,
                        "preRegisteredRounds", planned, "extraRoundsUsed", Math.max(0, roundsRun - planned),
                        "totalRounds", roundsRun, "nonOverlapRounds", nonOverlapRounds,
                        "timeoutRounds", timeoutRounds, "rateLimitedRounds", rateLimitedRounds));
    }
}
