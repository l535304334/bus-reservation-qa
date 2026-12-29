package qa;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;

/**
 * 证据与报告写入器：attempts.jsonl / ledger.csv / relay-events.jsonl / rounds/*.json /
 * report.json / report.html。按 runId 隔离；写入前做凭据脱敏自检；证据为空直接失败。
 *
 * 协作类（P3-06 拆分）：
 * - {@link LatencyCalculator} 延时统计（最近秩）；
 * - {@link Redactor} 写入前脱敏与收尾凭据扫描；
 * - {@link HtmlRenderer} report.html 渲染。
 */
public final class ReportWriter {

    public static final Map<String, String> CASE_TITLES = new LinkedHashMap<>();

    static {
        CASE_TITLES.put("K01", "未认证预订被拒绝且零写入");
        CASE_TITLES.put("K02", "同一乘客重复预订仅一笔");
        CASE_TITLES.put("K03", "单座 30 轮并发竞争");
        CASE_TITLES.put("K04", "双座三名乘客并发");
        CASE_TITLES.put("K05", "售罄后重复预订无新增");
        CASE_TITLES.put("K06", "本人可见 ID、他人不可见");
        CASE_TITLES.put("K07", "提交已确认后丢响应与重试幂等");
        CASE_TITLES.put("K08", "转发前中断：先零写入、后恰一笔");
        CASE_TITLES.put("K09", "新旧入口交替提交语义一致");
        CASE_TITLES.put("K10", "停止班次后历史状态与可见性");
        CASE_TITLES.put("K11", "判定器自检（四类坏快照）");
        CASE_TITLES.put("K12", "负向自检：失败/阻塞不得计为售罄或成功");
    }

    private static final String[] ATTEMPT_FIELDS = {
            "runId", "caseId", "round", "attempt", "role", "phase", "via", "method", "path",
            "scheduleId", "lineId", "sentMonoMs", "doneMonoMs", "durationMs", "clientError", "timeout",
            "httpStatus", "businessCode", "businessMessage", "remaining", "reservationId",
            "errorClass", "errorMessage", "outcome", "allowClientError", "roundValid", "relayEvent"
    };
    private static final String[] LEDGER_COLUMNS = {
            "runId", "caseId", "round", "scheduleId", "lineId", "initialRemaining", "initialTicketCount",
            "initialExistingRows", "newRows", "finalRemaining", "expectedFinalRemaining", "conservationOk",
            "distinctWinners", "winnerReservationIds", "successResponses", "http400", "http401",
            "clientErrors", "timeouts", "rateLimited", "requestOverlap", "windowOverlapMs",
            "firstSentMonoMs", "lastDoneMonoMs", "dbReadOk", "verdictOk", "violationRuleIds",
            "roundFile", "attemptEvents", "notes"
    };

    private final QaConfig cfg;
    private final Path reportDir;
    private final Path roundsDir;
    private final List<Map<String, Object>> attempts = new ArrayList<>();
    private final List<Map<String, Object>> ledgerRows = new ArrayList<>();
    private final List<Map<String, Object>> relayEvents = new ArrayList<>();
    private final Map<String, Map<String, Object>> scenarios = new LinkedHashMap<>();
    private final Map<String, List<Object>> rounds = new LinkedHashMap<>();
    private final Object lock = new Object();

    public ReportWriter(QaConfig cfg) {
        this(cfg, cfg.reportDir);
    }

    /**
     * 允许 K12 负向自测等探针在 cfg.reportDir 下使用唯一子目录，避免同一 RunId 重复运行
     * full/selftest 时因"报告目录非空"而被误判为未拒绝。
     */
    public ReportWriter(QaConfig cfg, Path reportDirOverride) {
        this.cfg = cfg;
        this.reportDir = reportDirOverride;
        this.roundsDir = reportDir.resolve("rounds");
        try {
            if (Files.exists(reportDir)) {
                try (Stream<Path> s = Files.list(reportDir)) {
                    if (s.findAny().isPresent()) {
                        throw new QaFailure("REPORT_DIR_EXISTS", "报告目录非空，拒绝覆盖旧运行: " + reportDir);
                    }
                }
            }
            Files.createDirectories(roundsDir);
            Files.writeString(reportDir.resolve("attempts.jsonl"), "", StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING);
            Files.writeString(reportDir.resolve("relay-events.jsonl"), "", StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING);
            Files.writeString(reportDir.resolve("ledger.csv"), String.join(",", LEDGER_COLUMNS) + "\n", StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.TRUNCATE_EXISTING);
        } catch (IOException e) {
            throw new QaFailure("REPORT_INIT", "初始化报告目录失败: " + e.getMessage(), e);
        }
    }

