package qa;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** K11 判定器自检：四类坏快照必须被 Oracle 拒绝并输出对应规则 ID，不改真实表。 */
final class K11SelfCheck {

    private final ScenarioSupport s;

    K11SelfCheck(ScenarioSupport s) {
        this.s = s;
    }

    void run() {
        String caseId = "K11";
        List<Map<String, Object>> cases = new ArrayList<>();
        int rejectedCount = 0;

        Snapshot base = k11Base();
        Oracle.Verdict baseVerdict = Oracle.evaluate(base);

        // 1) 同一乘客同一班次重复有效记录 → R03
        Snapshot bad1 = k11Base();
        bad1.ticketCount = 2;
        bad1.initialRemaining = 2;
        bad1.finalRemaining = 0;
        bad1.rows = new ArrayList<>(List.of(new Snapshot.Row(101, 7001, 9001), new Snapshot.Row(102, 7001, 9001)));
        Map<String, Object> c1 = k11Case("重复有效记录（同一乘客两行）", "R03_SINGLE_RESERVATION_PER_PASSENGER", bad1);
        cases.add(c1);
        if (Boolean.TRUE.equals(c1.get("rejected"))) rejectedCount++;

        // 2) 余座记录错误 → R01（及 R12）
        Snapshot bad2 = k11Base();
        bad2.finalRemaining = 1;
        Map<String, Object> c2 = k11Case("余座记录错误（新增 1 行但余座未减）", "R01_SOLD_SEAT_CONSERVATION", bad2);
        cases.add(c2);
        if (Boolean.TRUE.equals(c2.get("rejected"))) rejectedCount++;

        // 3) 他人可见：B 的详情/历史中出现 A 的 reservationId → R06
        Snapshot bad3 = k11Base();
        bad3.detail.put("B", new Snapshot.DetailObs(true, 200, true, 101L, null));
        List<Snapshot.HistItem> items = new ArrayList<>();
        items.add(new Snapshot.HistItem(101L, 9001L, 1, "08:00:00", "09:00:00", "QA-K11"));
        bad3.history.put("B", new Snapshot.HistoryObs(true, 200, items, null));
        Map<String, Object> c3 = k11Case("跨用户可见（B 看到 A 的 ID）", "R06_CROSS_USER_VISIBILITY", bad3);
        cases.add(c3);
        if (Boolean.TRUE.equals(c3.get("rejected"))) rejectedCount++;

        // 4) 同一乘客成功重试返回不同 ID → R14
        Snapshot bad4 = k11Base();
        bad4.attempts = new ArrayList<>(List.of(
                makeAttempt("A", "reserve", "SUCCESS", 200, 200, 101L, false, false),
                makeAttempt("A", "reserve-again", "SUCCESS", 200, 200, 102L, false, false)));
        Map<String, Object> c4 = k11Case("同一乘客不同成功 ID（重试返回新 ID）", "R14_DUPLICATE_RESERVATION_ID", bad4);
        cases.add(c4);
        if (Boolean.TRUE.equals(c4.get("rejected"))) rejectedCount++;

        // 同时把 5 份合成快照落盘，供审阅者修改一份后用 scripts/check-snapshot.ps1 独立复验判定器。
        writeK11Snapshot("base", base);
        writeK11Snapshot("bad1-duplicate-row", bad1);
        writeK11Snapshot("bad2-remaining", bad2);
        writeK11Snapshot("bad3-cross-user", bad3);
        writeK11Snapshot("bad4-duplicate-id", bad4);

        Map<String, Object> k11 = new LinkedHashMap<>();
        k11.put("baseVerdictOk", baseVerdict.ok());
        k11.put("baseRuleIds", baseVerdict.ruleIds());
        k11.put("snapshotsDir", "k11-snapshots");
        k11.put("note", "判定器为纯函数；四类坏快照由内存构造直接调用 Oracle.evaluate，不写真实表；快照 JSON 另存于 k11-snapshots/，可用 scripts/check-snapshot.ps1 独立复验。");
        k11.put("cases", cases);
        k11.put("casesTotal", 4);
        k11.put("casesRejected", rejectedCount);
        boolean passed = baseVerdict.ok() && rejectedCount == 4;
        s.recordScenario(caseId, passed,
                "合成四类坏快照（重复记录/余座错误/跨用户可见/同一乘客不同成功 ID）直接调用 Oracle.evaluate：期望每类均被拒绝且命中对应规则 ID；合法基线快照必须通过；不访问网络/数据库。",
                "4 个合成坏快照 · 拒绝 " + rejectedCount + "/4；基线判定 " + (baseVerdict.ok() ? "通过" : "被拒"),
                new ArrayList<>(), "",
                new LinkedHashMap<>(Map.of("k11", k11, "syntheticCases", 4, "syntheticRejected", rejectedCount,
                        "invariantViolations", passed ? 0 : 1)));
    }

