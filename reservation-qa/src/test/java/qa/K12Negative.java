package qa;

import com.sun.net.httpserver.HttpServer;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** K12 负向自测入口（每类独立子进程，必须失败且留痕）。 */
final class K12Negative {

    private final ScenarioSupport s;

    K12Negative(ScenarioSupport s) {
        this.s = s;
    }

    void run(String kind) {
        switch (kind == null ? "" : kind) {
            case "ledger-disconnect": negativeLedgerDisconnect(); break;
            case "empty-label": negativeEmptyLabel(); break;
            case "upstream-500": negativeUpstream500(); break;
            case "rate-limit": negativeRateLimit(); break;
            default: throw new QaFailure("QA_CONFIG_INVALID", "未知负向类型: " + kind);
        }
    }

    private void negativeLedgerDisconnect() {
        try {
            LedgerReader.LedgerData data = s.ledger.snapshotOnBrokenConnection(1L);
            notRejected("ledger-disconnect", "断开只读连接未被拒绝，意外返回 schedule=" + (data == null ? "null" : data.schedule()));
        } catch (LedgerReader.LedgerReadException e) {
            confirmRejected("ledger-disconnect", "K12_LEDGER_READ_FAILED", "只读对账断连被拒绝: " + e.getMessage());
        } catch (RuntimeException e) {
            confirmRejected("ledger-disconnect", "K12_LEDGER_READ_FAILED", "只读对账断连被拒绝: " + e.getClass().getSimpleName() + ": " + e.getMessage());
        }
    }

    private void negativeEmptyLabel() {
        boolean reportRejected = false;
        String reportDetail = "";
        try {
            // 每次探针使用唯一子目录：同一 RunId 下 full 与 selftest 的 negative-empty-label 可各自独立运行；
            // 旧探针目录保留不覆盖，仍能从日志/退出码/规则标记核对"空标签被拒绝"。
            ReportWriter rw = new ReportWriter(s.cfg, s.cfg.reportDir.resolve("probe-" + System.currentTimeMillis()));
            Map<String, Object> rm = new LinkedHashMap<>();
            rm.put("caseId", "K12");
            rm.put("round", 1);
            Map<String, Object> labels = new LinkedHashMap<>();
            labels.put("7001", "");
            Map<String, Object> snap = new LinkedHashMap<>();
            snap.put("userLabels", labels);
            rm.put("snapshot", snap);
            rw.recordRound("K12", rm);
            reportDetail = "空角色标签被写入证据（未拒绝）";
        } catch (BlankLabelException e) {
            reportRejected = BlankLabelException.CODE.equals(e.code);
            reportDetail = "证据写入拒绝: " + e.getMessage();
        }
        Snapshot bad = K11SelfCheck.k11Base();
        bad.userLabels = new LinkedHashMap<>();
        bad.userLabels.put(7001L, "");
        Oracle.Verdict v = Oracle.evaluate(bad);
        boolean oracleRejected = !v.ok() && v.ruleIds().contains("R19_EMPTY_ROLE_LABEL");
        boolean oracleMentionsCode = false;
        for (Oracle.Violation x : v.violations()) {
            if (x.message() != null && x.message().contains("K12_EMPTY_LABEL")) oracleMentionsCode = true;
        }
        if (reportRejected && oracleRejected && oracleMentionsCode) {
            confirmRejected("empty-label", "K12_EMPTY_LABEL",
                    "空角色标签被拒绝；" + reportDetail + "；Oracle 规则=" + v.ruleIds());
        }
        notRejected("empty-label", "reportRejected=" + reportRejected + " oracleRejected=" + oracleRejected
                + " oracleMentionsCode=" + oracleMentionsCode + " detail=" + reportDetail + " rules=" + v.ruleIds());
    }

