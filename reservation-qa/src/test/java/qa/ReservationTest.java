package qa;

import com.intuit.karate.Results;
import com.intuit.karate.Runner;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Order;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestMethodOrder;

import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.fail;

/**
 * JUnit 5 入口（每个场景一个测试节点，见 P3-02）：verify.ps1 以环境变量 QA_SUITE / QA_NEGATIVE / QA_REPORT_DIR 驱动：
 * - smoke    : 仅 K03、K07 两个场景执行，其余跳过；期望退出码 0；
 * - full     : K01–K11 共 11 个场景执行，K12 负向入口跳过；期望退出码 0；
 * - selftest : 仅 K11 执行，其余跳过；期望退出码 0；
 * - negative : 仅 K12 负向自测入口执行（必须失败，打印 K12_* 标记），其余跳过。
 *
 * 每个场景方法只负责“运行对应的 Karate feature”（tags 过滤 @suite），feature 仍是场景定义与断言意图的唯一来源；
 * 并发编排、只读对账、Oracle 判定与证据写入仍在 ScenarioEngine。Surefire XML 因此为每个场景记录一个 testcase，
 * 便于 CI 直接看到 11 个独立用例；完整证据仍以 report.json / rounds/ 为准。
 *
 * 证据由 ScenarioEngine 在场景内写 attempts.jsonl/ledger.csv/rounds/*.json，全部场景结束后
 * 由 QaRuntime.finishReport() 汇总为 report.json/report.html；无论场景通过与否都必须落盘。
 */
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
public class ReservationTest {

    private static QaConfig cfg;
    private static ScenarioEngine engine;

    /** 场景与 feature 文件、套件归属。顺序即执行顺序（K01→K11）。 */
    private static final Map<String, String> CASES = new LinkedHashMap<>();

    static {
        CASES.put("K01", "k01");
        CASES.put("K02", "k02");
        CASES.put("K03", "k03");
        CASES.put("K04", "k04");
        CASES.put("K05", "k05");
        CASES.put("K06", "k06");
        CASES.put("K07", "k07");
        CASES.put("K08", "k08");
        CASES.put("K09", "k09");
        CASES.put("K10", "k10");
        CASES.put("K11", "k11");
    }

    private static Set<String> suiteCases(String suite) {
        Set<String> s = new LinkedHashSet<>();
        if ("full".equals(suite)) {
            s.addAll(CASES.keySet());
        } else if ("smoke".equals(suite)) {
            s.add("K03");
            s.add("K07");
        } else if ("selftest".equals(suite)) {
            s.add("K11");
        }
        return s;
    }

    @BeforeAll
    static void setUp() {
        cfg = QaConfig.load();
        engine = new ScenarioEngine(cfg);
        QaRuntime.setEngine(engine);
    }

    @AfterAll
    static void tearDown() {
        try {
            // 先落盘报告与证据校验（即使场景失败也留下可复核证据）；negative 套件按原口径只保留失败标记日志。
            if (!"negative".equals(cfg.suite) && !"probe".equals(cfg.suite)) {
                QaRuntime.finishReport();
            }
        } finally {
            QaRuntime.close();
        }
    }

    /** 每个场景一个独立 JUnit 测试节点；非本套件场景（或 negative 套件）以 skipped 形式呈现。 */
    private static void runFeature(String caseId) {
        Assumptions.assumeTrue(!"negative".equals(cfg.suite), "negative 套件仅运行 K12 负向入口，跳过场景 " + caseId);
        Assumptions.assumeTrue(suiteCases(cfg.suite).contains(caseId),
                "套件 " + cfg.suite + " 不包含场景 " + caseId + "（保持该用例为 skipped 而非空跑通过）");
        String feature = CASES.get(caseId);
        Results results = Runner.path("classpath:features/" + feature + ".feature")
                .tags("@" + cfg.suite)
                .outputJunitXml(true)
                .outputHtmlReport(false)
                .parallel(1);
        assertEquals(1, results.getScenariosTotal(), "feature " + feature + " 在套件 " + cfg.suite + " 中应恰好执行 1 个场景");
        assertEquals(0, results.getFailCount(), caseId + " Karate 场景失败: " + results.getErrorMessages());
        assertEquals(results.getScenariosTotal(), results.getScenariosPassed(), caseId + " 场景未全部通过");
    }

    @Test
    @Order(1)
    void k01() {
        runFeature("K01");
    }

    @Test
    @Order(2)
    void k02() {
        runFeature("K02");
    }

    @Test
    @Order(3)
    void k03() {
        runFeature("K03");
    }

    @Test
    @Order(4)
    void k04() {
        runFeature("K04");
    }

    @Test
    @Order(5)
    void k05() {
        runFeature("K05");
    }

    @Test
    @Order(6)
    void k06() {
        runFeature("K06");
    }

    @Test
    @Order(7)
    void k07() {
        runFeature("K07");
    }

    @Test
    @Order(8)
    void k08() {
        runFeature("K08");
    }

    @Test
    @Order(9)
    void k09() {
        runFeature("K09");
    }

    @Test
    @Order(10)
    void k10() {
        runFeature("K10");
    }

    @Test
    @Order(11)
    void k11() {
        runFeature("K11");
    }

    @Test
    @Order(12)
    void k12NegativeSelfTest() {
        Assumptions.assumeTrue("negative".equals(cfg.suite), "非 negative 套件不执行 K12 负向入口");
        // 负向自测：任一入口都必须拒绝并抛错（K12_NEGATIVE_CONFIRMED）；若正常返回则视为未被拒绝。
        engine.runNegative(cfg.negativeKind);
        fail("K12 负向自测未被拒绝（negativeKind=" + cfg.negativeKind + "）");
    }
}