    public Path reportDir() {
        return reportDir;
    }

    public Path roundsDir() {
        return roundsDir;
    }

    public boolean hasScenario(String caseId) {
        synchronized (lock) {
            return scenarios.containsKey(caseId);
        }
    }

    /** 返回已记录场景摘要的副本（供 Karate feature 做场景级断言；内容与 report.json 中该场景一致）。 */
    public Map<String, Object> getScenario(String caseId) {
        synchronized (lock) {
            Map<String, Object> s = scenarios.get(caseId);
            return s == null ? null : new LinkedHashMap<>(s);
        }
    }

    public void appendAttempt(Map<String, Object> attempt) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("runId", cfg.runId);
        for (String f : ATTEMPT_FIELDS) {
            if (attempt.containsKey(f)) m.put(f, attempt.get(f));
        }
        for (Map.Entry<String, Object> e : attempt.entrySet()) {
            m.putIfAbsent(e.getKey(), e.getValue());
        }
        validateLabels(m);
        Redactor.sanitize(cfg, m);
        synchronized (lock) {
            attempts.add(m);
            appendLine(reportDir.resolve("attempts.jsonl"), Json.write(m));
        }
    }

    public void appendLedgerRow(Map<String, Object> row) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("runId", cfg.runId);
        for (String c : LEDGER_COLUMNS) {
            m.put(c, row.get(c));
        }
        Redactor.sanitize(cfg, m);
        synchronized (lock) {
            ledgerRows.add(m);
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < LEDGER_COLUMNS.length; i++) {
                if (i > 0) sb.append(',');
                sb.append(csv(m.get(LEDGER_COLUMNS[i])));
            }
            sb.append('\n');
            appendLine(reportDir.resolve("ledger.csv"), sb.toString());
        }
    }

    public void appendRelayEvent(Map<String, Object> event) {
        Map<String, Object> m = new LinkedHashMap<>(event);
        m.putIfAbsent("runId", cfg.runId);
        Redactor.sanitize(cfg, m);
        synchronized (lock) {
            relayEvents.add(m);
            appendLine(reportDir.resolve("relay-events.jsonl"), Json.write(m));
        }
    }

    public void recordRound(String caseId, Map<String, Object> roundMap) {
        Map<String, Object> m = new LinkedHashMap<>(roundMap);
        validateLabels(m);
        Redactor.sanitize(cfg, m);
        synchronized (lock) {
            List<Object> list = rounds.computeIfAbsent(caseId, k -> new ArrayList<>());
            list.add(m);
            try {
                Files.writeString(roundsDir.resolve(caseId + ".json"), Json.pretty(list), StandardCharsets.UTF_8);
            } catch (IOException e) {
                throw new QaFailure("REPORT_WRITE", "写入轮次文件失败: " + e.getMessage(), e);
            }
        }
    }

    public void recordScenario(String caseId, Map<String, Object> summary) {
        Map<String, Object> m = new LinkedHashMap<>(summary);
        validateLabels(m);
        Redactor.sanitize(cfg, m);
        synchronized (lock) {
            scenarios.put(caseId, m);
        }
    }

    /** 收尾：计算延时/汇总、写 report.json 与 report.html、做脱敏自检与证据非空校验。 */
    public Map<String, Object> finish(Map<String, Object> extras) {
        List<Map<String, Object>> attemptsCopy;
        List<Map<String, Object>> ledgerCopy;
        List<Map<String, Object>> relayCopy;
        List<Map<String, Object>> scenarioList;
        synchronized (lock) {
            attemptsCopy = new ArrayList<>(attempts);
            ledgerCopy = new ArrayList<>(ledgerRows);
            relayCopy = new ArrayList<>(relayEvents);
            scenarioList = new ArrayList<>(scenarios.values());
        }
        Map<String, Object> latency = LatencyCalculator.compute(attemptsCopy);
        Map<String, Object> summary = computeSummary(scenarioList, attemptsCopy, ledgerCopy, relayCopy);
        if (extras != null) summary.putAll(extras);

        Map<String, Object> report = new LinkedHashMap<>();
        report.put("runId", cfg.runId);
        report.put("suite", cfg.suite);
        report.put("generatedAt", OffsetDateTime.now(ZoneOffset.ofHours(8)).format(DateTimeFormatter.ISO_OFFSET_DATE_TIME));
        Map<String, Object> rc = new LinkedHashMap<>();
        rc.put("apiBase", cfg.apiBase);
        rc.put("relayBase", cfg.relayBase);
        rc.put("fixtureDb", cfg.fixtureDb.host() + ":" + cfg.fixtureDb.port() + "/" + cfg.fixtureDb.name());
        rc.put("readonlyDb", cfg.roDb.host() + ":" + cfg.roDb.port() + "/" + cfg.roDb.name());
        rc.put("barrierTimeoutMs", cfg.barrierTimeoutMs);
        rc.put("requestTimeoutMs", cfg.requestTimeoutMs);
        rc.put("roundTimeoutMs", cfg.roundTimeoutMs);
        rc.put("k03Rounds", cfg.k03Rounds);
        rc.put("k07Triggers", cfg.k07Triggers);
        rc.put("maxExtraRounds", cfg.maxExtraRounds);
        rc.put("javaVersion", System.getProperty("java.version"));
        rc.put("os", System.getProperty("os.name") + " " + System.getProperty("os.version"));
        report.put("config", rc);
        report.put("summary", summary);
        report.put("oracleRules", Oracle.rules());
        report.put("latency", latency);
        report.put("scenarios", scenarioList);
        report.put("attempts", attemptsCopy);
        report.put("ledgerRows", ledgerCopy);
        report.put("relayEvents", relayCopy);
        report.put("evidenceFiles", evidenceFiles());

        // 先写 JSON/HTML（含脱敏扫描占位），再对包括终稿 report.json/report.html 在内的全目录执行扫描，最后回写实际扫描结果
        report.put("redactionScan", Map.of("ok", true, "filesScanned", 0, "patterns", List.of(), "findings", List.of()));
        summary.put("redactionOk", true);
        try {
            Files.writeString(reportDir.resolve("report.json"), Json.pretty(report), StandardCharsets.UTF_8);
            Files.writeString(reportDir.resolve("report.html"), HtmlRenderer.render(cfg, report), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new QaFailure("REPORT_WRITE", "写入报告失败: " + e.getMessage(), e);
        }
        Map<String, Object> scan = Redactor.scanRedaction(reportDir, cfg);
        report.put("redactionScan", scan);
        summary.put("redactionOk", scan.get("ok"));
        report.put("evidenceFiles", evidenceFiles());
        try {
            Files.writeString(reportDir.resolve("report.json"), Json.pretty(report), StandardCharsets.UTF_8);
            Files.writeString(reportDir.resolve("report.html"), HtmlRenderer.render(cfg, report), StandardCharsets.UTF_8);
        } catch (IOException e) {
            throw new QaFailure("REPORT_WRITE", "写入报告失败: " + e.getMessage(), e);
        }

        // 证据非空校验
        List<String> empty = new ArrayList<>();
        if (scenarioList.isEmpty()) empty.add("scenarios");
        if (!"selftest".equals(cfg.suite)) {
            if (attemptsCopy.isEmpty()) empty.add("attempts.jsonl");
            if (ledgerCopy.isEmpty()) empty.add("ledger.csv");
        }
        if (!empty.isEmpty()) {
            throw new MissingEvidenceException("证据文件为空: " + empty);
        }
        @SuppressWarnings("unchecked")
        boolean redactionOk = Boolean.TRUE.equals(scan.get("ok"));
        if (!redactionOk) {
            throw new QaFailure("REDACTION_FAILED", "报告/日志脱敏自检发现疑似凭据: " + scan.get("findings"));
        }
        return summary;
    }

    // ---------------- 角色/归属标签非空校验（K12 负向入口复用） ----------------

    /**
     * 证据中的角色/归属标签不得为空串：role/owner/label 字段、userLabels 的键与值。
     * 空标签既不能参与分角色对账，也不能作为可读证据；命中时抛 K12_EMPTY_LABEL。
     * K11 合成快照（k11.cases）不写真实表且不含归属标签字段，跳过。
     */
    private static void validateLabels(Object node) {
        if (node instanceof Map<?, ?> map) {
            for (Map.Entry<?, ?> e : map.entrySet()) {
                String k = String.valueOf(e.getKey());
                if ("k11".equals(k) || "cases".equals(k)) continue;
                Object v = e.getValue();
                if (("role".equals(k) || "owner".equals(k) || "label".equals(k)) && (v instanceof String s) && s.isBlank()) {
                    throw new BlankLabelException("角色/归属标签为空: " + k);
                }
                if ("userLabels".equals(k)) {
                    if (v == null) continue;
                    if (!(v instanceof Map<?, ?> ul)) throw new BlankLabelException("userLabels 结构非法");
                    for (Map.Entry<?, ?> ue : ul.entrySet()) {
                        if (ue.getKey() == null || String.valueOf(ue.getKey()).isBlank()
                                || !(ue.getValue() instanceof String sv) || sv.isBlank()) {
                            throw new BlankLabelException("userLabels 存在空标签键/值");
                        }
                    }
                }
                validateLabels(v);
            }
        } else if (node instanceof List<?> list) {
            for (Object o : list) validateLabels(o);
        }
    }

    private List<String> evidenceFiles() {
        List<String> files = new ArrayList<>();
        for (String name : new String[]{"report.json", "report.html", "attempts.jsonl", "ledger.csv", "relay-events.jsonl", "ledger-explain.txt"}) {
            if (Files.exists(reportDir.resolve(name))) files.add(name);
        }
        try (Stream<Path> s = Files.list(roundsDir)) {
            s.filter(Files::isRegularFile).sorted().forEach(p -> files.add("rounds/" + p.getFileName()));
        } catch (IOException ignored) {
        }
        return files;
    }

    // ---------------- 汇总（场景/尝试/对账/事件聚合） ----------------

    private static Map<String, Object> computeSummary(List<Map<String, Object>> scenarioList,
                                                      List<Map<String, Object>> attempts,
                                                      List<Map<String, Object>> ledger,
                                                      List<Map<String, Object>> relay) {
        Map<String, Object> m = new LinkedHashMap<>();
        int passed = 0;
        for (Map<String, Object> s : scenarioList) {
            if (Boolean.TRUE.equals(s.get("passed"))) passed++;
        }
        m.put("scenariosTotal", scenarioList.size());
        m.put("scenariosPassed", passed);
        m.put("scenariosFailed", scenarioList.size() - passed);
        m.put("attemptsTotal", attempts.size());
        Map<String, Integer> outcomes = new LinkedHashMap<>();
        int success = 0;
        int clientErrors = 0;
        for (Map<String, Object> a : attempts) {
            Object oc = a.get("outcome");
            String k = oc == null ? "UNKNOWN" : String.valueOf(oc);
            outcomes.merge(k, 1, Integer::sum);
            if ("SUCCESS".equals(k)) success++;
            if (Boolean.TRUE.equals(a.get("clientError")) || "CLIENT_ERROR".equals(k) || "TIMEOUT".equals(k)) clientErrors++;
        }
        m.put("outcomes", outcomes);
        m.put("successResponses", success);
        m.put("clientErrorAttempts", clientErrors);
        m.put("ledgerRows", ledger.size());
        int newRows = 0;
        int invariantViolations = 0;
        int k03Valid = 0;
        int k03Invalid = 0;
        int k07Valid = 0;
        int k07Invalid = 0;
        for (Map<String, Object> r : ledger) {
            Object nr = r.get("newRows");
            if (nr instanceof Number) newRows += ((Number) nr).intValue();
            if (Boolean.FALSE.equals(r.get("verdictOk"))) invariantViolations++;
        }
        for (Map<String, Object> s : scenarioList) {
            String cid = String.valueOf(s.get("caseId"));
            if ("K03".equals(cid)) {
                k03Valid = num(s.get("validRounds"));
                k03Invalid = num(s.get("invalidRounds"));
                Object iv = s.get("invariantViolations");
                if (iv instanceof Number) invariantViolations = Math.max(invariantViolations, ((Number) iv).intValue());
            }
            if ("K07".equals(cid)) {
                k07Valid = num(s.get("validTriggers"));
                k07Invalid = num(s.get("invalidTriggers"));
                Object iv = s.get("invariantViolations");
                if (iv instanceof Number) invariantViolations = Math.max(invariantViolations, ((Number) iv).intValue());
            }
        }
        m.put("dbNewRowsTotal", newRows);
        m.put("invariantViolations", invariantViolations);
        m.put("k03ValidRounds", k03Valid);
        m.put("k03InvalidRounds", k03Invalid);
        m.put("k07ValidTriggers", k07Valid);
        m.put("k07InvalidTriggers", k07Invalid);
        m.put("relayEvents", relay.size());
        return m;
    }

    private static int num(Object o) {
        return o instanceof Number ? ((Number) o).intValue() : 0;
    }

    // ---------------- 通用工具 ----------------

    private void appendLine(Path file, String line) {
        try {
            Files.writeString(file, line + "\n", StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        } catch (IOException e) {
            throw new QaFailure("REPORT_WRITE", "写入证据文件失败: " + file.getFileName() + " : " + e.getMessage(), e);
        }
    }

    private static String csv(Object v) {
        if (v == null) return "";
        String s = String.valueOf(v);
        if (s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r")) {
            return "\"" + s.replace("\"", "\"\"") + "\"";
        }
        return s;
    }
}
