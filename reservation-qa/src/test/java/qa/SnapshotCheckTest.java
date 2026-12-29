package qa;

import com.fasterxml.jackson.databind.ObjectMapper;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.Test;

import java.nio.file.Files;
import java.nio.file.Path;

import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * 合成快照独立复验入口（供审阅者使用，由 scripts/check-snapshot.ps1 调用）。
 *
 * 用法：
 *   mvn -o -q -Dtest=qa.SnapshotCheckTest -Dqa.snapshotFile=<快照JSON> -Dqa.snapshotExpect=rejected test
 * - 未提供 qa.snapshotFile 时本测试以 skipped 呈现（不静默 passed；普通套件/verify 不依赖它，
 *   需要判定时由 scripts/check-snapshot.ps1 显式传 -Dqa.snapshotFile 触发）。
 * - 提供 qa.snapshotFile 时用 Oracle（与 K01–K11 相同的纯函数判定器）评估该快照，打印
 *   SNAPSHOT_VERDICT: ACCEPTED|REJECTED rules=<逗号分隔规则ID>，并按 qa.snapshotExpect
 *   （rejected|accepted，默认 rejected）断言；不符则测试失败、Maven 以非零退出。
 */
public class SnapshotCheckTest {

    @Test
    void checkSnapshot() throws Exception {
        String file = System.getProperty("qa.snapshotFile");
        Assumptions.assumeTrue(file != null && !file.isBlank(),
                "未提供 -Dqa.snapshotFile，跳过 Oracle 快照判定（应由 scripts/check-snapshot.ps1 显式触发）");
        String expect = System.getProperty("qa.snapshotExpect", "rejected");
        Snapshot snapshot = new ObjectMapper().readValue(Files.readString(Path.of(file)), Snapshot.class);
        Oracle.Verdict verdict = Oracle.evaluate(snapshot);
        String ids = String.join(",", verdict.ruleIds());
        String head = verdict.ok() ? "ACCEPTED" : "REJECTED";
        System.out.println("SNAPSHOT_VERDICT: " + head + " rules=" + ids + " expect=" + expect + " file=" + file);
        if ("accepted".equalsIgnoreCase(expect)) {
            assertTrue(verdict.ok(), "期望快照通过，但 Oracle 拒绝: rules=" + ids + " file=" + file);
        } else {
            assertFalse(verdict.ok(), "期望快照被拒绝，但 Oracle 判定通过: file=" + file);
            assertFalse(verdict.ruleIds().isEmpty(), "快照被拒绝但未给出规则 ID: file=" + file);
        }
    }
}
