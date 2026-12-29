package qa;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 延时统计：按尝试的 outcome/phase/relayEvent 分组，用最近秩（nearest-rank）算法计算
 * 中位数与 P95；仅统计 durationMs>=0 的实际尝试，不据此推算生产吞吐或 SLA。
 */
final class LatencyCalculator {

    private static final Set<String> COMPLETED_OUTCOMES =
            Set.of("SUCCESS", "SOLD_OUT", "BUSINESS_REJECT", "UNAUTHENTICATED", "NOT_FOUND", "FORBIDDEN");

    private LatencyCalculator() {
    }

    static Map<String, Object> compute(List<Map<String, Object>> attempts) {
        Map<String, List<Double>> groups = new LinkedHashMap<>();
        groups.put("normal", new ArrayList<>());
        groups.put("fault-drop-after-commit", new ArrayList<>());
        groups.put("fault-drop-before-forward", new ArrayList<>());
        groups.put("fault-timeouts", new ArrayList<>());
        for (Map<String, Object> a : attempts) {
            Object durObj = a.get("durationMs");
            if (!(durObj instanceof Number)) continue;
            double d = ((Number) durObj).doubleValue();
            if (d < 0) continue;
            String outcome = String.valueOf(a.get("outcome"));
            String phase = String.valueOf(a.get("phase"));
            String relayEvent = a.get("relayEvent") == null ? "" : String.valueOf(a.get("relayEvent"));
            boolean completed = COMPLETED_OUTCOMES.contains(outcome);
            if (completed) {
                groups.get("normal").add(d);
            } else if ("CLIENT_ERROR".equals(outcome) && "drop-after-commit".equals(relayEvent) && "initial".equals(phase)) {
                groups.get("fault-drop-after-commit").add(d);
            } else if ("CLIENT_ERROR".equals(outcome) && "drop-before-forward".equals(relayEvent) && "initial".equals(phase)) {
                groups.get("fault-drop-before-forward").add(d);
            } else if ("TIMEOUT".equals(outcome) || "RoundTimeout".equals(String.valueOf(a.get("errorClass"))) || "BarrierTimeout".equals(String.valueOf(a.get("errorClass")))) {
                groups.get("fault-timeouts").add(d);
            }
        }
        Map<String, Object> out = new LinkedHashMap<>();
        out.put("algorithm", "nearest-rank：样本升序排序，秩=ceil(p*n)，取 sorted[秩-1]；中位数=rank(0.5)，P95=rank(0.95)；仅统计 durationMs>=0 的实际尝试");
        out.put("units", "milliseconds");
        out.put("faultGroup", "fault-drop-after-commit=K07 已提交后丢响应的首次尝试；fault-drop-before-forward=K08 转发前中断的首次尝试；fault-timeouts=超时/屏障/整轮超时尝试");
        out.put("throughputNote", "仅报告本次本地并发/故障演练的延时，不据此推算生产吞吐或 SLA");
        Map<String, Object> gmap = new LinkedHashMap<>();
        for (Map.Entry<String, List<Double>> e : groups.entrySet()) {
            gmap.put(e.getKey(), stats(e.getValue()));
        }
        out.put("groups", gmap);
        out.put("overall", stats(groupAll(groups)));
        return out;
    }

    private static List<Double> groupAll(Map<String, List<Double>> groups) {
        List<Double> all = new ArrayList<>();
        for (List<Double> l : groups.values()) all.addAll(l);
        return all;
    }

    private static Map<String, Object> stats(List<Double> values) {
        Map<String, Object> m = new LinkedHashMap<>();
        List<Double> sorted = new ArrayList<>(values);
        sorted.sort(Double::compare);
        int n = sorted.size();
        m.put("n", n);
        if (n == 0) {
            m.put("medianMs", null);
            m.put("p95Ms", null);
            m.put("minMs", null);
            m.put("maxMs", null);
            return m;
        }
        double sum = 0;
        for (double d : sorted) sum += d;
        m.put("medianMs", nearestRank(sorted, 0.5));
        m.put("p95Ms", nearestRank(sorted, 0.95));
        m.put("minMs", sorted.get(0));
        m.put("maxMs", sorted.get(n - 1));
        m.put("meanMs", Math.round(sum / n * 100.0) / 100.0);
        m.put("medianRank", (int) Math.ceil(0.5 * n));
        m.put("p95Rank", (int) Math.ceil(0.95 * n));
        return m;
    }

    private static double nearestRank(List<Double> sorted, double p) {
        int rank = (int) Math.ceil(p * sorted.size());
        if (rank < 1) rank = 1;
        if (rank > sorted.size()) rank = sorted.size();
        return sorted.get(rank - 1);
    }
}
