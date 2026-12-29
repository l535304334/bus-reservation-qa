package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K08 转发前中断：先零写入、后恰一笔（A，10 轮，允许补跑）。 */
final class K08Case {

    private final ScenarioSupport s;

    K08Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K08";
        s.ensureSession();
        s.ensureRelay();
        int target = s.cfg.k08Rounds;
        int planned = s.cfg.k08Rounds;
        int maxRounds = target + s.cfg.maxExtraRounds;
        int roundsRun = 0;
        int valid = 0;
        int invalid = 0;
        int invViol = 0;
        int timeoutRounds = 0;
        int rateLimitedRounds = 0;
        List<Map<String, Object>> violations = new ArrayList<>();
        Set<String> seen = new HashSet<>();
        List<String> allReasons = new ArrayList<>();
        Set<String> reasonSet = new LinkedHashSet<>();

        while (valid < target && roundsRun < maxRounds) {
            roundsRun++;
            ScenarioSupport.RoundRec r = s.newRound(caseId, roundsRun, 1);
            List<String> reasons = new ArrayList<>();
            boolean inv = false;
            boolean roundTimeout = false;
            boolean roundRateLimited = false;
            final long sid = r.seed.scheduleId();
            RaceClient.Outcome initial;
            ApiClient.ApiResponse retry;
            LedgerReader.LedgerData afterInitial = null;
            try {
                s.relay.arm(DropReply.Mode.DROP_BEFORE_FORWARD, sid, 1, caseId, roundsRun, s.tokenRoles);
                RaceClient.RaceResult race = RaceClient.race(
                        List.of(new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.relayBase, s.tokenA, sid))),
                        s.cfg.barrierTimeoutMs, s.cfg.roundTimeoutMs);
                r.race = race;
                initial = race.outcomes().get(0);
                s.addRaceOutcome(r, initial, "relay", true, true, "drop-before-forward");
                if (!"CLIENT_ERROR".equals(initial.outcome())) {
                    if ("TIMEOUT".equals(initial.outcome())) roundTimeout = true;
                    if ("RATE_LIMITED".equals(initial.outcome())) roundRateLimited = true;
                }
                // 重试前确认：转发前中断不得产生任何落库
                try {
                    afterInitial = s.ledger.snapshot(sid);
                } catch (RuntimeException e) {
                    inv = true;
                    reasons.add("after-initial-read-failed:" + s.cfg.redact(e.getMessage()));
                }
                retry = s.api.reserve(s.cfg.relayBase, s.tokenA, sid);
                s.addAttempt(r, "A", "retry", "relay", "POST", "/api/bus-line/reserve", retry, false, false, "retry");
                if (s.isTransient(retry.outcome())) {
                    if ("TIMEOUT".equals(retry.outcome())) roundTimeout = true;
                    if ("RATE_LIMITED".equals(retry.outcome())) roundRateLimited = true;
                }
                if (roundTimeout) timeoutRounds++;
                if (roundRateLimited) rateLimitedRounds++;
                RelayInfo ri = RelayInfo.inspect(s.relay.currentEvents());
                if (!"CLIENT_ERROR".equals(initial.outcome())) reasons.add("initial-not-client-error:" + initial.outcome());
                if (ri.relayError) reasons.add("relayError");
                if (ri.upstreamIdx >= 0) reasons.add("unexpected-upstreamSuccess");
                if (!"dropped-before-forward".equals(ri.dropDetail)) reasons.add("missing-dropped-before-forward");
                if (ri.retryIdx < 0) reasons.add("missing-retry-event");
                if (ri.dropIdx < 0 || ri.retryIdx <= ri.dropIdx) reasons.add("relay-event-order");

                // 零写入不变量
                if (afterInitial != null) {
                    boolean zero = afterInitial.schedule() != null
                            && afterInitial.rows().size() == r.seed.initialExistingRows()
                            && afterInitial.schedule().remaining() == r.seed.initialRemaining();
                    if (!zero) {
                        inv = true;
                        reasons.add("after-initial-not-zero-write:rows=" + afterInitial.rows().size()
                                + ",remaining=" + (afterInitial.schedule() == null ? null : afterInitial.schedule().remaining()));
                    }
                }
                // 重试恰一笔
                if (s.isTransient(retry.outcome())) {
                    // 重试瞬态失败：该轮无效，补跑
                } else if (!retry.success() || retry.reservationId() == null) {
                    inv = true;
                    reasons.add("retry-not-success:" + retry.outcome() + "/" + retry.httpStatus());
                } else if (ri.retryReservationId != null && !ri.retryReservationId.equals(retry.reservationId())) {
                    inv = true;
                    reasons.add("retry-event-id-mismatch:actual=" + retry.reservationId() + ",event=" + ri.retryReservationId);
                }
                r.base.expectedWinnerCount = 1;
                s.finalizeRound(r);
                if (!r.verdict.ok()) inv = true;
                s.addViolations(violations, seen, r.verdict);
                Map<String, Object> extra = new LinkedHashMap<>();
                extra.put("relay", ri.toMap());
                extra.put("expectedWinnerCount", 1);
                extra.put("afterInitialRows", afterInitial == null ? null : afterInitial.rows().size());
                extra.put("afterInitialRemaining", afterInitial == null || afterInitial.schedule() == null ? null : afterInitial.schedule().remaining());
                extra.put("finalReservationId", r.base.rows.size() == 1 ? r.base.rows.get(0).id : null);
                s.addReasonViolations(violations, seen, reasons);
                for (String s1 : reasons) if (reasonSet.add(s1)) allReasons.add(s1);
                boolean roundValid = reasons.isEmpty() && !inv;
                if (roundValid) valid++;
                else invalid++;
                if (inv) invViol++;
                s.emitRound(r, roundValid, reasons, extra);
            } finally {
                s.relay.disarm();
            }
        }

        boolean passed = valid >= target && invViol == 0;
        String summary = (passed ? "" : "未通过：") + valid + "/" + target + " 轮有效；总 " + roundsRun + " 轮（补跑 "
                + Math.max(0, roundsRun - planned) + "）；无效 " + invalid + "；不变量违规 " + invViol;
        s.recordScenario(caseId, passed,
                "单座班次 A 经本地转发器提交 /reserve：转发器在转发上游前中断连接；只读对账确认零写入（0 条有效记录、余座不变）；A 显式重试后恰落 1 条记录、余座 0 且重试返回该 ID。",
                summary, violations, String.join("; ", allReasons),
                Map.of("validRounds", valid, "invalidRounds", invalid, "invariantViolations", invViol,
                        "preRegisteredRounds", planned, "extraRoundsUsed", Math.max(0, roundsRun - planned),
                        "totalRounds", roundsRun, "timeoutRounds", timeoutRounds, "rateLimitedRounds", rateLimitedRounds));
    }
}
