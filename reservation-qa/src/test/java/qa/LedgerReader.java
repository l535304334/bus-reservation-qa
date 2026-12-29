package qa;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.ResultSetMetaData;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 只读对账：每次用新的只读连接、READ ONLY + REPEATABLE READ 一致性快照读取已提交记录；
 * 不读取未提交事务、不复用驱动会话；查询参数化。
 */
public final class LedgerReader {

    /** 只读对账失败（K12 负向演练的原因码）。 */
    public static final class LedgerReadException extends RuntimeException {
        public final String code = "K12_LEDGER_READ_FAILED";

        public LedgerReadException(String message) {
            super(message);
        }

        public LedgerReadException(String message, Throwable cause) {
            super(message, cause);
        }
    }

    public record ScheduleRow(long id, long lineId, int ticketCount, int remaining, int status,
                              String departTime, String arriveTime, int lineStatus, String lineName,
                              String startCity, String endCity) {
    }

    public record LedgerData(ScheduleRow schedule, List<Snapshot.Row> rows) {
    }

    private final QaConfig cfg;

    public LedgerReader(QaConfig cfg) {
        this.cfg = cfg;
    }

    private Connection open() throws SQLException {
        return DriverManager.getConnection(cfg.roDb.jdbcUrl(), cfg.roDb.user(), cfg.roDb.password());
    }

    /**
     * 读已提交快照：班次+班线+有效预订行；一个事务内一致读取。
     *
     * <p>预订行按 {@code ORDER BY user_id} 读取（与唯一索引 {@code uq_reservation_schedule_user(schedule_id, user_id)}
     * 一致，避免 filesort；EXPLAIN 审计查询 {@link #writeExplain} 使用同一 SQL）。返回前在 Java 内按 {@code id}
     * 重新排序，使 {@code ledger.csv} 与 {@code report.json} 的行序与历史结果保持一致。</p>
     */
    public LedgerData snapshot(long scheduleId) {
        try (Connection c = open()) {
            c.setTransactionIsolation(Connection.TRANSACTION_REPEATABLE_READ);
            try (Statement st = c.createStatement()) {
                st.execute("START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY");
            }
            ScheduleRow schedule;
            List<Snapshot.Row> rows = new ArrayList<>();
            try {
                schedule = readSchedule(c, scheduleId);
                try (PreparedStatement ps = c.prepareStatement(
                        "SELECT id, schedule_id, user_id FROM t_bus_reservation WHERE schedule_id = ? ORDER BY user_id")) {
                    ps.setLong(1, scheduleId);
                    try (ResultSet rs = ps.executeQuery()) {
                        while (rs.next()) {
                            rows.add(new Snapshot.Row(rs.getLong("id"), rs.getLong("user_id"), rs.getLong("schedule_id")));
                        }
                    }
                }
                // 索引序（user_id）≠ 对外行序（id）：在 Java 内恢复按 id 升序，保持 ledger.csv/report.json 行序稳定。
                rows.sort(Comparator.comparingLong((Snapshot.Row r) -> r.id));
                try (Statement st = c.createStatement()) {
                    st.execute("COMMIT");
                }
            } catch (SQLException e) {
                try (Statement st = c.createStatement()) {
                    st.execute("ROLLBACK");
                } catch (SQLException ignored) {
                }
                throw e;
            }
            return new LedgerData(schedule, rows);
        } catch (SQLException e) {
            throw new LedgerReadException("只读对账查询失败: " + cfg.redact(String.valueOf(e.getMessage())), e);
        }
    }

