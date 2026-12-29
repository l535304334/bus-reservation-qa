package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;

/**
 * 判定器：只读快照的纯函数。业务成功响应只用于检查身份/可见性，不决定数据库事实。
 * 缺失证据（读不到初值/只读对账失败/无尝试记录）一律拦截，不允许"空集通过"。
 */
public final class Oracle {

    public static final Map<String, String> RULES = new LinkedHashMap<>();

    static {
        RULES.put("R00_EVIDENCE_INCOMPLETE", "证据不完整：只读对账失败/班次不存在/初始或最终余座缺失/无尝试记录");
        RULES.put("R01_SOLD_SEAT_CONSERVATION", "售出座位守恒：初始余座 - 新增有效记录数 == 最终余座");
        RULES.put("R02_INITIAL_STATE_INCONSISTENT", "初始状态自洽：总座位 - 初始有效记录数 == 初始余座");
        RULES.put("R03_SINGLE_RESERVATION_PER_PASSENGER", "同一乘客同一班次至多一条有效记录");
        RULES.put("R04_WINNER_COUNT", "成功响应覆盖的角色数符合预期（单座唯一获胜者/双座两名获胜者）");
        RULES.put("R05_SUCCESS_IDENTITY", "每个成功响应返回的预订 ID 都必须对应一条有效记录");
        RULES.put("R06_CROSS_USER_VISIBILITY", "本人可见自己的 ID，他人不可见他人 ID（详情与历史）");
        RULES.put("R07_OWN_HISTORY_VISIBLE", "有预订的乘客在历史/详情中必须能看到自己的 ID");
        RULES.put("R08_HISTORY_STATUS", "历史状态反映真实可预订性（正常可订=1，停运=0）");
        RULES.put("R09_RETIRED_SCHEDULE_VISIBLE", "停运班次不得仍作为可预订班次出现在详情中");
        RULES.put("R10_DEPART_TIME_CHANGED", "历史记录的出发时刻保持原值");
        RULES.put("R11_OVERBOOKING", "新增有效记录数不得超过初始余座");
        RULES.put("R12_OVER_REMAINING", "最终余座不得与总座位减有效记录数不符");
        RULES.put("R13_ZERO_WRITE_ACCEPTED", "预期零写入的动作不得改变有效预订集合");
        RULES.put("R14_DUPLICATE_RESERVATION_ID", "同一乘客的成功重试必须返回同一预订 ID");
        RULES.put("R16_UNEXPECTED_SUCCESS", "预期零写入的动作不得出现成功响应");
        RULES.put("R17_OBSERVATION_FAILED", "查询观察调用失败或被跳过");
        RULES.put("R18_UNEXPECTED_ATTEMPT", "尝试结果不符合预期（错误被当成功/售罄，或出现限流/超时/异常）");
        RULES.put("R19_EMPTY_ROLE_LABEL", "匿名角色标签不得为空（拒绝在证据归属不明时给出结论；K12_EMPTY_LABEL）");
    }

