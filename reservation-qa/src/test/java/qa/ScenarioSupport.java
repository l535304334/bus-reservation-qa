package qa;

import com.fasterxml.jackson.databind.JsonNode;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 场景执行支撑：持有 K01–K11 共享的依赖与会话状态，并提供轮次记录、请求/竞态结果登记、
 * 详情/历史观测与断言辅助。
 *
 * ScenarioEngine 继承本类作为协调层；各 KxxCase / K11SelfCheck / K12Negative 通过组合引用
 * 同一个 ScenarioSupport 实例，从而共享令牌、用户 ID、角色映射、转发器启动状态与 EXPLAIN 目标班次。
 * 场景级业务判定仍保留在各 KxxCase 中；报告字段拼装见 EvidenceRecorder。
 */
class ScenarioSupport {

    final QaConfig cfg;
    final ReportWriter report;
    final Fixture fixture;
    final LedgerReader ledger;
    final ApiClient api;
    final DropReply relay;
    boolean relayStarted;
    String tokenA;
    String tokenB;
    String adminToken;
    long uidA;
    long uidB;
    final Map<String, String> tokenRoles = new LinkedHashMap<>();
    Long explainScheduleId;
    private final EvidenceRecorder evidence;

    ScenarioSupport(QaConfig cfg) {
        this.cfg = cfg;
        // negative 与 probe 不建 ReportWriter：probe 的 probe.json/probe.md 由 ResilienceProbeTest 自行落盘，
        // 且 probe 报告目录在 full 之后复用 reports/<runId>-probe，避免 REPORT_DIR_EXISTS 或写入空报告。
        this.report = ("negative".equals(cfg.suite) || "probe".equals(cfg.suite)) ? null : new ReportWriter(cfg);
        this.fixture = new Fixture(cfg);
        this.ledger = new LedgerReader(cfg);
        this.api = new ApiClient(cfg);
        this.relay = new DropReply(cfg, cfg.apiBase, ledger, report == null ? null : report::appendRelayEvent);
        this.evidence = new EvidenceRecorder(this);
    }

    // ==================== 会话与基础 ====================

    void ensureSession() {
        if (tokenA != null && tokenB != null) return;
        tokenA = api.loginUser(cfg.aPhone, cfg.userPassword);
        tokenB = api.loginUser(cfg.bPhone, cfg.userPassword);
        Long a = ApiClient.jwtSubject(tokenA);
        Long b = ApiClient.jwtSubject(tokenB);
        if (a == null || b == null) {
            throw new QaFailure("LOGIN_FAILED", "登录响应 JWT 缺少 sub");
        }
        if (a.equals(b)) {
            throw new QaFailure("QA_CONFIG_INVALID", "A/B 测试账号必须为不同用户");
        }
        uidA = a;
        uidB = b;
        tokenRoles.clear();
        tokenRoles.put(tokenA, "A");
        tokenRoles.put(tokenB, "B");
    }

    String adminToken() {
        if (adminToken == null) {
            adminToken = api.loginAdmin(cfg.adminUser, cfg.adminPassword);
            tokenRoles.put(adminToken, "Admin");
        }
        return adminToken;
    }

    void ensureRelay() {
        if (!relayStarted) {
            relay.start();
            relayStarted = true;
        }
    }

    boolean isTransient(String outcome) {
        return "CLIENT_ERROR".equals(outcome) || "TIMEOUT".equals(outcome)
                || "RATE_LIMITED".equals(outcome) || "UPSTREAM_ERROR".equals(outcome);
    }

    Snapshot baseSnapshot(Fixture.Seed seed, String caseId, int round) {
        Snapshot s = new Snapshot();
        s.caseId = caseId;
        s.round = round;
        s.lineId = seed.lineId();
        s.scheduleId = seed.scheduleId();
        s.lineName = seed.lineName();
        s.departTime = seed.departTime();
        s.arriveTime = seed.arriveTime();
        s.ticketCount = seed.ticketCount();
        s.initialRemaining = seed.initialRemaining();
        s.initialExistingRows = seed.initialExistingRows();
        s.scheduleStatus = seed.scheduleStatus();
        s.lineStatus = seed.lineStatus();
        if (uidA > 0) s.userLabels.put(uidA, "A");
        if (uidB > 0) s.userLabels.put(uidB, "B");
        s.enforceAttemptOutcome = false;
        return s;
    }

    static final class RoundRec {
        final String caseId;
        final int round;
        final Fixture.Seed seed;
        final Snapshot base;
        final List<Snapshot.Attempt> sAttempts = new ArrayList<>();
        final List<Map<String, Object>> aMaps = new ArrayList<>();
        Snapshot snapshot;
        Oracle.Verdict verdict;
        RaceClient.RaceResult race;

