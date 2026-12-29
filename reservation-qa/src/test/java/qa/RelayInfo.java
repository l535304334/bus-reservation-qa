package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * K07 / K08 故障演练公共结构：从转发器事件流中提取 upstreamSuccess / clientError / retry
 * 出现顺序与关键字段，供“注入是否生效”与“业务不变量”两类判定使用。
 */
final class RelayInfo {

    boolean relayError;
    boolean commitObserved;
    Long upstreamReservationId;
    Long dropReservationId;
    Long retryReservationId;
    Integer upstreamHttp;
    Integer upstreamCode;
    String dropDetail;
    Integer retryHttp;
    Integer retryCode;
    int upstreamIdx = -1;
    int dropIdx = -1;
    int retryIdx = -1;
    final List<Map<String, Object>> summary = new ArrayList<>();

    Map<String, Object> toMap() {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("relayError", relayError);
        m.put("commitObserved", commitObserved);
        m.put("upstreamReservationId", upstreamReservationId);
        m.put("upstreamHttpStatus", upstreamHttp);
        m.put("upstreamBusinessCode", upstreamCode);
        m.put("dropDetail", dropDetail);
        m.put("dropReservationId", dropReservationId);
        m.put("retryReservationId", retryReservationId);
        m.put("retryHttpStatus", retryHttp);
        m.put("retryBusinessCode", retryCode);
        m.put("order", "upstreamSuccessIdx=" + upstreamIdx + ",clientErrorIdx=" + dropIdx + ",retryIdx=" + retryIdx);
        m.put("events", summary);
        return m;
    }

    static RelayInfo inspect(List<Map<String, Object>> events) {
        RelayInfo ri = new RelayInfo();
        if (events == null) return ri;
        for (int i = 0; i < events.size(); i++) {
            Map<String, Object> ev = events.get(i);
            String name = String.valueOf(ev.get("event"));
            Long rid = ev.get("reservationId") instanceof Number n ? n.longValue() : null;
            Map<String, Object> s = new LinkedHashMap<>();
            s.put("seq", ev.get("seq"));
            s.put("event", name);
            s.put("role", ev.get("role"));
            s.put("detail", ev.get("detail"));
            s.put("reservationId", rid);
            s.put("commitObserved", ev.get("commitObserved"));
            s.put("upstreamHttpStatus", ev.get("upstreamHttpStatus"));
            s.put("upstreamBusinessCode", ev.get("upstreamBusinessCode"));
            ri.summary.add(s);
            if ("relayError".equals(name)) {
                ri.relayError = true;
            } else if ("upstreamSuccess".equals(name) && ri.upstreamIdx < 0) {
                ri.upstreamIdx = i;
                ri.commitObserved = Boolean.TRUE.equals(ev.get("commitObserved"));
                ri.upstreamReservationId = rid;
                ri.upstreamHttp = ev.get("upstreamHttpStatus") instanceof Number n2 ? n2.intValue() : null;
                ri.upstreamCode = ev.get("upstreamBusinessCode") instanceof Number n3 ? n3.intValue() : null;
            } else if ("clientError".equals(name) && ri.dropIdx < 0) {
                ri.dropIdx = i;
                ri.dropDetail = ev.get("detail") == null ? null : String.valueOf(ev.get("detail"));
                ri.dropReservationId = rid;
            } else if ("retry".equals(name) && ri.retryIdx < 0) {
                ri.retryIdx = i;
                ri.retryReservationId = rid;
                ri.retryHttp = ev.get("upstreamHttpStatus") instanceof Number n4 ? n4.intValue() : null;
                ri.retryCode = ev.get("upstreamBusinessCode") instanceof Number n5 ? n5.intValue() : null;
            }
        }
        return ri;
    }
}
