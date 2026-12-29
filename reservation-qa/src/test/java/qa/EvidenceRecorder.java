package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;

/**
 * 报告证据拼装：把一轮的尝试、只读对账、判定结果组织为 attempts.jsonl / ledger.csv / rounds/*.json
 * 所需字段，并负责场景级汇总记录与违例去重。字段名与结构保持与拆分前完全一致。
 */
final class EvidenceRecorder {

    private final ScenarioSupport s;

    EvidenceRecorder(ScenarioSupport s) {
        this.s = s;
    }

    void addViolations(List<Map<String, Object>> out, Set<String> seen, Oracle.Verdict v) {
        if (v == null) return;
        for (Oracle.Violation x : v.violations()) {
            String key = x.ruleId() + "|" + x.message();
            if (seen.add(key)) {
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("ruleId", x.ruleId());
                m.put("message", s.cfg.redact(x.message()));
                out.add(m);
            }
        }
    }

    void addReasonViolations(List<Map<String, Object>> out, Set<String> seen, List<String> reasons) {
        if (reasons == null || reasons.isEmpty()) return;
        for (String reason : reasons) {
            String key = "ROUND_INVALID|" + reason;
            if (seen.add(key)) {
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("ruleId", "ROUND_INVALID");
                m.put("message", reason);
                out.add(m);
            }
        }
    }

    void emitRound(ScenarioSupport.RoundRec r, boolean roundValid, List<String> reasons, Map<String, Object> extra) {
        for (Map<String, Object> m : r.aMaps) m.put("roundValid", roundValid);
        for (Map<String, Object> m : r.aMaps) s.report.appendAttempt(m);
        s.report.appendLedgerRow(buildLedgerRow(r, roundValid, reasons));
        s.report.recordRound(r.caseId, buildRoundMap(r, roundValid, reasons, extra));
    }

    private static String eventSummary(ScenarioSupport.RoundRec r) {
        List<String> parts = new ArrayList<>();
        for (Snapshot.Attempt a : r.sAttempts) {
            parts.add(a.role + "/" + a.phase + ":" + a.outcome);
        }
        return String.join(",", parts);
    }

    private Map<String, Object> buildLedgerRow(ScenarioSupport.RoundRec r, boolean roundValid, List<String> reasons) {
        Snapshot snapshot = r.base;
        int initialExisting = snapshot.initialExistingRows == null ? 0 : snapshot.initialExistingRows;
        int newRows = Math.max(0, snapshot.rows.size() - initialExisting);
        int initRem = snapshot.initialRemaining == null ? 0 : snapshot.initialRemaining;
        int expectedFinal = initRem - newRows;
        boolean conservationOk = snapshot.finalRemaining != null && snapshot.finalRemaining == expectedFinal;
        TreeMap<String, String> win = new TreeMap<>();
        for (Snapshot.Row row : snapshot.rows) {
            String role = snapshot.userLabels.getOrDefault(row.userId, "other");
            win.put(role, role + ":" + row.id);
        }
        int success = 0;
        int http400 = 0;
        int http401 = 0;
        int clientErrors = 0;
        int timeouts = 0;
        int rateLimited = 0;
        for (Snapshot.Attempt a : snapshot.attempts) {
            boolean admin = "Admin".equals(a.role);
            if ("SUCCESS".equals(a.outcome) && !admin) success++;
            if (a.httpStatus == 400) http400++;
            if (a.httpStatus == 401) http401++;
            if ("CLIENT_ERROR".equals(a.outcome)) clientErrors++;
            if ("TIMEOUT".equals(a.outcome)) {
                clientErrors++;
                timeouts++;
            }
            if ("RATE_LIMITED".equals(a.outcome)) rateLimited++;
        }
        long firstSent = Long.MAX_VALUE;
        long lastDone = 0L;
        for (Map<String, Object> am : r.aMaps) {
            long sent = am.get("sentMonoMs") instanceof Number n ? n.longValue() : 0L;
            long done = am.get("doneMonoMs") instanceof Number n ? n.longValue() : 0L;
            if (sent > 0) firstSent = Math.min(firstSent, sent);
            lastDone = Math.max(lastDone, done);
        }
        long windowMs = r.race != null ? r.race.barrierWindowMs() : 0L;
        boolean overlap = r.race != null && r.race.overlapped();

        Map<String, Object> row = new LinkedHashMap<>();
        row.put("runId", s.cfg.runId);
        row.put("caseId", r.caseId);
        row.put("round", r.round);
        row.put("scheduleId", r.seed.scheduleId());
        row.put("lineId", r.seed.lineId());
        row.put("initialRemaining", snapshot.initialRemaining);
        row.put("initialTicketCount", snapshot.ticketCount);
        row.put("initialExistingRows", snapshot.initialExistingRows);
        row.put("newRows", newRows);
        row.put("finalRemaining", snapshot.finalRemaining);
        row.put("expectedFinalRemaining", expectedFinal);
        row.put("conservationOk", conservationOk);
        row.put("distinctWinners", win.size());
        row.put("winnerReservationIds", String.join(";", win.values()));
        row.put("successResponses", success);
        row.put("http400", http400);
        row.put("http401", http401);
        row.put("clientErrors", clientErrors);
        row.put("timeouts", timeouts);
        row.put("rateLimited", rateLimited);
        row.put("requestOverlap", overlap);
        row.put("windowOverlapMs", windowMs);
        row.put("firstSentMonoMs", firstSent == Long.MAX_VALUE ? null : firstSent);
        row.put("lastDoneMonoMs", lastDone == 0 ? null : lastDone);
        row.put("dbReadOk", snapshot.ledgerReadOk);
        row.put("verdictOk", r.verdict != null && r.verdict.ok());
        row.put("violationRuleIds", r.verdict == null ? "" : String.join(",", r.verdict.ruleIds()));
        row.put("roundFile", "rounds/" + r.caseId + ".json");
        row.put("attemptEvents", eventSummary(r));
        row.put("notes", String.join("; ", new LinkedHashSet<>(reasons)));
        return row;
    }