        RoundRec(String caseId, int round, Fixture.Seed seed, Snapshot base) {
            this.caseId = caseId;
            this.round = round;
            this.seed = seed;
            this.base = base;
        }
    }

    RoundRec newRound(String caseId, int round, int seats) {
        Fixture.Seed seed = fixture.createRound(caseId, round, seats);
        return new RoundRec(caseId, round, seed, baseSnapshot(seed, caseId, round));
    }

    void addAttempt(RoundRec r, String role, String phase, String via, String method, String path,
                    ApiClient.ApiResponse resp, boolean allowClientError, boolean expectClientError, String relayEvent) {
        Snapshot.Attempt sa = new Snapshot.Attempt();
        sa.role = role;
        sa.phase = phase;
        sa.outcome = resp.outcome();
        sa.httpStatus = resp.httpStatus();
        sa.businessCode = resp.businessCode();
        sa.reservationId = resp.reservationId();
        sa.allowClientError = allowClientError;
        sa.expectClientError = expectClientError;
        sa.errorClass = resp.errorClass();
        r.sAttempts.add(sa);

        Map<String, Object> m = new LinkedHashMap<>(resp.toAttemptFields());
        m.put("caseId", r.caseId);
        m.put("round", r.round);
        m.put("attempt", r.aMaps.size() + 1);
        m.put("role", role);
        m.put("phase", phase);
        m.put("via", via);
        m.put("method", method);
        m.put("path", path);
        m.put("scheduleId", r.seed.scheduleId());
        m.put("lineId", r.seed.lineId());
        m.put("allowClientError", allowClientError);
        m.put("roundValid", null);
        if (relayEvent != null) m.put("relayEvent", relayEvent);
        r.aMaps.add(m);
    }

    void addRaceOutcome(RoundRec r, RaceClient.Outcome o, String via,
                        boolean allowClientError, boolean expectClientError, String relayEvent) {
        Snapshot.Attempt sa = new Snapshot.Attempt();
        sa.role = o.role();
        sa.phase = o.phase();
        sa.outcome = o.outcome();
        sa.httpStatus = o.httpStatus();
        sa.allowClientError = allowClientError;
        sa.expectClientError = expectClientError;
        Map<String, Object> m = new LinkedHashMap<>();
        if (o.response() != null) {
            m.putAll(o.response().toAttemptFields());
            sa.businessCode = o.response().businessCode();
            sa.reservationId = o.response().reservationId();
            sa.errorClass = o.response().errorClass();
        } else {
            m.put("httpStatus", 0);
            m.put("businessCode", null);
            m.put("businessMessage", null);
            m.put("remaining", null);
            m.put("reservationId", null);
            m.put("outcome", o.outcome());
            m.put("clientError", true);
            m.put("timeout", "RoundTimeout".equals(o.failureClass()));
            m.put("errorClass", o.failureClass());
            m.put("errorMessage", cfg.redact(o.failureMessage()));
            m.put("durationMs", Math.max(0, o.doneMonoMs() - o.sentMonoMs()));
            sa.errorClass = o.failureClass();
        }
        m.put("sentMonoMs", o.sentMonoMs());
        m.put("doneMonoMs", o.doneMonoMs());
        m.put("durationMs", Math.max(0, o.doneMonoMs() - o.sentMonoMs()));
        r.sAttempts.add(sa);

        m.put("caseId", r.caseId);
        m.put("round", r.round);
        m.put("attempt", r.aMaps.size() + 1);
        m.put("role", o.role());
        m.put("phase", o.phase());
        m.put("via", via);
        m.put("method", "POST");
        m.put("path", "/api/bus-line/reserve");
        m.put("scheduleId", r.seed.scheduleId());
        m.put("lineId", r.seed.lineId());
        m.put("allowClientError", allowClientError);
        m.put("roundValid", null);
        if (relayEvent != null) m.put("relayEvent", relayEvent);
        r.aMaps.add(m);
    }

    void finalizeRound(RoundRec r) {
        r.base.attempts = r.sAttempts;
        r.base.attemptsPresent = !r.sAttempts.isEmpty();
        try {
            LedgerReader.LedgerData data = ledger.snapshot(r.seed.scheduleId());
            r.base.ledgerReadOk = true;
            if (data.schedule() != null) {
                r.base.scheduleFound = true;
                r.base.finalRemaining = data.schedule().remaining();
                r.base.scheduleStatus = data.schedule().status();
                r.base.lineStatus = data.schedule().lineStatus();
                r.base.departTime = data.schedule().departTime();
                r.base.arriveTime = data.schedule().arriveTime();
                r.base.rows = new ArrayList<>(data.rows());
            } else {
                r.base.scheduleFound = false;
                r.base.finalRemaining = null;
            }
        } catch (RuntimeException e) {
            r.base.ledgerReadOk = false;
            r.base.scheduleFound = false;
            r.base.finalRemaining = null;
        }
        r.snapshot = r.base;
        r.verdict = Oracle.evaluate(r.snapshot);
    }

