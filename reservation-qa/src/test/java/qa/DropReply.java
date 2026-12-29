package qa;

import com.fasterxml.jackson.databind.JsonNode;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicLong;
import java.util.function.Consumer;

/**
 * 受控故障转发器（仅在测试 JVM 内、仅回环）：只监听 127.0.0.1:18089，只转发
 * POST /api/bus-line/reserve 到固定本机后端 127.0.0.1:18088。
 * 每轮只对指定 scheduleId 的一个目标请求生效一次：
 *  - DROP_AFTER_COMMIT：转发→上游成功→独立只读连接读到已提交记录→不返回正文直接断连；
 *  - DROP_BEFORE_FORWARD：记录请求后、转发前直接断连（后端无请求）。
 * 事件（upstreamSuccess / clientError / retry）写入 relay-events.jsonl。
 */
public final class DropReply {

    public enum Mode {PASS_THROUGH, DROP_AFTER_COMMIT, DROP_BEFORE_FORWARD}

    private final QaConfig cfg;
    private final String upstreamBase;
    private final int port;
    private final LedgerReader ledger;
    private final Consumer<Map<String, Object>> eventSink;
    private final HttpClient client;
    private final AtomicLong seq = new AtomicLong(0);
    private final List<Map<String, Object>> currentEvents = new ArrayList<>();
    private ServerSocket serverSocket;
    private ExecutorService workers;
    private volatile boolean running;

    private Mode mode = Mode.PASS_THROUGH;
    private long targetScheduleId = -1;
    private int dropsRemaining = 0;
    private boolean dropped = false;
    private String contextCaseId = "";
    private int contextRound = 0;
    private Map<String, String> tokenRoles = new LinkedHashMap<>();

    public DropReply(QaConfig cfg, String upstreamBase, LedgerReader ledger, Consumer<Map<String, Object>> eventSink) {
        this.cfg = cfg;
        this.upstreamBase = upstreamBase;
        this.port = URI.create(cfg.relayBase).getPort();
        this.ledger = ledger;
        this.eventSink = eventSink;
        this.client = HttpClient.newBuilder()
                .version(HttpClient.Version.HTTP_1_1)
                .connectTimeout(Duration.ofSeconds(3))
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();
    }

