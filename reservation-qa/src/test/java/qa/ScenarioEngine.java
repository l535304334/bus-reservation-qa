package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * K01–K11 场景引擎（Karate feature 通过 QaRuntime 调用）与 K12 负向自测入口。
 *
 * 设计要点：
 * - 每轮新建唯一班线/班次夹具；快照初值来自夹具读回，终值来自只读连接；
 * - 业务事实以只读对账为准，响应只用于身份/可见性/结果合法性检查（Oracle 纯函数）；
 * - 系统级不变量（DB 守恒、重复记录、跨用户可见、ID 一致性等）失败计入 invariantViolations；
 *   无重叠、429、超时、断连注入未生效等瞬态/环境类失败只计无效轮次并补跑；
 * - 补跑不覆盖失败：每轮 attempts/ledger/rounds 全部保留。
 *
 * 本类为协调层：只负责生命周期（构造/收尾/关闭）、对外入口与 K01–K11 分发；
 * 共享依赖与会话状态、轮次/观测/断言辅助见 ScenarioSupport，报告字段拼装见 EvidenceRecorder；
 * 具体场景实现见 K01Case…K11Case / K11SelfCheck，K12 负向自测见 K12Negative。
 */
public final class ScenarioEngine extends ScenarioSupport implements AutoCloseable {

    public ScenarioEngine(QaConfig cfg) {
        super(cfg);
    }

    // ==================== 对外入口 ====================

    public void runCase(String caseId) {
        if (report == null) {
            throw new QaFailure("QA_CONFIG_INVALID", "negative 套件不应执行正向场景: " + caseId);
        }
        try {
            switch (caseId) {
                case "K01": new K01Case(this).run(); break;
                case "K02": new K02Case(this).run(); break;
                case "K03": new K03Case(this).run(); break;
                case "K04": new K04Case(this).run(); break;
                case "K05": new K05Case(this).run(); break;
                case "K06": new K06Case(this).run(); break;
                case "K07": new K07Case(this).run(); break;
                case "K08": new K08Case(this).run(); break;
                case "K09": new K09Case(this).run(); break;
                case "K10": new K10Case(this).run(); break;
                case "K11": new K11SelfCheck(this).run(); break;
                default: throw new QaFailure("UNKNOWN_CASE", "未知用例: " + caseId);
            }
        } catch (RuntimeException e) {
            if (!report.hasScenario(caseId)) {
                // 场景未完成最终记录即异常终止（登录失败/夹具失败/断言失败等）：保留失败证据，避免空报告。
                Map<String, Object> m = new LinkedHashMap<>();
                m.put("caseId", caseId);
                m.put("title", ReportWriter.CASE_TITLES.getOrDefault(caseId, ""));
                m.put("passed", false);
                m.put("roundsSummary", "0 轮完成（异常终止）");
                m.put("violationRules", "SCENARIO_ABORTED");
                m.put("description", "场景执行异常终止");
                List<Map<String, Object>> vs = new ArrayList<>();
                Map<String, Object> vm = new LinkedHashMap<>();
                vm.put("ruleId", "SCENARIO_ABORTED");
                vm.put("message", cfg.redact(e.getMessage() == null ? e.toString() : e.getMessage()));
                vs.add(vm);
                m.put("violations", vs);
                report.recordScenario(caseId, m);
            }
            throw e;
        }
    }

    /** 场景通过后返回其摘要映射（与 report.json 中 scenarios 项一致）；未记录时返回 null。 */
    public Map<String, Object> scenario(String caseId) {
        if (report == null) return null;
        return report.getScenario(caseId);
    }

    public void finishReport() {
        if (report == null) return;
        Map<String, Object> extras = new LinkedHashMap<>();
        if (explainScheduleId != null) {
            boolean ok = ledger.writeExplain(cfg.reportDir.resolve("ledger-explain.txt"), explainScheduleId);
            extras.put("ledgerExplainOk", ok);
            extras.put("ledgerExplainScheduleId", explainScheduleId);
            if (!ok) extras.put("ledgerExplainNote", "EXPLAIN 写入降级（见 ledger-explain.txt）");
        }
        report.finish(extras);
    }

    public void runNegative(String kind) {
        new K12Negative(this).run(kind);
    }

    @Override
    public void close() {
        try {
            relay.disarm();
        } catch (RuntimeException ignored) {
        }
        if (relayStarted) {
            try {
                relay.stop();
            } catch (RuntimeException ignored) {
            }
            relayStarted = false;
        }
        try {
            fixture.close();
        } catch (RuntimeException ignored) {
        }
    }
}
