package qa;

import com.fasterxml.jackson.databind.JsonNode;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Base64;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * 业务 HTTP 客户端：只发送被测请求，不做任何隐式重试；记录发出/完成单调时间。
 * 响应正文只保留脱敏后的摘要，绝不记录请求头或令牌。
 */
public final class ApiClient {

    public record ApiResponse(int httpStatus, String rawBody, JsonNode json, String outcome,
                              Integer businessCode, String businessMessage, Integer remaining,
                              Long reservationId, boolean clientError, boolean timeout,
                              String errorClass, String errorMessage,
                              long sentMonoMs, long doneMonoMs) {
        public long durationMs() {
            return doneMonoMs - sentMonoMs;
        }

        public boolean success() {
            return "SUCCESS".equals(outcome);
        }

        public Map<String, Object> toAttemptFields() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("httpStatus", httpStatus);
            m.put("businessCode", businessCode);
            m.put("businessMessage", businessMessage);
            m.put("remaining", remaining);
            m.put("reservationId", reservationId);
            m.put("outcome", outcome);
            m.put("clientError", clientError);
            m.put("timeout", timeout);
            m.put("errorClass", errorClass);
            m.put("errorMessage", errorMessage);
            m.put("sentMonoMs", sentMonoMs);
            m.put("doneMonoMs", doneMonoMs);
            m.put("durationMs", durationMs());
            return m;
        }
    }

    private final QaConfig cfg;
    private final HttpClient http;
    private final long requestTimeoutMs;

    public ApiClient(QaConfig cfg) {
        this(cfg, cfg.requestTimeoutMs);
    }

    /** 允许探针自定义单次请求超时（用于真实超时分类演练，不改变 cfg 的全局默认）。 */
    public ApiClient(QaConfig cfg, long requestTimeoutMs) {
        this.cfg = cfg;
        this.requestTimeoutMs = requestTimeoutMs;
        this.http = HttpClient.newBuilder()
                .version(HttpClient.Version.HTTP_1_1)
                .connectTimeout(Duration.ofSeconds(5))
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();
    }

    public String loginUser(String phone, String password) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("phone", phone);
        body.put("password", password);
        ApiResponse r = raw("POST", cfg.apiBase, "/api/user/login-password", null, Json.write(body));
        if (r.httpStatus != 200 || r.json == null || !r.success() || r.json.path("data").path("token").asText("").isBlank()) {
            throw new QaFailure("LOGIN_FAILED", "用户登录失败 http=" + r.httpStatus + " code=" + r.businessCode + " msg=" + r.businessMessage);
        }
        return r.json.path("data").path("token").asText();
    }

    public String loginAdmin(String username, String password) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("username", username);
        body.put("password", password);
        ApiResponse r = raw("POST", cfg.apiBase, "/api/admin/login", null, Json.write(body));
        if (r.httpStatus != 200 || r.json == null || !r.success() || r.json.path("data").path("token").asText("").isBlank()) {
            throw new QaFailure("LOGIN_FAILED", "管理员登录失败 http=" + r.httpStatus + " code=" + r.businessCode + " msg=" + r.businessMessage);
        }
        return r.json.path("data").path("token").asText();
    }

    public ApiResponse reserve(String base, String token, long scheduleId) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("scheduleId", scheduleId);
        return raw("POST", base, "/api/bus-line/reserve", token, Json.write(body));
    }

    public ApiResponse purchase(String base, String token, long scheduleId) {
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("scheduleId", scheduleId);
        return raw("POST", base, "/api/bus-line/purchase", token, Json.write(body));
    }

    public ApiResponse detail(String token, long lineId) {
        return raw("GET", cfg.apiBase, "/api/bus-line/" + lineId, token, null);
    }

    public ApiResponse history(String token) {
        return raw("GET", cfg.apiBase, "/api/bus-line/reservations", token, null);
    }

    public ApiResponse retireSchedule(String adminToken, long scheduleId) {
        return raw("DELETE", cfg.apiBase, "/api/admin/bus/schedules/" + scheduleId, adminToken, null);
    }

    public ApiResponse raw(String method, String base, String path, String token, String jsonBody) {
        long sent = System.nanoTime() / 1_000_000L;
        String outcome;
        int status = 0;
        String rawBody = null;
        JsonNode json = null;
        boolean clientError = false;
        boolean timeout = false;
        String errorClass = null;
        String errorMessage = null;
        try {
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(base + path))
                    .timeout(Duration.ofMillis(requestTimeoutMs))
                    .header("Accept", "application/json");
            if (token != null && !token.isBlank()) {
                b.header("Authorization", "Bearer " + token);
            }
            if (jsonBody != null) {
                b.header("Content-Type", "application/json");
                b.method(method, HttpRequest.BodyPublishers.ofString(jsonBody, StandardCharsets.UTF_8));
            } else {
                b.method(method, HttpRequest.BodyPublishers.noBody());
            }
            HttpResponse<String> resp = http.send(b.build(), HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            status = resp.statusCode();
            rawBody = resp.body();
            json = Json.parse(rawBody);
        } catch (HttpTimeoutException e) {
            timeout = true;
            clientError = true;
            errorClass = "HttpTimeoutException";
            errorMessage = "请求超时(" + requestTimeoutMs + "ms)";
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            clientError = true;
            errorClass = e.getClass().getSimpleName();
            errorMessage = "请求被中断";
        } catch (Exception e) {
            clientError = true;
            errorClass = e.getClass().getSimpleName();
            String msg = e.getMessage() == null ? "" : e.getMessage();
            errorMessage = cfg.redact(Json.truncate(msg, 300));
        }
        long done = System.nanoTime() / 1_000_000L;

        Integer code = json != null && json.has("code") && json.get("code").isNumber() ? json.get("code").asInt() : null;
        String message = json != null ? cfg.redact(Json.truncate(Json.text(json, "message"), 200)) : null;
        Integer remaining = null;
        Long reservationId = null;
        if (json != null) {
            JsonNode data = json.get("data");
            if (data != null && data.isObject()) {
                if (data.has("remaining") && data.get("remaining").isNumber()) remaining = data.get("remaining").asInt();
                if (data.has("reservationId") && data.get("reservationId").isNumber()) reservationId = data.get("reservationId").asLong();
            }
        }
        if (clientError) {
            outcome = timeout ? "TIMEOUT" : "CLIENT_ERROR";
        } else if (status == 429) {
            outcome = "RATE_LIMITED";
        } else if (status == 401) {
            outcome = "UNAUTHENTICATED";
        } else if (status == 403) {
            outcome = "FORBIDDEN";
        } else if (status == 404) {
            outcome = "NOT_FOUND";
        } else if (status == 200) {
            if (code != null && code == 200) {
                outcome = "SUCCESS";
            } else if (message != null && message.contains("已无可预订座位")) {
                outcome = "SOLD_OUT";
            } else {
                outcome = "BUSINESS_REJECT";
            }
        } else if (status == 400) {
            if (message != null && message.contains("已无可预订座位")) {
                outcome = "SOLD_OUT";
            } else {
                outcome = "BUSINESS_REJECT";
            }
        } else if (status >= 500) {
            outcome = "UPSTREAM_ERROR";
        } else {
            outcome = "UNKNOWN";
        }
        String safeRaw = cfg.redact(Json.truncate(rawBody, 500));
        return new ApiResponse(status, safeRaw, json, outcome, code, message, remaining, reservationId,
                clientError, timeout, errorClass, errorMessage, sent, done);
    }

    /** 从 JWT payload 读取 sub（用户 ID）；仅用于归属核对，不记录令牌。 */
    public static Long jwtSubject(String token) {
        try {
            String[] parts = token.split("\\.");
            if (parts.length < 2) return null;
            byte[] payload = Base64.getUrlDecoder().decode(parts[1]);
            JsonNode n = Json.parse(new String(payload, StandardCharsets.UTF_8));
            if (n == null || !n.has("sub")) return null;
            return Long.parseLong(n.get("sub").asText());
        } catch (Exception e) {
            return null;
        }
    }
}
