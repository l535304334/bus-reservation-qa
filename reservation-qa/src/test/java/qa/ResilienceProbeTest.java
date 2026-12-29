package qa;

import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.SerializationFeature;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.api.Assumptions;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.MethodOrderer;
import org.junit.jupiter.api.Order;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestMethodOrder;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * 韧性探针（第四轮验收 R-02 补强）：真实触发业务限流与真实客户端超时，覆盖“仅预置 Redis 键/仅本地 500 桩”的空白。
 *
 * 由 verify.ps1 -Suite probe 以 QA_SUITE=probe 单独运行（-Dtest=qa.ResilienceProbeTest），不并入 full/smoke/selftest 的用例计数。
 * 1) realRateLimit：先 DEL rate:limit:127.0.0.1，再顺序请求 GET /api/bus-line/list 700 次，期望前 600 次 200、
 *    第 601 次起 429/9002（后端限流由 start.ps1 --jiangnan-security.requests-per-minute=600 配置，键为真实请求触发增长）；
 * 2) realTimeout：用 127.0.0.1 空口 TCP 黑洞（accept 后不响应）配合 ApiClient 1500ms 单次超时，期望
 *    outcome=TIMEOUT、errorClass=HttpTimeoutException、耗时约 1.5s。
 * 结果写入 QA_REPORT_DIR/probe.json 与 probe.md，并打印 PROBE_*_CONFIRMED 标记供 verify 证据核对。
 */
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
public class ResilienceProbeTest {

    private static final int EXPECTED_RATE_LIMIT = 600;
    private static final int RATE_REQUESTS = 700;
    private static final long PROBE_TIMEOUT_MS = 1500L;

    private static QaConfig cfg;
    private static final Map<String, Object> results = new LinkedHashMap<>();
    private static final Map<String, Object> checks = new LinkedHashMap<>();

    @BeforeAll
    static void setUp() throws Exception {
        cfg = QaConfig.load();
        if ("probe".equals(cfg.suite)) {
            Files.createDirectories(cfg.reportDir);
            results.put("kind", "resilience-probe");
            results.put("runId", cfg.runId);
            results.put("startedAt", java.time.OffsetDateTime.now().toString());
            results.put("apiBase", cfg.apiBase);
            checks.clear();
            results.put("checks", checks);
        }
    }

    @AfterAll
    static void tearDown() throws Exception {
        if (!"probe".equals(cfg.suite)) return;
        results.put("finishedAt", java.time.OffsetDateTime.now().toString());
        ObjectMapper om = new ObjectMapper().enable(SerializationFeature.INDENT_OUTPUT);
        Path json = cfg.reportDir.resolve("probe.json");
        Path md = cfg.reportDir.resolve("probe.md");
        Files.writeString(json, om.writeValueAsString(results), StandardCharsets.UTF_8);
        StringBuilder sb = new StringBuilder();
        sb.append("# 韧性探针（RunId=").append(cfg.runId).append("）\n\n");
        sb.append("- 生成时间：").append(results.get("finishedAt")).append("\n");
        sb.append("- 结果 JSON：`").append(json).append("`\n\n");
        sb.append("| 探针 | 结果 |\n|---|---|\n");
        for (Map.Entry<String, Object> e : checks.entrySet()) {
            Object v = e.getValue();
            String verdict = (v instanceof Map<?, ?> m && Boolean.TRUE.equals(m.get("ok"))) ? "PASS" : "FAIL";
            sb.append("| ").append(e.getKey()).append(" | ").append(verdict).append(" |\n");
        }
        Files.writeString(md, sb.toString(), StandardCharsets.UTF_8);
    }

    @Test
    @Order(1)
    void realRateLimit() throws Exception {
        Assumptions.assumeTrue("probe".equals(cfg.suite), "仅 QA_SUITE=probe 运行韧性探针");

        String key = "rate:limit:127.0.0.1";
        String delBefore = redisCommand("DEL", key);
        int allowed = 0;
        int rejected = 0;
        int other = 0;
        int first429 = 0;
        List<Integer> codes429 = new ArrayList<>();
        List<String> unexpected = new ArrayList<>();
        int rejectedWithOtherCode = 0;
        ApiClient probeClient = new ApiClient(cfg);
        long started = System.nanoTime();
        for (int i = 1; i <= RATE_REQUESTS; i++) {
            ApiClient.ApiResponse r = probeClient.raw("GET", cfg.apiBase, "/api/bus-line/list", null, null);
            if (r.httpStatus() == 200) {
                allowed++;
            } else if (r.httpStatus() == 429 || "RATE_LIMITED".equals(r.outcome())) {
                rejected++;
                if (first429 == 0) first429 = i;
                if (codes429.size() < 3) codes429.add(r.businessCode() == null ? -1 : r.businessCode());
                if (r.businessCode() == null || r.businessCode() != 9002) rejectedWithOtherCode++;
            } else {
                other++;
                if (unexpected.size() < 5) unexpected.add("i=" + i + " http=" + r.httpStatus() + " outcome=" + r.outcome());
            }
        }
        long elapsedMs = (System.nanoTime() - started) / 1_000_000L;
        String delAfter = redisCommand("DEL", key);
        ApiClient.ApiResponse recovery = new ApiClient(cfg).raw("GET", cfg.apiBase, "/api/bus-line/list", null, null);
        boolean recoveryOk = recovery.httpStatus() == 200;
        boolean allCoded = rejected > 0 && rejectedWithOtherCode == 0;

        boolean ok = other == 0 && allowed >= EXPECTED_RATE_LIMIT && rejected >= 1
                && first429 >= EXPECTED_RATE_LIMIT && first429 <= EXPECTED_RATE_LIMIT + 30
                && allCoded && recoveryOk && delBefore.matches(":\\d+") && delAfter.matches(":\\d+");

        Map<String, Object> m = new LinkedHashMap<>();
        m.put("ok", ok);
        m.put("requests", RATE_REQUESTS);
        m.put("limit", EXPECTED_RATE_LIMIT);
        m.put("allowed", allowed);
        m.put("rejected", rejected);
        m.put("other", other);
        m.put("firstRateLimitedIndex", first429);
        m.put("rateLimitedBusinessCodesSample", codes429);
        m.put("rateLimitedOtherCodeCount", rejectedWithOtherCode);
        m.put("elapsedMs", elapsedMs);
        m.put("recoveryAfterDelete", recoveryOk ? "200" : ("http=" + recovery.httpStatus()));
        m.put("unexpected", unexpected);
        m.put("seedControl", "DEL " + key + " -> " + cfg.redact(delBefore) + " / " + cfg.redact(delAfter));
        checks.put("realRateLimit", m);

        String marker = "PROBE_RATE_LIMIT_CONFIRMED: limit=" + EXPECTED_RATE_LIMIT + " allowed=" + allowed
                + " rejected=" + rejected + " first429=" + first429 + " codes=" + codes429
                + " elapsedMs=" + elapsedMs + " recovery=" + m.get("recoveryAfterDelete");
        if (ok) System.out.println(marker);
        assertTrue(ok, "真实限流探针未达预期：" + Json.write(m));
    }

