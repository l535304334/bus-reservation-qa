package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * 判定器输入：一次业务动作/一轮并发/一次故障演练的事实快照。
 * 判定器为纯函数：只读快照，不访问网络/数据库；可被 K11 用合成快照重复调用。
 */
public final class Snapshot {

    public String caseId = "";
    public int round = 0;
    public long lineId = 0;
    public long scheduleId = 0;
    public String lineName;
    public String departTime;
    public String arriveTime;

    /** 证据完整性：只读对账成功、班次存在、尝试记录非空/存在。 */
    public boolean ledgerReadOk;
    public boolean scheduleFound;
    public boolean attemptsPresent;

    /** 夹具初值与终值（来自独立只读连接/夹具读回）。 */
    public Integer ticketCount;
    public Integer initialRemaining;
    public Integer initialExistingRows;
    public Integer finalRemaining;
    public Integer scheduleStatus;
    public Integer lineStatus;

    /** 以只读对账查询为准的有效预订行。 */
    public List<Row> rows = new ArrayList<>();
    /** 客户端尝试记录（匿名角色）。 */
    public List<Attempt> attempts = new ArrayList<>();
    /** userId -> 角色标签（A/B）；未登记用户视为他人。 */
    public Map<Long, String> userLabels = new LinkedHashMap<>();
    /** 角色 -> 班线详情观察（可选）。 */
    public Map<String, DetailObs> detail = new LinkedHashMap<>();
    /** 角色 -> 历史预订观察（可选）。 */
    public Map<String, HistoryObs> history = new LinkedHashMap<>();

    public boolean expectZeroWrites;
    public boolean expectRetired;
    /** 期望成功响应覆盖的不同角色数；null 表示不断言。 */
    public Integer expectedWinnerCount;
    /** 期望失败响应（非 200）的 outcome；可选，如 K03 期望 SOLD_OUT。 */
    public String expectLoserOutcome;
    /** 是否把瞬态失败（CLIENT_ERROR/TIMEOUT/RATE_LIMITED 等）视为违规；默认 true。 */
    public boolean enforceAttemptOutcome = true;

    public static final class Row {
        public long id;
        public long userId;
        public long scheduleId;

        public Row() {
        }

        public Row(long id, long userId, long scheduleId) {
            this.id = id;
            this.userId = userId;
            this.scheduleId = scheduleId;
        }
    }

    public static final class Attempt {
        public String role = "";
        public String phase = "";
        public String outcome = "";
        public int httpStatus;
        public Integer businessCode;
        public Long reservationId;
        public boolean allowClientError;
        public boolean expectClientError;
        public String errorClass;
    }

    public static final class DetailObs {
        public boolean fetched;
        public int httpStatus;
        public Boolean scheduleListed;
        public Long reportedReservationId;
        public String error;

        public DetailObs() {
        }

        public DetailObs(boolean fetched, int httpStatus, Boolean scheduleListed, Long reportedReservationId, String error) {
            this.fetched = fetched;
            this.httpStatus = httpStatus;
            this.scheduleListed = scheduleListed;
            this.reportedReservationId = reportedReservationId;
            this.error = error;
        }
    }

    public static final class HistoryObs {
        public boolean fetched;
        public int httpStatus;
        public List<HistItem> items = new ArrayList<>();
        public String error;

        public HistoryObs() {
        }

        public HistoryObs(boolean fetched, int httpStatus, List<HistItem> items, String error) {
            this.fetched = fetched;
            this.httpStatus = httpStatus;
            this.items = items == null ? new ArrayList<>() : items;
            this.error = error;
        }
    }

    public static final class HistItem {
        public Long reservationId;
        public Long scheduleId;
        public Integer status;
        public String departTime;
        public String arriveTime;
        public String lineName;

        public HistItem() {
        }

        public HistItem(Long reservationId, Long scheduleId, Integer status, String departTime, String arriveTime, String lineName) {
            this.reservationId = reservationId;
            this.scheduleId = scheduleId;
            this.status = status;
            this.departTime = departTime;
            this.arriveTime = arriveTime;
            this.lineName = lineName;
        }
    }

    public Snapshot copy() {
        Snapshot s = new Snapshot();
        s.caseId = caseId;
        s.round = round;
        s.lineId = lineId;
        s.scheduleId = scheduleId;
        s.lineName = lineName;
        s.departTime = departTime;
        s.arriveTime = arriveTime;
        s.ledgerReadOk = ledgerReadOk;
        s.scheduleFound = scheduleFound;
        s.attemptsPresent = attemptsPresent;
        s.ticketCount = ticketCount;
        s.initialRemaining = initialRemaining;
        s.initialExistingRows = initialExistingRows;
        s.finalRemaining = finalRemaining;
        s.scheduleStatus = scheduleStatus;
        s.lineStatus = lineStatus;
        s.rows = new ArrayList<>(rows);
        s.attempts = new ArrayList<>(attempts);
        s.userLabels = new LinkedHashMap<>(userLabels);
        s.detail = new LinkedHashMap<>(detail);
        s.history = new LinkedHashMap<>(history);
        s.expectZeroWrites = expectZeroWrites;
        s.expectRetired = expectRetired;
        s.expectedWinnerCount = expectedWinnerCount;
        s.expectLoserOutcome = expectLoserOutcome;
        s.enforceAttemptOutcome = enforceAttemptOutcome;
        return s;
    }
}