    private void negativeUpstream500() {
        HttpServer server = null;
        try {
            server = HttpServer.create(new InetSocketAddress("127.0.0.1", 0), 0);
            server.createContext("/api/bus-line/reserve", exchange -> {
                byte[] body = "{\"code\":500,\"message\":\"stub upstream failure\",\"data\":null}".getBytes(StandardCharsets.UTF_8);
                exchange.getResponseHeaders().add("Content-Type", "application/json");
                exchange.sendResponseHeaders(500, body.length);
                try (OutputStream os = exchange.getResponseBody()) {
                    os.write(body);
                }
            });
            server.start();
            String base = "http://127.0.0.1:" + server.getAddress().getPort();
            ApiClient stubApi = new ApiClient(s.cfg);
            ApiClient.ApiResponse resp = stubApi.reserve(base, "stub-token", 1L);
            boolean classified = "UPSTREAM_ERROR".equals(resp.outcome()) && resp.httpStatus() == 500;

            Snapshot bad = K11SelfCheck.k11Base();
            bad.attempts = new ArrayList<>(List.of(K11SelfCheck.makeAttempt("A", "reserve", resp.outcome(), resp.httpStatus(),
                    resp.businessCode(), null, false, false)));
            bad.rows = new ArrayList<>();
            bad.ticketCount = 1;
            bad.initialRemaining = 1;
            bad.initialExistingRows = 0;
            bad.finalRemaining = 1;
            bad.expectedWinnerCount = 0;
            Oracle.Verdict v = Oracle.evaluate(bad);
            boolean oracleRejected = !v.ok() && v.ruleIds().contains("R18_UNEXPECTED_ATTEMPT");
            if (classified && oracleRejected) {
                confirmRejected("upstream-500", "K12_UPSTREAM_FAILURE",
                        "上游 500 被分类为 " + resp.outcome() + " 且被 Oracle 拒绝；规则=" + v.ruleIds());
            }
            notRejected("upstream-500", "classified=" + classified + " outcome=" + resp.outcome()
                    + " http=" + resp.httpStatus() + " oracleRejected=" + oracleRejected + " rules=" + v.ruleIds());
        } catch (java.io.IOException e) {
            throw new QaFailure("K12_STUB_FAILED", "本地 500 桩启动失败: " + e.getMessage(), e);
        } finally {
            if (server != null) server.stop(0);
        }
    }

    private void negativeRateLimit() {
        String ip = "127.0.0.1";
        String key = "rate:limit:" + ip;
        String seedResp = redisCommand("SET", key, "9999");
        try {
            if (!seedResp.startsWith("+OK")) {
                notRejected("rate-limit", "预置限流计数失败: " + seedResp);
            }
            ApiClient.ApiResponse resp = s.api.raw("GET", s.cfg.apiBase, "/api/bus-line/list", null, null);
            boolean rejected = resp.httpStatus() == 429 && resp.businessCode() != null && resp.businessCode() == 9002;
            if (rejected) {
                confirmRejected("rate-limit", "K12_RATE_LIMITED",
                        "预置 " + key + "=9999 后请求触发 IP 限流 429/9002（outcome=" + resp.outcome() + "）");
            }
            notRejected("rate-limit", "预置 " + key + " 后请求未被 429/9002 拒绝: status=" + resp.httpStatus()
                    + " code=" + resp.businessCode() + " outcome=" + resp.outcome());
        } finally {
            redisCommand("DEL", key);
        }
    }

    private String redisCommand(String... args) {
        StringBuilder sb = new StringBuilder();
        sb.append('*').append(args.length).append("\r\n");
        for (String a : args) {
            byte[] b = a.getBytes(StandardCharsets.UTF_8);
            sb.append('$').append(b.length).append("\r\n").append(a).append("\r\n");
        }
        try (Socket socket = new Socket()) {
            socket.connect(new InetSocketAddress(s.cfg.redisHost, s.cfg.redisPort), 2000);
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

    private void confirmRejected(String kind, String reasonCode, String detail) {
        String line = "K12_NEGATIVE_CONFIRMED:" + kind + " | " + reasonCode + " | " + s.cfg.redact(detail);
        System.out.println(line);
        throw new QaFailure(reasonCode, line);
    }

    private void notRejected(String kind, String detail) {
        String line = "K12_NOT_REJECTED:" + kind + " | " + s.cfg.redact(detail);
        System.out.println(line);
        throw new QaFailure("K12_NOT_REJECTED", line);
    }
}