    @Test
    @Order(2)
    void realTimeout() throws Exception {
        Assumptions.assumeTrue("probe".equals(cfg.suite), "仅 QA_SUITE=probe 运行韧性探针");

        ServerSocket server = new ServerSocket(0, 50, InetAddress.getByName("127.0.0.1"));
        List<Socket> held = Collections.synchronizedList(new ArrayList<>());
        Thread acceptor = new Thread(() -> {
            try {
                while (!server.isClosed()) {
                    Socket s = server.accept();
                    held.add(s);
                }
            } catch (IOException ignored) {
                // server 关闭后 accept 抛错属预期
            }
        }, "probe-blackhole");
        acceptor.setDaemon(true);
        acceptor.start();

        ApiClient.ApiResponse r;
        try {
            int port = server.getLocalPort();
            ApiClient slow = new ApiClient(cfg, PROBE_TIMEOUT_MS);
            r = slow.reserve("http://127.0.0.1:" + port, "probe-no-real-token", 1L);
        } finally {
            try { server.close(); } catch (IOException ignored) { }
            synchronized (held) {
                for (Socket s : held) { try { s.close(); } catch (IOException ignored) { } }
            }
        }

        long elapsedMs = r.durationMs();
        boolean ok = r.timeout() && "TIMEOUT".equals(r.outcome())
                && "HttpTimeoutException".equals(r.errorClass())
                && elapsedMs >= PROBE_TIMEOUT_MS - 300 && elapsedMs <= PROBE_TIMEOUT_MS + 4000
                && r.errorMessage() != null && r.errorMessage().contains(String.valueOf(PROBE_TIMEOUT_MS));

        Map<String, Object> m = new LinkedHashMap<>();
        m.put("ok", ok);
        m.put("timeoutMs", PROBE_TIMEOUT_MS);
        m.put("elapsedMs", elapsedMs);
        m.put("outcome", r.outcome());
        m.put("errorClass", r.errorClass());
        m.put("errorMessage", cfg.redact(r.errorMessage()));
        m.put("httpStatus", r.httpStatus());
        m.put("clientError", r.clientError());
        m.put("server", "127.0.0.1 黑洞 TCP（accept 后不响应）");
        checks.put("realTimeout", m);

        String marker = "PROBE_TIMEOUT_CONFIRMED: timeoutMs=" + PROBE_TIMEOUT_MS + " elapsedMs=" + elapsedMs
                + " outcome=" + r.outcome() + " errorClass=" + r.errorClass();
        if (ok) System.out.println(marker);
        assertTrue(ok, "真实超时探针未达预期：" + Json.write(m));
    }

    private String redisCommand(String... args) {
        StringBuilder sb = new StringBuilder();
        sb.append('*').append(args.length).append("\r\n");
        for (String a : args) {
            byte[] b = a.getBytes(StandardCharsets.UTF_8);
            sb.append('$').append(b.length).append("\r\n").append(a).append("\r\n");
        }
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(cfg.redisHost, cfg.redisPort), 2000);
            socket.setSoTimeout(3000);
            OutputStream os = socket.getOutputStream();
            os.write(sb.toString().getBytes(StandardCharsets.UTF_8));
            os.flush();
            InputStream in = socket.getInputStream();
            ByteArrayOutputStream bo = new ByteArrayOutputStream();
            int b;
            while ((b = in.read()) != -1) {
                bo.write(b);
                if (b == '\n') break;
            }
            return bo.toString(StandardCharsets.UTF_8).trim();
        } catch (Exception e) {
            return "ERR:" + e.getClass().getSimpleName() + ":" + e.getMessage();
        }
    }
}
