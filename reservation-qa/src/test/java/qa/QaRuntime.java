package qa;

/**
 * Karate feature 与 Java 场景引擎之间的唯一桥接点。
 *
 * feature 只负责：用例标识、标签（@smoke/@full/@selftest）、断言意图的中文描述；
 * 真正的请求编排、竞态构造、只读对账、Oracle 判定、证据写入全部在 ScenarioEngine 中完成。
 */
public final class QaRuntime {

    private static volatile ScenarioEngine engine;

    private QaRuntime() {
    }

    public static void setEngine(ScenarioEngine e) {
        engine = e;
    }

    /**
     * 由 feature 调用：执行 Kxx 场景，失败抛 QaFailure（Karate 场景即失败）。
     * 成功时返回该场景摘要的 JSON 文本（与 report.json 的 scenarios 项一致），
     * feature 用 `JSON.parse(...)` 取出 passed/有效轮次/不变量违规等字段做场景级断言。
     */
    public static String runCase(String caseId) {
        ScenarioEngine e = engine;
        if (e == null) {
            throw new QaFailure("QA_CONFIG_INVALID", "QaRuntime 尚未绑定 ScenarioEngine");
        }
        e.runCase(caseId);
        java.util.Map<String, Object> summary = e.scenario(caseId);
        if (summary == null) {
            throw new QaFailure("QA_CONFIG_INVALID", "场景未记录摘要: " + caseId);
        }
        return Json.write(summary);
    }

    /** 由 JUnit 入口在 Karate 执行完成后调用，生成 report.json/report.html 并做证据校验。 */
    public static void finishReport() {
        ScenarioEngine e = engine;
        if (e != null) {
            e.finishReport();
        }
    }

    public static void close() {
        ScenarioEngine e = engine;
        engine = null;
        if (e != null) {
            e.close();
        }
    }
}