    /** 把 K11 合成快照落盘为 JSON（只写报告目录，不触碰数据库/网络），供审阅者篡改后复验判定器。 */
    private void writeK11Snapshot(String name, Snapshot snapshot) {
        try {
            Path dir = s.cfg.reportDir.resolve("k11-snapshots");
            Files.createDirectories(dir);
            Files.writeString(dir.resolve(name + ".json"), Json.pretty(snapshot), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new QaFailure("K11_SNAPSHOT_WRITE", e.getMessage(), e);
        }
    }

    static Snapshot.Attempt makeAttempt(String role, String phase, String outcome, int httpStatus,
                                        Integer businessCode, Long reservationId,
                                        boolean allowClientError, boolean expectClientError) {
        Snapshot.Attempt a = new Snapshot.Attempt();
        a.role = role;
        a.phase = phase;
        a.outcome = outcome;
        a.httpStatus = httpStatus;
        a.businessCode = businessCode;
        a.reservationId = reservationId;
        a.allowClientError = allowClientError;
        a.expectClientError = expectClientError;
        return a;
    }

    static Snapshot k11Base() {
        Snapshot s = new Snapshot();
        s.caseId = "K11";
        s.round = 1;
        s.lineId = 9001L;
        s.scheduleId = 9001L;
        s.lineName = "QA-K11";
        s.departTime = "08:00:00";
        s.arriveTime = "09:00:00";
        s.ledgerReadOk = true;
        s.scheduleFound = true;
        s.attemptsPresent = true;
        s.ticketCount = 1;
        s.initialRemaining = 1;
        s.initialExistingRows = 0;
        s.finalRemaining = 0;
        s.scheduleStatus = 1;
        s.lineStatus = 1;
        s.rows = new ArrayList<>(List.of(new Snapshot.Row(101, 7001, 9001)));
        s.userLabels = new LinkedHashMap<>();
        s.userLabels.put(7001L, "A");
        s.attempts = new ArrayList<>(List.of(makeAttempt("A", "reserve", "SUCCESS", 200, 200, 101L, false, false)));
        s.expectedWinnerCount = 1;
        s.enforceAttemptOutcome = true;
        return s;
    }

    private Map<String, Object> k11Case(String name, String expectedRule, Snapshot bad) {
        Oracle.Verdict v = Oracle.evaluate(bad);
        List<String> ids = v.ruleIds();
        boolean rejected = !v.ok() && ids.contains(expectedRule);
        StringBuilder msg = new StringBuilder();
        for (Oracle.Violation x : v.violations()) {
            if (msg.length() > 0) msg.append(" | ");
            msg.append(x.ruleId()).append(": ").append(x.message());
        }
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("name", name);
        m.put("expectedRule", expectedRule);
        m.put("actualRules", String.join(",", ids));
        m.put("rejected", rejected);
        m.put("message", s.cfg.redact(msg.toString()));
        return m;
    }
}