    // ==================== 观测：详情 / 历史 ====================

    void observeDetail(RoundRec r, String role, String token) {
        ApiClient.ApiResponse resp = api.detail(token, r.seed.lineId());
        Snapshot.DetailObs obs = new Snapshot.DetailObs(true, resp.httpStatus(), null, null, null);
        if (resp.json() != null && resp.json().path("code").asInt(-1) == 200) {
            boolean listed = false;
            Long rid = null;
            JsonNode arr = resp.json().path("data").path("schedules");
            if (arr.isArray()) {
                for (JsonNode sc : arr) {
                    if (sc.path("id").asLong(-1) == r.seed.scheduleId()) {
                        listed = true;
                        if (sc.hasNonNull("reservationId")) rid = sc.get("reservationId").asLong();
                    }
                }
            }
            obs.scheduleListed = listed;
            obs.reportedReservationId = rid;
        } else {
            obs.scheduleListed = false;
            obs.error = "http=" + resp.httpStatus() + " code=" + resp.businessCode() + " outcome=" + resp.outcome();
        }
        r.base.detail.put(role, obs);
    }

    void observeHistory(RoundRec r, String role, String token) {
        ApiClient.ApiResponse resp = api.history(token);
        Snapshot.HistoryObs obs = new Snapshot.HistoryObs(true, resp.httpStatus(), new ArrayList<>(), null);
        if (resp.json() != null && resp.json().path("code").asInt(-1) == 200) {
            JsonNode data = resp.json().path("data");
            if (data.isArray()) {
                for (JsonNode it : data) {
                    Snapshot.HistItem hi = new Snapshot.HistItem();
                    if (it.hasNonNull("reservationId")) hi.reservationId = it.get("reservationId").asLong();
                    if (it.hasNonNull("scheduleId")) hi.scheduleId = it.get("scheduleId").asLong();
                    if (it.hasNonNull("status")) hi.status = it.get("status").asInt();
                    hi.departTime = it.hasNonNull("departTime") ? it.get("departTime").asText() : null;
                    hi.arriveTime = it.hasNonNull("arriveTime") ? it.get("arriveTime").asText() : null;
                    hi.lineName = it.hasNonNull("lineName") ? it.get("lineName").asText() : null;
                    obs.items.add(hi);
                }
            }
        } else {
            obs.error = "http=" + resp.httpStatus() + " code=" + resp.businessCode() + " outcome=" + resp.outcome();
        }
        r.base.history.put(role, obs);
    }

    // ==================== 证据输出（委托 EvidenceRecorder，保持调用简洁） ====================

    Map<String, Object> observations(RoundRec r) {
        return evidence.observations(r);
    }

    void addViolations(List<Map<String, Object>> out, Set<String> seen, Oracle.Verdict v) {
        evidence.addViolations(out, seen, v);
    }

    void addReasonViolations(List<Map<String, Object>> out, Set<String> seen, List<String> reasons) {
        evidence.addReasonViolations(out, seen, reasons);
    }

    void emitRound(RoundRec r, boolean roundValid, List<String> reasons, Map<String, Object> extra) {
        evidence.emitRound(r, roundValid, reasons, extra);
    }

    void recordScenario(String caseId, boolean passed, String description, String roundsSummary,
                        List<Map<String, Object>> violations, String notes, Map<String, Object> extra) {
        evidence.recordScenario(caseId, passed, description, roundsSummary, violations, notes, extra);
    }

    // ==================== 断言小工具 ====================

    boolean requireSuccess(ApiClient.ApiResponse resp, String what, List<String> reasons) {
        if (resp.success()) return false;
        if (isTransient(resp.outcome())) {
            reasons.add(what + "-transient:" + resp.outcome());
            return false;
        }
        reasons.add(what + "-unexpected:" + resp.outcome() + "/" + resp.httpStatus());
        return true;
    }

    boolean requireOutcome(ApiClient.ApiResponse resp, String expected, String what, List<String> reasons) {
        if (expected.equals(resp.outcome())) return false;
        if (isTransient(resp.outcome())) {
            reasons.add(what + "-transient:" + resp.outcome());
            return false;
        }
        reasons.add(what + "-expected-" + expected + "-actual-" + resp.outcome() + "/" + resp.httpStatus());
        return true;
    }
}