    private Map<String, Object> buildRoundMap(ScenarioSupport.RoundRec r, boolean roundValid, List<String> reasons, Map<String, Object> extra) {
        Map<String, Object> rm = new LinkedHashMap<>();
        rm.put("caseId", r.caseId);
        rm.put("round", r.round);
        rm.put("scheduleId", r.seed.scheduleId());
        rm.put("lineId", r.seed.lineId());
        rm.put("lineName", r.seed.lineName());
        rm.put("departTime", r.seed.departTime());
        rm.put("arriveTime", r.seed.arriveTime());
        rm.put("ticketCount", r.base.ticketCount);
        rm.put("initialRemaining", r.base.initialRemaining);
        rm.put("initialExistingRows", r.base.initialExistingRows);
        rm.put("finalRemaining", r.base.finalRemaining);
        rm.put("scheduleStatus", r.base.scheduleStatus);
        rm.put("lineStatus", r.base.lineStatus);

        List<Map<String, Object>> rows = new ArrayList<>();
        for (Snapshot.Row row : r.base.rows) {
            Map<String, Object> x = new LinkedHashMap<>();
            x.put("reservationId", row.id);
            x.put("owner", r.base.userLabels.getOrDefault(row.userId, "other"));
            x.put("scheduleId", row.scheduleId);
            rows.add(x);
        }
        rm.put("rows", rows);

        List<Map<String, Object>> atts = new ArrayList<>();
        for (Map<String, Object> am : r.aMaps) {
            Map<String, Object> x = new LinkedHashMap<>();
            x.put("attempt", am.get("attempt"));
            x.put("role", am.get("role"));
            x.put("phase", am.get("phase"));
            x.put("via", am.get("via"));
            x.put("outcome", am.get("outcome"));
            x.put("httpStatus", am.get("httpStatus"));
            x.put("businessCode", am.get("businessCode"));
            x.put("reservationId", am.get("reservationId"));
            if (am.get("relayEvent") != null) x.put("relayEvent", am.get("relayEvent"));
            atts.add(x);
        }
        rm.put("attempts", atts);
        rm.put("verdict", r.verdict == null ? null : r.verdict.toMap());
        rm.put("roundValid", roundValid);
        rm.put("invalidReasons", new ArrayList<>(reasons));
        if (r.race != null) {
            Map<String, Object> race = new LinkedHashMap<>();
            race.put("overlapped", r.race.overlapped());
            race.put("windowOverlapMs", r.race.barrierWindowMs());
            race.put("barrierTimedOut", r.race.barrierTimedOut());
            race.put("roundTimedOut", r.race.roundTimedOut());
            race.put("durationMs", r.race.durationMs());
            rm.put("race", race);
        }
        if (extra != null) rm.putAll(extra);
        return rm;
    }

    void recordScenario(String caseId, boolean passed, String description, String roundsSummary,
                        List<Map<String, Object>> violations, String notes, Map<String, Object> extra) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("caseId", caseId);
        m.put("title", ReportWriter.CASE_TITLES.getOrDefault(caseId, ""));
        m.put("passed", passed);
        m.put("description", description);
        m.put("roundsSummary", roundsSummary);
        List<String> ruleIds = new ArrayList<>();
        for (Map<String, Object> v : violations) {
            String rid = String.valueOf(v.get("ruleId"));
            if (!ruleIds.contains(rid)) ruleIds.add(rid);
        }
        m.put("violationRules", String.join(",", ruleIds));
        m.put("violations", violations);
        m.put("notes", notes == null ? "" : notes);
        if (extra != null) m.putAll(extra);
        s.report.recordScenario(caseId, m);
        if (!passed) {
            throw new QaFailure("SCENARIO_FAILED", caseId + " 未通过: " + roundsSummary
                    + (ruleIds.isEmpty() ? "" : " 规则=" + String.join(",", ruleIds)));
        }
    }

    Map<String, Object> observations(ScenarioSupport.RoundRec r) {
        Map<String, Object> obs = new LinkedHashMap<>();
        Map<String, Object> detail = new LinkedHashMap<>();
        for (Map.Entry<String, Snapshot.DetailObs> e : r.base.detail.entrySet()) {
            Snapshot.DetailObs d = e.getValue();
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("httpStatus", d.httpStatus);
            m.put("scheduleListed", d.scheduleListed);
            m.put("reportedReservationId", d.reportedReservationId);
            if (d.error != null) m.put("error", d.error);
            detail.put(e.getKey(), m);
        }
        obs.put("detail", detail);
        Map<String, Object> history = new LinkedHashMap<>();
        for (Map.Entry<String, Snapshot.HistoryObs> e : r.base.history.entrySet()) {
            Snapshot.HistoryObs h = e.getValue();
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("httpStatus", h.httpStatus);
            List<Map<String, Object>> items = new ArrayList<>();
            for (Snapshot.HistItem it : h.items) {
                if (it.scheduleId != null && it.scheduleId == r.seed.scheduleId()) {
                    Map<String, Object> im = new LinkedHashMap<>();
                    im.put("reservationId", it.reservationId);
                    im.put("status", it.status);
                    im.put("departTime", it.departTime);
                    im.put("arriveTime", it.arriveTime);
                    im.put("lineName", it.lineName);
                    items.add(im);
                }
            }
            m.put("matchingScheduleItems", items);
            if (h.error != null) m.put("error", h.error);
            history.put(e.getKey(), m);
        }
        obs.put("history", history);
        return obs;
    }
}