    public synchronized void start() {
        if (running) return;
        try {
            serverSocket = new ServerSocket();
            serverSocket.setReuseAddress(true);
            serverSocket.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), port), 50);
        } catch (IOException e) {
            throw new QaFailure("RELAY_BIND", "转发器无法监听 127.0.0.1:" + port + " : " + e.getMessage(), e);
        }
        workers = Executors.newCachedThreadPool(r -> {
            Thread t = new Thread(r, "drop-reply-worker");
            t.setDaemon(true);
            return t;
        });
        running = true;
        Thread accept = new Thread(() -> {
            while (running) {
                try {
                    Socket s = serverSocket.accept();
                    workers.submit(() -> handleConnection(s));
                } catch (IOException e) {
                    if (running) {
                        // 监听关闭或瞬时错误：继续或退出
                        if (serverSocket.isClosed()) break;
                    }
                }
            }
        }, "drop-reply-accept");
        accept.setDaemon(true);
        accept.start();
    }

    public synchronized void stop() {
        running = false;
        if (serverSocket != null) {
            try {
                serverSocket.close();
            } catch (IOException ignored) {
            }
        }
        if (workers != null) workers.shutdownNow();
    }

    /** 每轮开始前布防：重置事件与故障状态；仅对匹配 scheduleId 的 reserve 生效一次。 */
    public synchronized void arm(Mode m, long scheduleId, int dropCount, String caseId, int round, Map<String, String> tokenToRole) {
        this.mode = m;
        this.targetScheduleId = scheduleId;
        this.dropsRemaining = dropCount;
        this.dropped = false;
        this.contextCaseId = caseId;
        this.contextRound = round;
        this.tokenRoles = tokenToRole == null ? new LinkedHashMap<>() : new LinkedHashMap<>(tokenToRole);
        synchronized (currentEvents) {
            currentEvents.clear();
        }
        seq.set(0);
    }

    public synchronized void disarm() {
        this.mode = Mode.PASS_THROUGH;
        this.targetScheduleId = -1;
        this.dropsRemaining = 0;
    }

    public List<Map<String, Object>> currentEvents() {
        synchronized (currentEvents) {
            return new ArrayList<>(currentEvents);
        }
    }

    private void handleConnection(Socket socket) {
        try (Socket s = socket) {
            s.setSoTimeout(10_000);
            InputStream in = s.getInputStream();
            OutputStream out = s.getOutputStream();
            byte[] head = readHead(in);
            if (head == null) return;
            String text = new String(head, StandardCharsets.ISO_8859_1);
            String[] lines = text.split("\r\n");
            String[] requestLine = lines[0].split(" ");
            if (requestLine.length < 2) {
                writeResponse(out, 400, "{\"code\":400,\"message\":\"bad request\",\"data\":null}");
                return;
            }
            String method = requestLine[0];
            String path = requestLine[1];
            Map<String, String> headers = new LinkedHashMap<>();
            for (int i = 1; i < lines.length; i++) {
                int idx = lines[i].indexOf(':');
                if (idx > 0) headers.put(lines[i].substring(0, idx).trim().toLowerCase(), lines[i].substring(idx + 1).trim());
            }
            int contentLength = 0;
            if (headers.containsKey("content-length")) {
                try {
                    contentLength = Integer.parseInt(headers.get("content-length"));
                } catch (NumberFormatException ignored) {
                }
            }
            if (contentLength < 0 || contentLength > 1_000_000) {
                writeResponse(out, 400, "{\"code\":400,\"message\":\"bad request\",\"data\":null}");
                return;
            }
            byte[] body = in.readNBytes(contentLength);
            if (!"POST".equalsIgnoreCase(method) || !"/api/bus-line/reserve".equals(path)) {
                writeResponse(out, 404, "{\"code\":404,\"message\":\"relay route not found\",\"data\":null}");
                return;
            }
            JsonNode json = Json.parse(new String(body, StandardCharsets.UTF_8));
            Long scheduleId = json != null && json.has("scheduleId") && json.get("scheduleId").isNumber() ? json.get("scheduleId").asLong() : null;
            if (scheduleId == null) {
                writeResponse(out, 400, "{\"code\":400,\"message\":\"bad request\",\"data\":null}");
                return;
            }
            String auth = headers.getOrDefault("authorization", "");
            String token = auth.startsWith("Bearer ") ? auth.substring(7) : "";
            handleReserve(s, in, out, body, scheduleId, token);
        } catch (IOException ignored) {
            // 客户端提前断开等情况：不记录正文，避免噪声
        } catch (RuntimeException e) {
            // 转发器内部异常不得影响主流程判定；事件中仅记录原因类别
            try {
                emit("relayError", "", 0, null, null, null, null, 0, cfg.redact(Json.truncate(e.getClass().getSimpleName() + ": " + e.getMessage(), 200)));
            } catch (RuntimeException ignored) {
            }
        }
    }

    private void handleReserve(Socket socket, InputStream in, OutputStream out, byte[] body, long scheduleId, String token) throws IOException {
        Mode m;
        long target;
        int remaining;
        boolean wasDropped;
        int round;
        String caseId;
        Map<String, String> roles;
        synchronized (this) {
            m = mode;
            target = targetScheduleId;
            remaining = dropsRemaining;
            wasDropped = dropped;
            round = contextRound;
            caseId = contextCaseId;
            roles = tokenRoles;
        }
        String role = roles.getOrDefault(token, "");
        if (m == Mode.PASS_THROUGH || scheduleId != target) {
            forwardAndReply(socket, out, body, scheduleId, token, false, role, round, caseId);
            return;
        }
        if (remaining > 0) {
            synchronized (this) {
                if (dropsRemaining <= 0) {
                    // 并发下已被其他请求消耗：走透传
                    remaining = 0;
                } else {
                    dropsRemaining--;
                    dropped = true;
                }
            }
            if (remaining > 0) {
                if (m == Mode.DROP_BEFORE_FORWARD) {
                    emit("clientError", role, round, caseId, scheduleId, null, null, null, "dropped-before-forward");
                    closeAbrupt(socket);
                    return;
                }
                // DROP_AFTER_COMMIT
                Long expectedUserId = null;
                try {
                    expectedUserId = ApiClient.jwtSubject(token);
                } catch (RuntimeException e) {
                    expectedUserId = null;
                }
                long start = System.nanoTime() / 1_000_000L;
                ApiClient.ApiResponse upstream = forward(body, token);
                long latency = System.nanoTime() / 1_000_000L - start;
                Long reservationId = upstream.json() != null ? extractReservationId(upstream.json()) : null;
                boolean upstreamSuccess = upstream.httpStatus() == 200 && reservationId != null;
                if (upstreamSuccess) {
                    boolean commitObserved = false;
                    long deadline = System.currentTimeMillis() + 3000;
                    while (System.currentTimeMillis() < deadline) {
                        try {
                            Snapshot.Row row = ledger.findRow(scheduleId, reservationId);
                            if (row != null && (expectedUserId == null || row.userId == expectedUserId)) {
                                commitObserved = true;
                                break;
                            }
                        } catch (RuntimeException e) {
                            break;
                        }
                        try {
                            Thread.sleep(25);
                        } catch (InterruptedException ie) {
                            Thread.currentThread().interrupt();
                            break;
                        }
                    }
                    emit("upstreamSuccess", role, round, caseId, scheduleId, reservationId, upstream.httpStatus(), 200, commitObserved, latency);
                    if (commitObserved) {
                        emit("clientError", role, round, caseId, scheduleId, reservationId, null, null, "dropped-after-commit");
                        closeAbrupt(socket);
                        return;
                    }
                    // 无法确认提交：不丢响应，原样返回，便于外层把该轮判为无效
                    writeRawResponse(out, upstream.httpStatus(), upstream.rawBody());
                    return;
                }
                writeRawResponse(out, upstream.httpStatus(), upstream.rawBody());
                return;
            }
        }
        // 掉线后的重试：透传，并记录 retry 事件
        forwardAndReply(socket, out, body, scheduleId, token, true, role, round, caseId);
    }

    private void forwardAndReply(Socket socket, OutputStream out, byte[] body, long scheduleId, String token,
                                 boolean isRetry, String role, int round, String caseId) throws IOException {
        long start = System.nanoTime() / 1_000_000L;
        ApiClient.ApiResponse upstream = forward(body, token);
        long latency = System.nanoTime() / 1_000_000L - start;
        if (isRetry) {
            Long reservationId = upstream.json() != null ? extractReservationId(upstream.json()) : null;
            emit("retry", role, round, caseId, scheduleId, reservationId, upstream.httpStatus(),
                    upstream.businessCode(), null, latency);
        }
        writeRawResponse(out, upstream.httpStatus(), upstream.rawBody());
    }

    private ApiClient.ApiResponse forward(byte[] body, String token) {
        try {
            HttpRequest.Builder b = HttpRequest.newBuilder(URI.create(upstreamBase + "/api/bus-line/reserve"))
                    .timeout(Duration.ofMillis(cfg.requestTimeoutMs))
                    .header("Content-Type", "application/json")
                    .header("Accept", "application/json")
                    .POST(HttpRequest.BodyPublishers.ofByteArray(body));
            if (token != null && !token.isBlank()) b.header("Authorization", "Bearer " + token);
            HttpResponse<String> resp = client.send(b.build(), HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
            JsonNode json = Json.parse(resp.body());
            Integer code = json != null && json.has("code") && json.get("code").isNumber() ? json.get("code").asInt() : null;
            Long rid = json != null ? extractReservationId(json) : null;
            String outcome = resp.statusCode() == 200 && code != null && code == 200 ? "SUCCESS" : "OTHER";
            return new ApiClient.ApiResponse(resp.statusCode(), cfg.redact(Json.truncate(resp.body(), 500)), json, outcome,
                    code, cfg.redact(Json.truncate(Json.text(json, "message"), 200)), null, rid,
                    false, false, null, null, 0, 0);
        } catch (Exception e) {
            String msg = cfg.redact(Json.truncate(e.getClass().getSimpleName() + ": " + (e.getMessage() == null ? "" : e.getMessage()), 200));
            return new ApiClient.ApiResponse(0, "{\"code\":502,\"message\":\"" + msg.replace("\"", "'") + "\",\"data\":null}", null,
                    "UPSTREAM_ERROR", null, msg, null, null, false, false, e.getClass().getSimpleName(), msg, 0, 0);
        }
    }

    private static Long extractReservationId(JsonNode root) {
        JsonNode data = root.get("data");
        if (data != null && data.isObject() && data.has("reservationId") && data.get("reservationId").isNumber()) {
            return data.get("reservationId").asLong();
        }
        return null;
    }

    private void emit(String event, String role, int round, String caseId, Long scheduleId, Long reservationId,
                      Integer upstreamHttpStatus, Integer upstreamBusinessCode, String detail) {
        emit(event, role, round, caseId, scheduleId, reservationId, upstreamHttpStatus, upstreamBusinessCode, null, 0, detail);
    }

    private void emit(String event, String role, int round, String caseId, Long scheduleId, Long reservationId,
                      Integer upstreamHttpStatus, Integer upstreamBusinessCode, Boolean commitObserved, long latencyMs) {
        emit(event, role, round, caseId, scheduleId, reservationId, upstreamHttpStatus, upstreamBusinessCode, commitObserved, latencyMs, null);
    }

    private void emit(String event, String role, int round, String caseId, Long scheduleId, Long reservationId,
                      Integer upstreamHttpStatus, Integer upstreamBusinessCode, Boolean commitObserved, long latencyMs, String detail) {
        Map<String, Object> ev = new LinkedHashMap<>();
        ev.put("runId", cfg.runId);
        ev.put("caseId", caseId);
        ev.put("round", round);
        ev.put("seq", seq.incrementAndGet());
        ev.put("event", event);
        ev.put("role", role == null || role.isEmpty() ? null : role);
        ev.put("scheduleId", scheduleId);
        ev.put("reservationId", reservationId);
        ev.put("upstreamHttpStatus", upstreamHttpStatus);
        ev.put("upstreamBusinessCode", upstreamBusinessCode);
        ev.put("commitObserved", commitObserved);
        ev.put("latencyMs", latencyMs > 0 ? latencyMs : null);
        ev.put("detail", detail);
        ev.put("epochMs", System.currentTimeMillis());
        synchronized (currentEvents) {
            currentEvents.add(ev);
        }
        if (eventSink != null) {
            try {
                eventSink.accept(ev);
            } catch (RuntimeException ignored) {
            }
        }
    }

    private static byte[] readHead(InputStream in) throws IOException {
        ByteArrayOutputStream buf = new ByteArrayOutputStream();
        int b;
        int matched = 0;
        while ((b = in.read()) != -1) {
            buf.write(b);
            if (matched == 0 && b == '\r') matched = 1;
            else if (matched == 1 && b == '\n') matched = 2;
            else if (matched == 2 && b == '\r') matched = 3;
            else if (matched == 3 && b == '\n') break;
            else matched = b == '\r' ? 1 : 0;
            if (buf.size() > 32_768) return null;
        }
        if (buf.size() == 0) return null;
        return buf.toByteArray();
    }

    private void closeAbrupt(Socket socket) {
        try {
            socket.setSoLinger(true, 0);
        } catch (Exception ignored) {
        }
        try {
            socket.close();
        } catch (IOException ignored) {
        }
    }

    private void writeRawResponse(OutputStream out, int status, String body) throws IOException {
        if (body == null) body = "";
        byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
        String reason = switch (status) {
            case 200 -> "OK";
            case 400 -> "Bad Request";
            case 401 -> "Unauthorized";
            case 403 -> "Forbidden";
            case 404 -> "Not Found";
            case 429 -> "Too Many Requests";
            case 500 -> "Internal Server Error";
            default -> "OK";
        };
        String head = "HTTP/1.1 " + status + " " + reason + "\r\n"
                + "Content-Type: application/json;charset=UTF-8\r\n"
                + "Content-Length: " + bytes.length + "\r\n"
                + "Connection: close\r\n\r\n";
        out.write(head.getBytes(StandardCharsets.ISO_8859_1));
        out.write(bytes);
        out.flush();
    }

    private void writeResponse(OutputStream out, int status, String body) throws IOException {
        writeRawResponse(out, status, body);
    }
}
