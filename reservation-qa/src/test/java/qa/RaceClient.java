package qa;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.function.Supplier;

/**
 * 并发竞争客户端：单调时钟 + CountDownLatch 屏障 + 每请求/整轮超时。
 * 屏障超时、整轮超时都会被记录并使该轮无效，不会静默重发请求。
 */
public final class RaceClient {

    public record Participant(String role, String phase, Supplier<ApiClient.ApiResponse> call) {
    }

    public record Outcome(String role, String phase, ApiClient.ApiResponse response,
                          long sentMonoMs, long doneMonoMs, String failureClass, String failureMessage) {
        public boolean completed() {
            return response != null && failureClass == null;
        }

        public String outcome() {
            if (response != null && failureClass == null) return response.outcome();
            if ("RoundTimeout".equals(failureClass)) return "TIMEOUT";
            return "CLIENT_ERROR";
        }

        public int httpStatus() {
            return response == null ? 0 : response.httpStatus();
        }
    }

    public record RaceResult(List<Outcome> outcomes, boolean barrierTimedOut, boolean roundTimedOut,
                             boolean overlapped, long barrierWindowMs, long startMonoMs, long endMonoMs) {
        public long durationMs() {
            return endMonoMs - startMonoMs;
        }
    }

    private RaceClient() {
    }

    /**
     * 同时发起多路请求。屏障最多等待 barrierTimeoutMs 全部就绪；所有请求必须在一个整轮超时内结束。
     */
    public static RaceResult race(List<Participant> participants, long barrierTimeoutMs, long roundTimeoutMs) {
        int n = participants.size();
        long start = System.nanoTime() / 1_000_000L;
        CountDownLatch ready = new CountDownLatch(n);
        CountDownLatch go = new CountDownLatch(1);
        ExecutorService pool = Executors.newFixedThreadPool(n, r -> {
            Thread t = new Thread(r, "race-client");
            t.setDaemon(true);
            return t;
        });
        List<Future<Outcome>> futures = new ArrayList<>();
        try {
            for (Participant p : participants) {
                futures.add(pool.submit(() -> {
                    ready.countDown();
                    boolean released = go.await(barrierTimeoutMs, TimeUnit.MILLISECONDS);
                    if (!released) {
                        return new Outcome(p.role(), p.phase(), null, 0, 0, "BarrierTimeout", "等待并发屏障超时(" + barrierTimeoutMs + "ms)");
                    }
                    long sent = System.nanoTime() / 1_000_000L;
                    ApiClient.ApiResponse resp = null;
                    String failClass = null;
                    String failMsg = null;
                    try {
                        resp = p.call().get();
                    } catch (Throwable t) {
                        failClass = t instanceof QaFailure ? ((QaFailure) t).code : t.getClass().getSimpleName();
                        failMsg = t.getMessage() == null ? "" : Json.truncate(t.getMessage(), 300);
                    }
                    long done = System.nanoTime() / 1_000_000L;
                    return new Outcome(p.role(), p.phase(), resp, sent, done, failClass, failMsg);
                }));
            }
            boolean barrierTimedOut = !ready.await(barrierTimeoutMs, TimeUnit.MILLISECONDS);
            go.countDown();
            List<Outcome> outcomes = new ArrayList<>();
            boolean roundTimedOut = false;
            long deadline = start + roundTimeoutMs;
            for (int i = 0; i < n; i++) {
                Future<Outcome> f = futures.get(i);
                long remain = Math.max(1, deadline - System.nanoTime() / 1_000_000L);
                try {
                    outcomes.add(f.get(remain, TimeUnit.MILLISECONDS));
                } catch (TimeoutException te) {
                    roundTimedOut = true;
                    f.cancel(true);
                    Participant p = participants.get(i);
                    outcomes.add(new Outcome(p.role(), p.phase(), null, 0, System.nanoTime() / 1_000_000L,
                            "RoundTimeout", "整轮超时(" + roundTimeoutMs + "ms)，请求未完成"));
                } catch (Exception e) {
                    roundTimedOut = true;
                    Participant p = participants.get(i);
                    outcomes.add(new Outcome(p.role(), p.phase(), null, 0, System.nanoTime() / 1_000_000L,
                            "TaskFailure", Json.truncate(String.valueOf(e.getMessage()), 200)));
                }
            }
            boolean allCompleted = outcomes.stream().allMatch(Outcome::completed);
            boolean overlapped = false;
            long window = 0;
            if (allCompleted) {
                long maxSent = Long.MIN_VALUE;
                long minDone = Long.MAX_VALUE;
                for (Outcome o : outcomes) {
                    maxSent = Math.max(maxSent, o.sentMonoMs());
                    minDone = Math.min(minDone, o.doneMonoMs());
                }
                overlapped = maxSent < minDone;
                window = minDone - maxSent;
            }
            long end = System.nanoTime() / 1_000_000L;
            return new RaceResult(outcomes, barrierTimedOut, roundTimedOut, overlapped, window, start, end);
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            throw new QaFailure("RACE_INTERRUPTED", "并发竞争被中断");
        } finally {
            pool.shutdownNow();
        }
    }
}
