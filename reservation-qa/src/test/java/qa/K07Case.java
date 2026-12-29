package qa;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** K07 提交已确认后丢响应 + 重试幂等（A，10 次成功触发，允许补跑）。 */
final class K07Case {

    private final ScenarioSupport s;

    K07Case(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K07";
        s.ensureSession();
        s.ensureRelay();
        int target = s.cfg.k07Triggers;
        int planned = s.cfg.k07Triggers;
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
            LedgerReader.LedgerData afterDrop = null;
            try {
                s.relay.arm(DropReply.Mode.DROP_AFTER_COMMIT, sid, 1, caseId, roundsRun, s.tokenRoles);
                RaceClient.RaceResult race = RaceClient.race(
                        List.of(new RaceClient.Participant("A", "initial", () -> s.api.reserve(s.cfg.relayBase, s.tokenA, sid))),
                        s.cfg.barrierTimeoutMs, s.cfg.roundTimeoutMs);
                r.race = race;
                initial = race.outcomes().get(0);
                s.addRaceOutcome(r, initial, "relay", true, true, "drop-after-commit");
                if (!"CLIENT_ERROR".equals(initial.outcome())) {
                    if ("TIMEOUT".equals(initial.outcome())) roundTimeout = true;
                    if ("RATE_LIMITED".equals(initial.outcome())) roundRateLimited = true;
                }
                // 关键：在重试前用新只读连接读取掉线后的落库状态
                try {
                    afterDrop = s.ledger.snapshot(sid);
                } catch (RuntimeException e) {
                    inv = true;
                    reasons.add("after-drop-read-failed:" + s.cfg.redact(e.getMessage()));
                }
                // 保持布防（dropsRemaining=0）让重试走转发器并记录 retry 事件
                retry = s.api.reserve(s.cfg.relayBase, s.tokenA, sid);
                s.addAttempt(r, "A", "retry", "relay", "POST", "/api/bus-line/reserve", retry, false, false, "retry");
                if (s.isTransient(retry.outcome())) {
                    if ("TIMEOUT".equals(retry.outcome())) roundTimeout = true;
                    if ("RATE_LIMITED".equals(retry.outcome())) roundRateLimited = true;
                }
                if (roundTimeout) timeoutRounds++;
                if (roundRateLimited) rateLimitedRounds++;
                RelayInfo ri = RelayInfo.inspect(s.relay.currentEvents());
                // 注入有效性（环境/注入类失败 → 无效轮次，可补跑）
                if (!"CLIENT_ERROR".equals(initial.outcome())) reasons.add("initial-not-client-error:" + initial.outcome());
                if (ri.relayError) reasons.add("relayError");
                if (ri.upstreamIdx < 0) reasons.add("missing-upstreamSuccess");
                else {
                    if (!ri.commitObserved) reasons.add("commitObserved=false");
                    if (ri.upstreamHttp == null || ri.upstreamHttp != 200) reasons.add("upstreamHttp=" + ri.upstreamHttp);
                    if (ri.upstreamCode == null || ri.upstreamCode != 200) reasons.add("upstreamCode=" + ri.upstreamCode);
                }
                if (!"dropped-after-commit".equals(ri.dropDetail)) reasons.add("missing-dropped-after-commit");
                if (ri.retryIdx < 0) reasons.add("missing-retry-event");
                if (ri.upstreamIdx < 0 || ri.dropIdx <= ri.upstreamIdx || ri.retryIdx <= ri.dropIdx) {
                    reasons.add("relay-event-order");
                }

                // 业务不变量（真实失败 → 计入 invariantViolations）
                Long x = ri.upstreamReservationId;
                if (x == null) {
                    reasons.add("upstream-reservationId-null");
                } else {
                    if (afterDrop != null) {
                        boolean ok = afterDrop.schedule() != null && afterDrop.rows().size() == 1
                                && afterDrop.rows().get(0).id == x && afterDrop.rows().get(0).userId == s.uidA
                                && afterDrop.schedule().remaining() == r.seed.initialRemaining() - 1;
                        if (!ok) {
                            inv = true;
                            reasons.add("after-drop-ledger-mismatch");
                        }
                    }
                    if (s.isTransient(retry.outcome())) {
                        // 重试瞬态失败：该轮无效（无法验证幂等；记录并补跑），不算不变量违规
                    } else if (!retry.success()) {
                        inv = true;
                        reasons.add("retry-not-success:" + retry.outcome() + "/" + retry.httpStatus());
                    } else if (retry.reservationId() == null || !retry.reservationId().equals(x)) {
                        inv = true;
                        reasons.add("retry-id-mismatch:expected=" + x + ",actual=" + retry.reservationId());
                    } else if (ri.retryReservationId != null && !ri.retryReservationId.equals(x)) {
                        inv = true;
                        reasons.add("retry-event-id-mismatch:expected=" + x + ",actual=" + ri.retryReservationId);
                    }
                }
                r.base.expectedWinnerCount = 1;
                s.finalizeRound(r);
                if (!r.verdict.ok()) inv = true;
                s.addViolations(violations, seen, r.verdict);
                Map<String, Object> extra = new LinkedHashMap<>();
                extra.put("relay", ri.toMap());
                extra.put("expectedWinnerCount", 1);
                extra.put("afterDropRows", afterDrop == null ? null : afterDrop.rows().size());
                extra.put("afterDropRemaining", afterDrop == null || afterDrop.schedule() == null ? null : afterDrop.schedule().remaining());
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
        String summary = (passed ? "" : "未通过：") + valid + "/" + target + " 次有效触发；总 " + roundsRun + " 轮（补跑 "
                + Math.max(0, roundsRun - planned) + "）；无效 " + invalid + "；不变量违规 " + invViol;
        s.recordScenario(caseId, passed,
                "单座班次 A 经本地转发器提交 /reserve：上游 200 且只读连接确认落库后转发器 RST 丢响应；A 显式重试（不经隐式重试）必须返回同一 ID，只读对账恰 1 条记录、余座 0。上游未确认/未丢响应/未触发时该轮无效并补跑；业务不变量被破坏则该轮计违规且场景失败。",
                summary, violations, String.join("; ", allReasons),
                Map.of("validTriggers", valid, "invalidTriggers", invalid, "invariantViolations", invViol,
                        "preRegisteredTriggers", planned, "extraRoundsUsed", Math.max(0, roundsRun - planned),
                        "totalRounds", roundsRun, "timeoutRounds", timeoutRounds, "rateLimitedRounds", rateLimitedRounds));
    }
}
