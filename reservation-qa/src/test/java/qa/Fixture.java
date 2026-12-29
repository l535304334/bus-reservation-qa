package qa;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.UUID;

/**
 * 夹具：每轮通过联调库夹具账号新建一条班线 + 一个班次，并用独立连接读回初值。
 * 初值读回不一致立即失败，避免在脏数据上继续核验。
 */
public final class Fixture implements AutoCloseable {

    public record Seed(long lineId, long scheduleId, String lineName, String departTime, String arriveTime,
                       String startCity, String endCity,
                       int ticketCount, int initialRemaining, int initialExistingRows,
                       int scheduleStatus, int lineStatus) {
    }

    private final QaConfig cfg;

    public Fixture(QaConfig cfg) {
        this.cfg = cfg;
    }

    private Connection open() throws SQLException {
        return DriverManager.getConnection(cfg.fixtureDb.jdbcUrl(), cfg.fixtureDb.user(), cfg.fixtureDb.password());
    }

    public boolean ping() {
        try (Connection c = open(); Statement st = c.createStatement(); ResultSet rs = st.executeQuery("SELECT 1")) {
            return rs.next();
        } catch (SQLException e) {
            return false;
        }
    }

    public Seed createRound(String caseId, int round, int seats) {
        if (seats <= 0) throw new QaFailure("FIXTURE_INVALID", "seats 必须为正");
        String tag = UUID.randomUUID().toString().substring(0, 4).toUpperCase();
        String lineName = "QA-" + caseId + "-r" + round + "-" + tag;
        int departMin = 8 * 60 + ((round * 7) % 50);
        int arriveMin = (departMin + 60) % (24 * 60);
        String depart = String.format("%02d:%02d:00", departMin / 60, departMin % 60);
        String arrive = String.format("%02d:%02d:00", arriveMin / 60, arriveMin % 60);
        String startCity = "南昌";
        String endCity = "九江";
        long lineId;
        long scheduleId;
        try (Connection c = open()) {
            c.setAutoCommit(true);
            try (PreparedStatement ps = c.prepareStatement(
                    "INSERT INTO t_bus_line (line_name, start_city, end_city, bus_type, duration, price, distance, status, create_time) "
                            + "VALUES (?, ?, ?, 'regular', 90, 25.00, 120, 1, NOW())", Statement.RETURN_GENERATED_KEYS)) {
                ps.setString(1, lineName);
                ps.setString(2, startCity);
                ps.setString(3, endCity);
                ps.executeUpdate();
                try (ResultSet keys = ps.getGeneratedKeys()) {
                    if (!keys.next()) throw new QaFailure("FIXTURE_WRITE", "创建班线未返回主键");
                    lineId = keys.getLong(1);
                }
            }
            try (PreparedStatement ps = c.prepareStatement(
                    "INSERT INTO t_bus_schedule (line_id, depart_time, arrive_time, ticket_count, remaining, status, create_time) "
                            + "VALUES (?, ?, ?, ?, ?, 1, NOW())", Statement.RETURN_GENERATED_KEYS)) {
                ps.setLong(1, lineId);
                ps.setString(2, depart);
                ps.setString(3, arrive);
                ps.setInt(4, seats);
                ps.setInt(5, seats);
                ps.executeUpdate();
                try (ResultSet keys = ps.getGeneratedKeys()) {
                    if (!keys.next()) throw new QaFailure("FIXTURE_WRITE", "创建班次未返回主键");
                    scheduleId = keys.getLong(1);
                }
            }
        } catch (SQLException e) {
            throw new QaFailure("FIXTURE_WRITE", "夹具写入失败: " + cfg.redact(e.getMessage()), e);
        }
        // 独立连接读回初值
        int tc;
        int rem;
        int schedStatus;
        int lineStatus;
        int existing;
        try (Connection c = open()) {
            try (PreparedStatement ps = c.prepareStatement("SELECT ticket_count, remaining, status FROM t_bus_schedule WHERE id=?")) {
                ps.setLong(1, scheduleId);
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) throw new QaFailure("FIXTURE_VERIFY", "读回班次失败 scheduleId=" + scheduleId);
                    tc = rs.getInt("ticket_count");
                    rem = rs.getInt("remaining");
                    schedStatus = rs.getInt("status");
                }
            }
            try (PreparedStatement ps = c.prepareStatement("SELECT status FROM t_bus_line WHERE id=?")) {
                ps.setLong(1, lineId);
                try (ResultSet rs = ps.executeQuery()) {
                    if (!rs.next()) throw new QaFailure("FIXTURE_VERIFY", "读回班线失败 lineId=" + lineId);
                    lineStatus = rs.getInt("status");
                }
            }
            try (PreparedStatement ps = c.prepareStatement("SELECT COUNT(*) FROM t_bus_reservation WHERE schedule_id=?")) {
                ps.setLong(1, scheduleId);
                try (ResultSet rs = ps.executeQuery()) {
                    rs.next();
                    existing = rs.getInt(1);
                }
            }
        } catch (SQLException e) {
            throw new QaFailure("FIXTURE_VERIFY", "夹具初值读回失败: " + cfg.redact(e.getMessage()), e);
        }
        if (tc != seats || rem != seats || existing != 0 || schedStatus != 1 || lineStatus != 1) {
            throw new QaFailure("FIXTURE_VERIFY", "夹具初值不一致: ticketCount=" + tc + " remaining=" + rem
                    + " existing=" + existing + " scheduleStatus=" + schedStatus + " lineStatus=" + lineStatus + " seats=" + seats);
        }
        return new Seed(lineId, scheduleId, lineName, depart, arrive, startCity, endCity, tc, rem, existing, schedStatus, lineStatus);
    }

    @Override
    public void close() {
        // 连接按方法短生命周期打开/关闭，无需持有资源
    }
}
