package qa;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 将 report 数据渲染为自包含 report.html（内联 CSS，无外部资源，仅展示脱敏后的匿名角色与聚合结果）。
 * 输出结构与字段与重构前的 ReportWriter.buildHtml 保持一致。
 */
final class HtmlRenderer {

    private HtmlRenderer() {
    }

    static String render(QaConfig cfg, Map<String, Object> report) {
        @SuppressWarnings("unchecked")
        Map<String, Object> summary = (Map<String, Object>) report.get("summary");
        @SuppressWarnings("unchecked")
        Map<String, Object> latency = (Map<String, Object>) report.get("latency");
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> scenarioList = (List<Map<String, Object>>) report.get("scenarios");
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> attempts = (List<Map<String, Object>>) report.get("attempts");
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> ledger = (List<Map<String, Object>>) report.get("ledgerRows");
        @SuppressWarnings("unchecked")
        List<Map<String, Object>> relay = (List<Map<String, Object>>) report.get("relayEvents");

        StringBuilder h = new StringBuilder();
        h.append("<!DOCTYPE html><html lang=\"zh-CN\"><head><meta charset=\"utf-8\">")
                .append("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">")
                .append("<title>班线预订可靠性测试报告 · ").append(esc(cfg.runId)).append("</title>")
                .append("<style>")
                .append(":root{--ink:#17212b;--muted:#5b6875;--line:#dde3ea;--bg:#f4f6f9;--card:#fff;--brand:#1d4e6b;--ok:#1a7f4b;--bad:#b3261e;--warn:#9a6700}")
                .append("*{box-sizing:border-box}body{margin:0;font-family:'Segoe UI','Microsoft YaHei',system-ui,sans-serif;background:var(--bg);color:var(--ink);line-height:1.55}")
                .append("header{background:linear-gradient(120deg,#12354b,#1d4e6b 55%,#2c6e8f);color:#fff;padding:28px 36px}")
                .append("header h1{margin:0 0 6px;font-size:24px;letter-spacing:.5px}header .sub{opacity:.86;font-size:13px}")
                .append("main{max-width:1240px;margin:0 auto;padding:22px 24px 60px}")
                .append(".cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(160px,1fr));gap:12px;margin:16px 0 22px}")
                .append(".card{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}")
                .append(".card .k{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.6px}")
                .append(".card .v{font-size:26px;font-weight:700;margin-top:4px}.card .v.ok{color:var(--ok)}.card .v.bad{color:var(--bad)}")
                .append("section{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:18px 20px;margin-bottom:18px}")
                .append("h2{font-size:17px;margin:0 0 12px;padding-bottom:8px;border-bottom:2px solid #e8eef4}")
                .append("h3{font-size:14px;margin:16px 0 8px;color:var(--brand)}")
                .append("table{width:100%;border-collapse:collapse;font-size:12.5px;margin:8px 0 14px}")
                .append("th{background:#eef3f8;text-align:left;padding:7px 9px;border:1px solid var(--line);font-weight:600;color:#243b4d;white-space:nowrap}")
                .append("td{padding:6px 9px;border:1px solid var(--line);vertical-align:top}")
                .append("tr:nth-child(even) td{background:#fafbfd}")
                .append(".pill{display:inline-block;padding:1px 9px;border-radius:999px;font-size:11.5px;font-weight:600}")
                .append(".pill.ok{background:#e3f3ea;color:var(--ok)}.pill.bad{background:#fbe6e4;color:var(--bad)}.pill.mute{background:#edf0f4;color:var(--muted)}")
                .append(".mono{font-family:Consolas,'Cascadia Mono',monospace;font-size:11.5px}")
                .append(".muted{color:var(--muted);font-size:12px}.note{font-size:12px;color:var(--muted);margin:6px 0}")
                .append(".scenario{border:1px solid var(--line);border-left:4px solid var(--ok);border-radius:10px;padding:14px 16px;margin:12px 0}")
                .append(".scenario.fail{border-left-color:var(--bad)}.scenario h4{margin:0 0 8px;font-size:14.5px}")
                .append(".kv{display:grid;grid-template-columns:repeat(auto-fit,minmax(230px,1fr));gap:4px 18px;font-size:12.5px;margin:6px 0}")
                .append(".kv b{color:#31485c;font-weight:600}")
                .append(".scroll{overflow-x:auto}footer{text-align:center;color:var(--muted);font-size:12px;margin-top:26px}")
                .append("</style></head><body>");

        h.append("<header><h1>班线预订可靠性测试报告</h1><div class=\"sub\">runId=<b>").append(esc(cfg.runId))
                .append("</b> · suite=<b>").append(esc(cfg.suite)).append("</b> · 生成时间=").append(esc(String.valueOf(report.get("generatedAt"))))
                .append(" · 后端=").append(esc(cfg.apiBase)).append(" · 转发器=").append(esc(cfg.relayBase)).append("</div></header><main>");

        // summary cards
        int total = num(summary.get("scenariosTotal"));
        int passed = num(summary.get("scenariosPassed"));
        int failed = num(summary.get("scenariosFailed"));
        h.append("<div class=\"cards\">");
        card(h, "场景通过", passed + " / " + total, failed == 0 && total > 0);
        card(h, "有效轮次", "K03=" + num(summary.get("k03ValidRounds")) + " · K07=" + num(summary.get("k07ValidTriggers")), true);
        card(h, "HTTP 尝试", String.valueOf(num(summary.get("attemptsTotal"))), true);
        card(h, "成功响应 / 新增有效记录", num(summary.get("successResponses")) + " / " + num(summary.get("dbNewRowsTotal")), true);
        card(h, "违反不变量", String.valueOf(num(summary.get("invariantViolations"))), num(summary.get("invariantViolations")) == 0);
        @SuppressWarnings("unchecked")
        Map<String, Object> normal = (Map<String, Object>) ((Map<String, Object>) latency.get("groups")).get("normal");
        card(h, "正常响应延时 P50 / P95 (ms)", fmt(normal.get("medianMs")) + " / " + fmt(normal.get("p95Ms")) + " (n=" + num(normal.get("n")) + ")", true);
        h.append("</div>");

        // 说明
        h.append("<section><h2>判定口径与证据</h2>")
                .append("<p class=\"note\">业务成功响应只用于检查身份/可见性，数据库事实以独立只读连接上的已提交快照为准（READ ONLY + REPEATABLE READ；每条查询参数化，不复用驱动会话）。")
                .append("缺失证据（只读对账失败/班次不存在/初值或终值缺失/无尝试记录）一律按 R00 拦截，不会出现“空集通过”。</p>")
                .append("<p class=\"note\">延时采用最近秩（nearest-rank）算法：样本升序，中位数取 rank(0.5)、P95 取 rank(0.95)，秩=ceil(p×n)；故障组单独列出；本报告只反映本次本地演练，不推算生产吞吐或 SLA。</p>")
                .append("<p class=\"note\">证据文件：<span class=\"mono\">attempts.jsonl</span>（逐次请求）、<span class=\"mono\">ledger.csv</span>（逐轮对账）、<span class=\"mono\">rounds/*.json</span>（逐轮快照与判定）、<span class=\"mono\">relay-events.jsonl</span>（转发器事件）、<span class=\"mono\">ledger-explain.txt</span>（对账 SQL 与 EXPLAIN）。</p></section>");

        // 场景总览
        h.append("<section><h2>场景总览</h2><div class=\"scroll\"><table><tr><th>用例</th><th>标题</th><th>结果</th><th>轮次</th><th>违反规则</th></tr>");
        for (Map<String, Object> s : scenarioList) {
            String cid = String.valueOf(s.get("caseId"));
            boolean ok = Boolean.TRUE.equals(s.get("passed"));
            h.append("<tr><td class=\"mono\">").append(esc(cid)).append("</td><td>").append(esc(ReportWriter.CASE_TITLES.getOrDefault(cid, "")))
                    .append("</td><td>").append(ok ? "<span class=\"pill ok\">PASS</span>" : "<span class=\"pill bad\">FAIL</span>")
                    .append("</td><td>").append(esc(String.valueOf(s.getOrDefault("roundsSummary", s.getOrDefault("rounds", "-")))))
                    .append("</td><td class=\"mono\">").append(esc(String.valueOf(s.getOrDefault("violationRules", ""))))
                    .append("</td></tr>");
        }
        h.append("</table></div></section>");

        // 场景详情
        for (Map<String, Object> s : scenarioList) {
            String cid = String.valueOf(s.get("caseId"));
            boolean ok = Boolean.TRUE.equals(s.get("passed"));
            h.append("<section class=\"scenario").append(ok ? "" : " fail").append("\"><h4>").append(esc(cid)).append(" · ")
                    .append(esc(ReportWriter.CASE_TITLES.getOrDefault(cid, ""))).append(" ")
                    .append(ok ? "<span class=\"pill ok\">PASS</span>" : "<span class=\"pill bad\">FAIL</span>").append("</h4>");
            if (s.get("description") != null) {
                h.append("<p class=\"note\">").append(esc(String.valueOf(s.get("description")))).append("</p>");
            }
            h.append("<div class=\"kv\">");
            for (Map.Entry<String, Object> e : s.entrySet()) {
                if (Set.of("caseId", "passed", "description", "violations", "attempts", "notes", "title").contains(e.getKey())) continue;
                if (e.getValue() instanceof Map || e.getValue() instanceof List) continue;
                h.append("<div><b>").append(esc(e.getKey())).append(":</b> ").append(esc(String.valueOf(e.getValue()))).append("</div>");
            }
            h.append("</div>");
            @SuppressWarnings("unchecked")
            List<Object> viol = (List<Object>) s.get("violations");
            if (viol != null && !viol.isEmpty()) {
                h.append("<h3>判定违规</h3><table><tr><th>规则</th><th>说明</th></tr>");
                for (Object o : viol) {
                    if (o instanceof Map) {
                        Map<?, ?> vm = (Map<?, ?>) o;
                        h.append("<tr><td class=\"mono\">").append(esc(String.valueOf(vm.get("ruleId")))).append("</td><td>")
                                .append(esc(String.valueOf(vm.get("message")))).append("</td></tr>");
                    } else {
                        h.append("<tr><td colspan=\"2\">").append(esc(String.valueOf(o))).append("</td></tr>");
                    }
                }
                h.append("</table>");
            }
            if (s.get("notes") != null) {
                h.append("<h3>备注</h3><p class=\"note\">").append(esc(String.valueOf(s.get("notes")))).append("</p>");
            }
            // 该用例 attempts
            List<Map<String, Object>> ca = new ArrayList<>();
            for (Map<String, Object> a : attempts) if (cid.equals(String.valueOf(a.get("caseId")))) ca.add(a);
            if (!ca.isEmpty()) {
                h.append("<h3>尝试记录（").append(ca.size()).append(" 次）</h3><div class=\"scroll\"><table><tr><th>轮</th><th>#</th><th>角色</th><th>阶段</th><th>通道</th><th>HTTP</th><th>code</th><th>结果</th><th>余座</th><th>预订 ID</th><th>毫秒</th><th>备注</th></tr>");
                for (Map<String, Object> a : ca) {
                    String outcome = String.valueOf(a.get("outcome"));
                    String cls = Set.of("SUCCESS", "SOLD_OUT", "BUSINESS_REJECT", "UNAUTHENTICATED", "NOT_FOUND").contains(outcome) ? "mute" : "bad";
                    if ("SUCCESS".equals(outcome)) cls = "ok";
                    h.append("<tr><td>").append(esc(String.valueOf(a.get("round")))).append("</td><td>").append(esc(String.valueOf(a.get("attempt"))))
                            .append("</td><td>").append(esc(String.valueOf(a.get("role")))).append("</td><td>").append(esc(String.valueOf(a.get("phase"))))
                            .append("</td><td>").append(esc(String.valueOf(a.get("via"))))
                            .append("</td><td>").append(esc(String.valueOf(a.get("httpStatus")))).append("</td><td>").append(esc(String.valueOf(a.get("businessCode"))))
                            .append("</td><td><span class=\"pill ").append(cls).append("\">").append(esc(outcome)).append("</span></td>")
                            .append("<td>").append(esc(String.valueOf(a.get("remaining")))).append("</td><td class=\"mono\">").append(esc(String.valueOf(a.get("reservationId"))))
                            .append("</td><td>").append(esc(String.valueOf(a.get("durationMs")))).append("</td><td class=\"mono\">")
                            .append(esc(nonNull(a.get("relayEvent"), a.get("errorMessage") == null ? "" : a.get("errorMessage")))).append("</td></tr>");
                }
                h.append("</table></div>");
            }
            h.append("</section>");
        }

        // K11 合成判定
        for (Map<String, Object> s : scenarioList) {
            if (!"K11".equals(String.valueOf(s.get("caseId")))) continue;
            Object k11 = s.get("k11");
            if (k11 instanceof Map) {
                @SuppressWarnings("unchecked")
                Map<String, Object> km = (Map<String, Object>) k11;
                h.append("<section><h2>K11 判定器自检（四类坏快照）</h2>");
                h.append("<p class=\"note\">判定器为纯函数；用合成坏快照直接调用 <span class=\"mono\">Oracle.evaluate</span>，不写真实表，只断言预期规则 ID 出现。</p>");
                Object cases = km.get("cases");
                if (cases instanceof List) {
                    h.append("<div class=\"scroll\"><table><tr><th>坏快照</th><th>期望规则</th><th>实际规则</th><th>是否拒绝</th><th>说明</th></tr>");
                    for (Object o : (List<?>) cases) {
                        if (!(o instanceof Map)) continue;
                        Map<?, ?> cm = (Map<?, ?>) o;
                        boolean rejected = Boolean.TRUE.equals(cm.get("rejected"));
                        h.append("<tr><td>").append(esc(String.valueOf(cm.get("name"))))
                                .append("</td><td class=\"mono\">").append(esc(String.valueOf(cm.get("expectedRule"))))
                                .append("</td><td class=\"mono\">").append(esc(String.valueOf(cm.get("actualRules"))))
                                .append("</td><td>").append(rejected ? "<span class=\"pill ok\">已拒绝</span>" : "<span class=\"pill bad\">未拒绝</span>")
                                .append("</td><td>").append(esc(String.valueOf(cm.get("message")))).append("</td></tr>");
                    }
                    h.append("</table></div>");
                }
                h.append("<div class=\"kv\">");
                for (Map.Entry<String, Object> e : km.entrySet()) {
                    if (e.getValue() instanceof Map || e.getValue() instanceof List) continue;
                    h.append("<div><b>").append(esc(e.getKey())).append(":</b> ").append(esc(String.valueOf(e.getValue()))).append("</div>");
                }
                h.append("</div></section>");
            }
        }

        // 延时
        h.append("<section><h2>延时统计（最近秩算法）</h2><p class=\"note\">").append(esc(String.valueOf(latency.get("algorithm")))).append("</p>")
                .append("<p class=\"note\">").append(esc(String.valueOf(latency.get("faultGroup")))).append("</p>")
                .append("<div class=\"scroll\"><table><tr><th>分组</th><th>n</th><th>中位数 ms</th><th>P95 ms</th><th>最小</th><th>最大</th><th>均值</th><th>中位秩</th><th>P95秩</th></tr>");
        @SuppressWarnings("unchecked")
        Map<String, Object> groups = (Map<String, Object>) latency.get("groups");
        for (Map.Entry<String, Object> e : groups.entrySet()) {
            @SuppressWarnings("unchecked")
            Map<String, Object> st = (Map<String, Object>) e.getValue();
            h.append("<tr><td class=\"mono\">").append(esc(e.getKey())).append("</td><td>").append(esc(String.valueOf(st.get("n"))))
                    .append("</td><td>").append(esc(fmt(st.get("medianMs")))).append("</td><td>").append(esc(fmt(st.get("p95Ms"))))
                    .append("</td><td>").append(esc(fmt(st.get("minMs")))).append("</td><td>").append(esc(fmt(st.get("maxMs"))))
                    .append("</td><td>").append(esc(fmt(st.get("meanMs")))).append("</td><td>").append(esc(fmt(st.get("medianRank"))))
                    .append("</td><td>").append(esc(fmt(st.get("p95Rank")))).append("</td></tr>");
        }
        h.append("</table></div><p class=\"note\">").append(esc(String.valueOf(latency.get("throughputNote")))).append("</p></section>");

        // 对账表
        h.append("<section><h2>逐轮对账（ledger.csv 摘要）</h2><div class=\"scroll\"><table><tr><th>用例</th><th>轮</th><th>班次</th><th>初余座</th><th>新增</th><th>终余座</th><th>守恒</th><th>获胜者</th><th>成功响应</th><th>轮次文件</th><th>判定</th></tr>");
        for (Map<String, Object> r : ledger) {
            boolean ok = Boolean.TRUE.equals(r.get("verdictOk"));
            boolean cons = Boolean.TRUE.equals(r.get("conservationOk"));
            h.append("<tr><td class=\"mono\">").append(esc(String.valueOf(r.get("caseId")))).append("</td><td>").append(esc(String.valueOf(r.get("round"))))
                    .append("</td><td class=\"mono\">").append(esc(String.valueOf(r.get("scheduleId")))).append("</td><td>").append(esc(String.valueOf(r.get("initialRemaining"))))
                    .append("</td><td>").append(esc(String.valueOf(r.get("newRows")))).append("</td><td>").append(esc(String.valueOf(r.get("finalRemaining"))))
                    .append("</td><td>").append(cons ? "<span class=\"pill ok\">守恒</span>" : "<span class=\"pill bad\">破坏</span>")
                    .append("</td><td>").append(esc(String.valueOf(r.get("distinctWinners")))).append("</td><td>").append(esc(String.valueOf(r.get("successResponses"))))
                    .append("</td><td class=\"mono\">").append(esc(String.valueOf(r.get("roundFile")))).append("</td><td>")
                    .append(ok ? "<span class=\"pill ok\">PASS</span>" : "<span class=\"pill bad\">FAIL</span>").append("</td></tr>");
        }
        h.append("</table></div><p class=\"note\">完整列见 evidence/ledger.csv；逐轮快照见 rounds/*.json。</p></section>");

        // relay events
        if (!relay.isEmpty()) {
            h.append("<section><h2>转发器事件（relay-events.jsonl 摘要）</h2><div class=\"scroll\"><table><tr><th>用例</th><th>轮</th><th>#</th><th>事件</th><th>角色</th><th>班次</th><th>上游状态</th><th>预订 ID</th><th>提交已确认</th><th>毫秒</th><th>说明</th></tr>");
            for (Map<String, Object> e : relay) {
                h.append("<tr><td class=\"mono\">").append(esc(String.valueOf(e.get("caseId")))).append("</td><td>").append(esc(String.valueOf(e.get("round"))))
                        .append("</td><td>").append(esc(String.valueOf(e.get("seq")))).append("</td><td class=\"mono\">").append(esc(String.valueOf(e.get("event"))))
                        .append("</td><td>").append(esc(String.valueOf(e.get("role")))).append("</td><td class=\"mono\">").append(esc(String.valueOf(e.get("scheduleId"))))
                        .append("</td><td>").append(esc(String.valueOf(e.get("upstreamHttpStatus")))).append("</td><td class=\"mono\">").append(esc(String.valueOf(e.get("reservationId"))))
                        .append("</td><td>").append(esc(String.valueOf(e.get("commitObserved")))).append("</td><td>").append(esc(fmt(e.get("latencyMs"))))
                        .append("</td><td>").append(esc(String.valueOf(e.get("detail")))).append("</td></tr>");
            }
            h.append("</table></div></section>");
        }

        // 脱敏自检
        @SuppressWarnings("unchecked")
        Map<String, Object> scan = (Map<String, Object>) report.get("redactionScan");
        h.append("<section><h2>脱敏自检</h2><div class=\"kv\"><div><b>结果:</b> ")
                .append(Boolean.TRUE.equals(scan.get("ok")) ? "<span class=\"pill ok\">通过</span>" : "<span class=\"pill bad\">发现疑似凭据</span>")
                .append("</div><div><b>扫描文件数:</b> ").append(esc(String.valueOf(scan.get("filesScanned"))))
                .append("</div><div><b>检查模式:</b> ").append(esc(String.valueOf(scan.get("patterns"))))
                .append("</div><div><b>发现:</b> ").append(esc(String.valueOf(scan.get("findings")))).append("</div></div>")
                .append("<p class=\"note\">报告只含匿名角色 A/B、班次/预订 ID、状态码与脱敏错误摘要；不含手机号、密码、令牌、Authorization 头或 Cookie。</p></section>");

        h.append("<footer>reservation-qa · Karate 1.5.1 + JUnit 5 · 本报告由测试进程生成，证据文件位于 runDir/reports/").append(esc(cfg.runId)).append("/</footer>");
        h.append("</main></body></html>");
        return h.toString();
    }

    private static int num(Object o) {
        return o instanceof Number ? ((Number) o).intValue() : 0;
    }

    private static void card(StringBuilder h, String k, String v, boolean ok) {
        h.append("<div class=\"card\"><div class=\"k\">").append(esc(k)).append("</div><div class=\"v ").append(ok ? "ok" : "bad").append("\">")
                .append(esc(v)).append("</div></div>");
    }

    private static String fmt(Object o) {
        if (o == null) return "-";
        if (o instanceof Number) {
            double d = ((Number) o).doubleValue();
            if (d == Math.rint(d)) return String.valueOf((long) d);
            return String.valueOf(Math.round(d * 100.0) / 100.0);
        }
        return String.valueOf(o);
    }

    private static String nonNull(Object... vals) {
        for (Object v : vals) {
            if (v != null && !String.valueOf(v).isEmpty() && !"null".equals(String.valueOf(v))) return String.valueOf(v);
        }
        return "";
    }

    private static String esc(String s) {
        if (s == null) return "";
        return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("\"", "&quot;").replace("'", "&#39;");
    }
}