    private ScheduleRow readSchedule(Connection c, long scheduleId) throws SQLException {
        try (PreparedStatement ps = c.prepareStatement(
                "SELECT s.id, s.line_id, s.ticket_count, s.remaining, s.status, s.depart_time, s.arrive_time, "
                        + "l.status AS line_status, l.line_name, l.start_city, l.end_city "
                        + "FROM t_bus_schedule s JOIN t_bus_line l ON l.id = s.line_id WHERE s.id = ?")) {
            ps.setLong(1, scheduleId);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) return null;
                return new ScheduleRow(
                        rs.getLong("id"), rs.getLong("line_id"), rs.getInt("ticket_count"), rs.getInt("remaining"),
                        rs.getInt("status"), String.valueOf(rs.getTime("depart_time")), String.valueOf(rs.getTime("arrive_time")),
                        rs.getInt("line_status"), rs.getString("line_name"), rs.getString("start_city"), rs.getString("end_city"));
            }
        }
    }

    /** 新只读连接上的已提交行数（供故障转发器轮询确认提交）。 */
    public int countRows(long scheduleId) {
        try (Connection c = open();
             PreparedStatement ps = c.prepareStatement("SELECT COUNT(*) FROM t_bus_reservation WHERE schedule_id = ?")) {
            ps.setLong(1, scheduleId);
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                return rs.getInt(1);
            }
        } catch (SQLException e) {
            throw new LedgerReadException("只读计数失败: " + cfg.redact(String.valueOf(e.getMessage())), e);
        }
    }

    public int countRowsForUser(long scheduleId, long userId) {
        try (Connection c = open();
             PreparedStatement ps = c.prepareStatement("SELECT COUNT(*) FROM t_bus_reservation WHERE schedule_id = ? AND user_id = ?")) {
            ps.setLong(1, scheduleId);
            ps.setLong(2, userId);
            try (ResultSet rs = ps.executeQuery()) {
                rs.next();
                return rs.getInt(1);
            }
        } catch (SQLException e) {
            throw new LedgerReadException("只读计数失败: " + cfg.redact(String.valueOf(e.getMessage())), e);
        }
    }

    /**
     * 按主键+班次精确读回已提交预订行（供故障转发器确认提交及归属；读不到返回 null）。
     * 使用独立只读连接，不依赖转发器进程内状态。
     */
    public Snapshot.Row findRow(long scheduleId, long reservationId) {
        try (Connection c = open();
             PreparedStatement ps = c.prepareStatement("SELECT id, user_id, schedule_id FROM t_bus_reservation WHERE id = ? AND schedule_id = ?")) {
            ps.setLong(1, reservationId);
            ps.setLong(2, scheduleId);
            try (ResultSet rs = ps.executeQuery()) {
                if (!rs.next()) return null;
                return new Snapshot.Row(rs.getLong("id"), rs.getLong("user_id"), rs.getLong("schedule_id"));
            }
        } catch (SQLException e) {
            throw new LedgerReadException("只读精确读回失败: " + cfg.redact(String.valueOf(e.getMessage())), e);
        }
    }

    /** K12 负向演练：连接在查询前被关闭，任何"无法读取却给出结论"的行为都必须被拒绝。 */
    public LedgerData snapshotOnBrokenConnection(long scheduleId) {
        Connection broken = null;
        try {
            broken = open();
            broken.close();
            readSchedule(broken, scheduleId);
            throw new IllegalStateException("关闭连接后仍成功读取，说明未真正使用只读连接");
        } catch (LedgerReadException e) {
            throw e;
        } catch (SQLException e) {
            throw new LedgerReadException("只读对账连接已断开，无法确认已提交状态: " + cfg.redact(String.valueOf(e.getMessage())), e);
        } finally {
            if (broken != null) {
                try {
                    broken.close();
                } catch (SQLException ignored) {
                }
            }
        }
    }

    /** 写对账 SQL 与 EXPLAIN 计划（审计用）。返回是否全部成功。 */
    public boolean writeExplain(Path file, long scheduleId) {
        StringBuilder sb = new StringBuilder();
        sb.append("# 对账 SQL 与 EXPLAIN 计划\n");
        sb.append("# 说明：只读连接上的参数化查询；EXPLAIN 仅用于审计索引使用，不参与业务判定。\n");
        sb.append("scheduleId=").append(scheduleId).append('\n');
        boolean allOk = true;
        try (Connection c = open()) {
            List<String> queries = new ArrayList<>();
            queries.add("SELECT s.id, s.line_id, s.ticket_count, s.remaining, s.status, s.depart_time, s.arrive_time, l.status AS line_status, l.line_name, l.start_city, l.end_city FROM t_bus_schedule s JOIN t_bus_line l ON l.id = s.line_id WHERE s.id = " + scheduleId);
            // Q2 与 snapshot() 的实际查询保持同一 SQL：ORDER BY user_id 走 uq_reservation_schedule_user，EXPLAIN Extra 无 Using filesort。
            queries.add("SELECT id, schedule_id, user_id FROM t_bus_reservation WHERE schedule_id = " + scheduleId + " ORDER BY user_id");
            queries.add("SELECT COUNT(*) FROM t_bus_reservation WHERE schedule_id = " + scheduleId + " AND user_id = 0");
            queries.add("SELECT COUNT(*) AS c, COUNT(DISTINCT user_id) AS u FROM t_bus_reservation WHERE schedule_id = " + scheduleId);
            queries.add("SELECT id, line_id, ticket_count, remaining, status, depart_time, arrive_time FROM t_bus_schedule WHERE id = " + scheduleId);
            for (String q : queries) {
                sb.append("\n## QUERY\n").append(q).append('\n');
                sb.append("## EXPLAIN\n");
                try (Statement st = c.createStatement(); ResultSet rs = st.executeQuery("EXPLAIN " + q)) {
                    ResultSetMetaData md = rs.getMetaData();
                    while (rs.next()) {
                        StringBuilder row = new StringBuilder("  ");
                        for (int i = 1; i <= md.getColumnCount(); i++) {
                            row.append(md.getColumnLabel(i)).append('=').append(rs.getString(i)).append(" | ");
                        }
                        sb.append(row).append('\n');
                    }
                } catch (SQLException e) {
                    allOk = false;
                    sb.append("  ERROR: ").append(cfg.redact(String.valueOf(e.getMessage()))).append('\n');
                }
            }
            for (String table : new String[]{"t_bus_reservation", "t_bus_schedule", "t_bus_line"}) {
                sb.append("\n## SHOW INDEX FROM ").append(table).append('\n');
                try (Statement st = c.createStatement(); ResultSet rs = st.executeQuery("SHOW INDEX FROM " + table)) {
                    while (rs.next()) {
                        sb.append("  key=").append(rs.getString("Key_name"))
                                .append(" seq=").append(rs.getInt("Seq_in_index"))
                                .append(" col=").append(rs.getString("Column_name"))
                                .append(" unique=").append(rs.getInt("Non_unique") == 0)
                                .append(" cardinality=").append(rs.getString("Cardinality")).append('\n');
                    }
                } catch (SQLException e) {
                    allOk = false;
                    sb.append("  ERROR: ").append(cfg.redact(String.valueOf(e.getMessage()))).append('\n');
                }
            }
        } catch (SQLException e) {
            allOk = false;
            sb.append("\nERROR: ").append(cfg.redact(String.valueOf(e.getMessage()))).append('\n');
        }
        try {
            Files.writeString(file, sb.toString(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            allOk = false;
        }
        return allOk;
    }

    /** 行锁等待计数（尽力而为；只读账号无权限时返回 null，不影响判定）。 */
    public Map<String, Object> lockWaits() {
        Map<String, Object> m = new LinkedHashMap<>();
        try (Connection c = open(); Statement st = c.createStatement()) {
            for (String key : new String[]{"Innodb_row_lock_waits", "Innodb_row_lock_current_waits", "Innodb_row_lock_time_avg"}) {
                try (ResultSet rs = st.executeQuery("SHOW GLOBAL STATUS LIKE '" + key + "'")) {
                    if (rs.next()) m.put(key, rs.getString(2));
                }
            }
            return m;
        } catch (SQLException e) {
            m.put("unavailable", cfg.redact(String.valueOf(e.getMessage())));
            return m;
        }
    }
}