    public record Violation(String ruleId, String message) {
        public Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("ruleId", ruleId);
            m.put("message", message);
            return m;
        }
    }

    public record Verdict(boolean ok, List<Violation> violations) {
        public List<String> ruleIds() {
            Set<String> ids = new LinkedHashSet<>();
            for (Violation v : violations) ids.add(v.ruleId);
            return new ArrayList<>(ids);
        }

        public Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("ok", ok);
            List<Map<String, Object>> list = new ArrayList<>();
            for (Violation v : violations) list.add(v.toMap());
            m.put("violations", list);
            m.put("ruleIds", ruleIds());
            return m;
        }
    }

    private Oracle() {
    }

    public static Verdict evaluate(Snapshot s) {
        List<Violation> v = new ArrayList<>();
        if (s == null) {
            v.add(new Violation("R00_EVIDENCE_INCOMPLETE", "快照为空"));
            return new Verdict(false, v);
        }
        // ---- 证据完整性 ----
        List<String> missing = new ArrayList<>();
        if (!s.ledgerReadOk) missing.add("只读对账失败");
        if (!s.scheduleFound) missing.add("班次不存在");
        if (!s.attemptsPresent || s.attempts == null || s.attempts.isEmpty()) missing.add("无客户端尝试记录");
        if (s.rows == null) missing.add("无有效预订行读数");
        if (s.ticketCount == null) missing.add("总座位缺失");
        if (s.initialRemaining == null) missing.add("初始余座缺失");
        if (s.initialExistingRows == null) missing.add("初始有效记录数缺失");
        if (s.finalRemaining == null) missing.add("最终余座缺失");
        if (!missing.isEmpty()) {
            v.add(new Violation("R00_EVIDENCE_INCOMPLETE", "证据不完整，拒绝出结论: " + String.join("、", missing)));
            return new Verdict(false, v);
        }
        // ---- 匿名标签完整性（K12_EMPTY_LABEL）----
        if (s.userLabels == null) {
            v.add(new Violation("R19_EMPTY_ROLE_LABEL", "K12_EMPTY_LABEL: 角色匿名标签映射缺失"));
        } else {
            for (Map.Entry<Long, String> e : s.userLabels.entrySet()) {
                if (e.getValue() == null || e.getValue().isBlank()) {
                    v.add(new Violation("R19_EMPTY_ROLE_LABEL", "K12_EMPTY_LABEL: 角色标签为空 userId=" + e.getKey()));
                }
            }
            for (Snapshot.Row r : s.rows) {
                String label = s.userLabels.get(r.userId);
                if (label == null || label.isBlank()) {
                    v.add(new Violation("R19_EMPTY_ROLE_LABEL", "K12_EMPTY_LABEL: 有效记录归属标签缺失/为空 userId=" + r.userId));
                }
            }
        }
        List<Snapshot.Row> rows = s.rows;
        List<Snapshot.Attempt> attempts = s.attempts;
        int initialExisting = s.initialExistingRows;
        int newRows = rows.size() - initialExisting;
        if (newRows < 0) newRows = 0;

        // ---- 初始/最终守恒 ----
        if (s.ticketCount - initialExisting != s.initialRemaining) {
            v.add(new Violation("R02_INITIAL_STATE_INCONSISTENT",
                    "ticketCount=" + s.ticketCount + " initialExistingRows=" + initialExisting + " initialRemaining=" + s.initialRemaining));
        }
        int expectedFinal = s.initialRemaining - newRows;
        if (s.finalRemaining != expectedFinal) {
            v.add(new Violation("R01_SOLD_SEAT_CONSERVATION",
                    "初始余座=" + s.initialRemaining + " 新增有效记录=" + newRows + " 期望最终余座=" + expectedFinal + " 实际=" + s.finalRemaining));
        }
        int expectedFromCapacity = s.ticketCount - rows.size();
        if (s.finalRemaining != expectedFromCapacity) {
            v.add(new Violation("R12_OVER_REMAINING",
                    "总座位=" + s.ticketCount + " 有效记录=" + rows.size() + " 期望余座=" + expectedFromCapacity + " 实际=" + s.finalRemaining));
        }
        if (newRows > s.initialRemaining || rows.size() > s.ticketCount) {
            v.add(new Violation("R11_OVERBOOKING",
                    "初始余座=" + s.initialRemaining + " 新增有效记录=" + newRows + " 总座位=" + s.ticketCount + " 有效记录=" + rows.size()));
        }

        // ---- 每乘客至多一条 ----
        Map<String, List<Snapshot.Row>> byOwner = new LinkedHashMap<>();
        for (Snapshot.Row r : rows) {
            byOwner.computeIfAbsent(owner(s, r), k -> new ArrayList<>()).add(r);
        }
        for (Map.Entry<String, List<Snapshot.Row>> e : byOwner.entrySet()) {
            if (e.getValue().size() > 1) {
                List<Long> ids = new ArrayList<>();
                for (Snapshot.Row r : e.getValue()) ids.add(r.id);
                v.add(new Violation("R03_SINGLE_RESERVATION_PER_PASSENGER", "乘客 " + e.getKey() + " 存在多条有效记录 ids=" + ids));
            }
        }

        // ---- 成功响应集合 ----
        Set<String> successRoles = new LinkedHashSet<>();
        Map<String, Set<Long>> idsByRole = new LinkedHashMap<>();
        int successCount = 0;
        for (Snapshot.Attempt a : attempts) {
            if (isAdmin(a.role)) continue;
            if ("SUCCESS".equals(a.outcome)) {
                successCount++;
                successRoles.add(a.role);
                if (a.reservationId != null) {
                    idsByRole.computeIfAbsent(a.role, k -> new LinkedHashSet<>()).add(a.reservationId);
                }
            }
        }
        if (s.expectedWinnerCount != null && successRoles.size() != s.expectedWinnerCount) {
            v.add(new Violation("R04_WINNER_COUNT", "成功响应角色=" + successRoles + " 期望人数=" + s.expectedWinnerCount));
        }
        for (Map.Entry<String, Set<Long>> e : idsByRole.entrySet()) {
            if (e.getValue().size() > 1) {
                v.add(new Violation("R14_DUPLICATE_RESERVATION_ID", "角色 " + e.getKey() + " 成功重试返回了多个 ID=" + e.getValue()));
            }
        }
        for (Snapshot.Attempt a : attempts) {
            if (isAdmin(a.role)) continue;
            if (!"SUCCESS".equals(a.outcome)) continue;
            if (a.reservationId == null) {
                v.add(new Violation("R05_SUCCESS_IDENTITY", "角色 " + a.role + " 成功响应未携带 reservationId"));
                continue;
            }
            Snapshot.Row row = rowById(rows, a.reservationId);
            if (row == null) {
                v.add(new Violation("R05_SUCCESS_IDENTITY", "角色 " + a.role + " 成功响应 ID=" + a.reservationId + " 无对应有效记录"));
            } else if (!owner(s, row).equals(a.role)) {
                v.add(new Violation("R06_CROSS_USER_VISIBILITY", "角色 " + a.role + " 的成功响应返回了归属 " + owner(s, row) + " 的 ID=" + a.reservationId));
            }
        }

        // ---- 历史/详情可见性 ----
        checkDetails(s, rows, v);
        checkHistory(s, rows, v);

        // ---- 零写入 ----
        if (s.expectZeroWrites) {
            if (newRows > 0) {
                v.add(new Violation("R13_ZERO_WRITE_ACCEPTED", "预期零写入但新增有效记录=" + newRows + " rows=" + rows.size()));
            }
            if (successCount > 0) {
                v.add(new Violation("R16_UNEXPECTED_SUCCESS", "预期零写入但出现成功响应 " + successCount + " 次"));
            }
        }

        // ---- 尝试结果合法性 ----
        if (s.enforceAttemptOutcome) {
            for (Snapshot.Attempt a : attempts) {
                if (isAdmin(a.role)) continue;
                String oc = a.outcome == null ? "UNKNOWN" : a.outcome;
                if (a.expectClientError) {
                    if (!"CLIENT_ERROR".equals(oc)) {
                        v.add(new Violation("R18_UNEXPECTED_ATTEMPT", "角色 " + a.role + "/" + a.phase + " 期望客户端断连，实际 outcome=" + oc + " status=" + a.httpStatus));
                    }
                    continue;
                }
                if ("SUCCESS".equals(oc)) continue;
                if (a.allowClientError && ("CLIENT_ERROR".equals(oc) || "TIMEOUT".equals(oc))) continue;
                if (Set.of("SOLD_OUT", "BUSINESS_REJECT", "UNAUTHENTICATED", "NOT_FOUND").contains(oc)) {
                    if (s.expectLoserOutcome != null && !s.expectLoserOutcome.equals(oc)) {
                        v.add(new Violation("R18_UNEXPECTED_ATTEMPT", "角色 " + a.role + "/" + a.phase + " 期望失败 outcome=" + s.expectLoserOutcome + " 实际=" + oc));
                    }
                    continue;
                }
                v.add(new Violation("R18_UNEXPECTED_ATTEMPT", "角色 " + a.role + "/" + a.phase + " 出现非预期结果 outcome=" + oc + " status=" + a.httpStatus
                        + (a.errorClass != null ? " error=" + a.errorClass : "")));
            }
        }
        return new Verdict(v.isEmpty(), v);
    }

    private static void checkDetails(Snapshot s, List<Snapshot.Row> rows, List<Violation> v) {
        for (Map.Entry<String, Snapshot.DetailObs> e : s.detail.entrySet()) {
            String role = e.getKey();
            Snapshot.DetailObs d = e.getValue();
            if (d == null) {
                v.add(new Violation("R17_OBSERVATION_FAILED", "角色 " + role + " 详情观察缺失"));
                continue;
            }
            if (d.error != null || (d.fetched && d.httpStatus != 200)) {
                v.add(new Violation("R17_OBSERVATION_FAILED", "角色 " + role + " 详情查询失败 status=" + d.httpStatus + " error=" + d.error));
                continue;
            }
            if (!d.fetched) continue;
            if (s.expectRetired) {
                if (Boolean.TRUE.equals(d.scheduleListed) || d.reportedReservationId != null) {
                    v.add(new Violation("R09_RETIRED_SCHEDULE_VISIBLE", "角色 " + role + " 详情仍展示停运班次 scheduleListed=" + d.scheduleListed
                            + " reservationId=" + d.reportedReservationId));
                }
                if (d.reportedReservationId != null) {
                    Snapshot.Row row = rowById(rows, d.reportedReservationId);
                    if (row != null && !owner(s, row).equals(role)) {
                        v.add(new Violation("R06_CROSS_USER_VISIBILITY", "角色 " + role + " 详情展示了归属 " + owner(s, row) + " 的 ID=" + d.reportedReservationId));
                    }
                }
                continue;
            }
            boolean owns = ownsAny(s, role, rows);
            if (d.reportedReservationId != null) {
                Snapshot.Row row = rowById(rows, d.reportedReservationId);
                if (row == null) {
                    v.add(new Violation("R05_SUCCESS_IDENTITY", "角色 " + role + " 详情报告了不存在的 ID=" + d.reportedReservationId));
                } else if (!owner(s, row).equals(role)) {
                    v.add(new Violation("R06_CROSS_USER_VISIBILITY", "角色 " + role + " 详情展示了归属 " + owner(s, row) + " 的 ID=" + d.reportedReservationId));
                }
            }
            if (owns) {
                boolean ownIdShown = d.reportedReservationId != null && rowById(rows, d.reportedReservationId) != null
                        && owner(s, rowById(rows, d.reportedReservationId)).equals(role);
                if (!ownIdShown || Boolean.FALSE.equals(d.scheduleListed)) {
                    v.add(new Violation("R07_OWN_HISTORY_VISIBLE", "角色 " + role + " 有有效预订但详情未展示自己的记录 scheduleListed=" + d.scheduleListed
                            + " reportedReservationId=" + d.reportedReservationId));
                }
            } else if (Boolean.TRUE.equals(d.scheduleListed) && d.reportedReservationId != null) {
                v.add(new Violation("R06_CROSS_USER_VISIBILITY", "无预订角色 " + role + " 的详情报告了 ID=" + d.reportedReservationId));
            }
        }
    }

    private static void checkHistory(Snapshot s, List<Snapshot.Row> rows, List<Violation> v) {
        Integer expectedStatus = null;
        if (s.lineStatus != null && s.scheduleStatus != null) {
            expectedStatus = (!s.expectRetired && s.lineStatus == 1 && s.scheduleStatus == 1) ? 1 : 0;
        }
        for (Map.Entry<String, Snapshot.HistoryObs> e : s.history.entrySet()) {
            String role = e.getKey();
            Snapshot.HistoryObs h = e.getValue();
            if (h == null) {
                v.add(new Violation("R17_OBSERVATION_FAILED", "角色 " + role + " 历史观察缺失"));
                continue;
            }
            if (h.error != null || (h.fetched && h.httpStatus != 200)) {
                v.add(new Violation("R17_OBSERVATION_FAILED", "角色 " + role + " 历史查询失败 status=" + h.httpStatus + " error=" + h.error));
                continue;
            }
            if (!h.fetched) continue;
            boolean owns = ownsAny(s, role, rows);
            boolean ownRowSeen = false;
            for (Snapshot.HistItem item : h.items) {
                boolean idInRows = item.reservationId != null && rowById(rows, item.reservationId) != null;
                boolean ours = item.scheduleId != null && item.scheduleId == s.scheduleId;
                if (idInRows) {
                    Snapshot.Row row = rowById(rows, item.reservationId);
                    String rowOwner = owner(s, row);
                    if (!rowOwner.equals(role)) {
                        v.add(new Violation("R06_CROSS_USER_VISIBILITY", "角色 " + role + " 历史出现归属 " + rowOwner + " 的预订 ID=" + item.reservationId));
                    } else {
                        ownRowSeen = true;
                        if (expectedStatus != null && (item.status == null || !item.status.equals(expectedStatus))) {
                            v.add(new Violation("R08_HISTORY_STATUS", "角色 " + role + " 历史 ID=" + item.reservationId + " status=" + item.status + " 期望=" + expectedStatus));
                        }
                        if (s.departTime != null && (item.departTime == null || !normalizeTime(item.departTime).equals(normalizeTime(s.departTime)))) {
                            v.add(new Violation("R10_DEPART_TIME_CHANGED", "角色 " + role + " 历史 ID=" + item.reservationId + " departTime=" + item.departTime + " 期望=" + s.departTime));
                        }
                    }
                } else if (ours && item.reservationId != null) {
                    v.add(new Violation("R06_CROSS_USER_VISIBILITY", "角色 " + role + " 历史出现本班次但非本人有效记录 ID=" + item.reservationId));
                }
            }
            if (owns && !ownRowSeen) {
                v.add(new Violation("R07_OWN_HISTORY_VISIBLE", "角色 " + role + " 有有效预订但历史中未找到自己的记录"));
            }
        }
    }

    /** 时间字符串归一化：08:00:00 与 08:00 等价比较。 */
    static String normalizeTime(String t) {
        if (t == null) return null;
        String s = t.trim();
        if (s.length() == 5) return s + ":00";
        if (s.length() > 8) return s.substring(0, 8);
        return s;
    }

    private static boolean ownsAny(Snapshot s, String role, List<Snapshot.Row> rows) {
        for (Snapshot.Row r : rows) {
            if (owner(s, r).equals(role)) return true;
        }
        return false;
    }

    private static boolean isAdmin(String role) {
        return "Admin".equals(role);
    }

    private static Snapshot.Row rowById(List<Snapshot.Row> rows, long id) {
        for (Snapshot.Row r : rows) {
            if (r.id == id) return r;
        }
        return null;
    }

    private static String owner(Snapshot s, Snapshot.Row row) {
        String label = s.userLabels.get(row.userId);
        return label == null ? "other:" + row.userId : label;
    }

    /** 规则 ID 排序输出（报告用）。 */
    public static Map<String, String> rules() {
        return new TreeMap<>(RULES);
    }
}
