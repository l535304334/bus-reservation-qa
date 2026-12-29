package qa;

import java.io.IOException;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;

/**
 * 运行配置：环境变量优先，其次运行目录下的 run.env / readiness.env（只读回退）。
 * 安全校验：只允许本机地址与非默认数据库端口；运行目录/报告目录必须位于仓库工作目录之外。
 */
public final class QaConfig {

    public final String runId;
    public final String suite;
    public final String negativeKind;
    public final Path runDir;
    public final Path reportDir;
    public final String apiBase;
    public final String relayBase;
    public final String redisHost;
    public final int redisPort;
    public final int redisDb;
    public final Db fixtureDb;
    public final Db roDb;
    public final String aPhone;
    public final String bPhone;
    public final String userPassword;
    public final String adminUser;
    public final String adminPassword;
    public final int k03Rounds;
    public final int k07Triggers;
    public final int k08Rounds;
    public final int maxExtraRounds;
    public final long barrierTimeoutMs;
    public final long requestTimeoutMs;
    public final long roundTimeoutMs;

    private final Map<String, String> redactionSecrets = new LinkedHashMap<>();
    private final List<String> secretValues = new ArrayList<>();

    public record Db(String host, int port, String name, String user, String password) {
        public String jdbcUrl() {
            return "jdbc:mysql://" + host + ":" + port + "/" + name
                    + "?useSSL=false&allowPublicKeyRetrieval=true&characterEncoding=UTF-8"
                    + "&connectTimeout=5000&socketTimeout=15000&serverTimezone=Asia/Shanghai"
                    + "&useUnicode=true&rewriteBatchedStatements=false&allowMultiQueries=false";
        }
    }

    private QaConfig(Map<String, String> vars) {
        Path cwd = Paths.get("").toAbsolutePath().normalize();
        this.suite = required(vars, "QA_SUITE", "full").toLowerCase();
        if (!Set.of("smoke", "full", "selftest", "negative", "probe").contains(suite)) {
            throw new QaFailure("QA_CONFIG_INVALID", "QA_SUITE 非法: " + suite);
        }
        this.negativeKind = vars.getOrDefault("QA_NEGATIVE", "").trim().toLowerCase();
        if (suite.equals("negative") && negativeKind.isEmpty()) {
            throw new QaFailure("QA_CONFIG_INVALID", "negative 套件必须指定 QA_NEGATIVE（ledger-disconnect|empty-label|upstream-500|rate-limit）");
        }
        if (suite.equals("negative") && !Set.of("ledger-disconnect", "empty-label", "upstream-500", "rate-limit").contains(negativeKind)) {
            throw new QaFailure("QA_CONFIG_INVALID", "QA_NEGATIVE 非法: " + negativeKind);
        }
        this.runId = required(vars, "QA_RUN_ID", "run");
        if (!runId.matches("[A-Za-z0-9][A-Za-z0-9._-]{0,63}")) {
            throw new QaFailure("QA_CONFIG_INVALID", "QA_RUN_ID 只允许字母数字._-: " + runId);
        }
        String runDirRaw = vars.get("QA_RUN_DIR");
        if (runDirRaw == null || runDirRaw.isBlank()) {
            runDirRaw = Paths.get(System.getProperty("user.home"), "karate-qa-runs", runId).toString();
        }
        this.runDir = Paths.get(runDirRaw).toAbsolutePath().normalize();
        String reportDirRaw = vars.get("QA_REPORT_DIR");
        if (reportDirRaw == null || reportDirRaw.isBlank()) {
            reportDirRaw = runDir.resolve("reports").resolve(runId).toString();
        }
        Path baseReportDir = Paths.get(reportDirRaw).toAbsolutePath().normalize();
        // selftest 与负向自检使用独立子目录，避免同一 RunId 先跑 full/smoke 后再跑自检时报告目录非空冲突
        if ("selftest".equals(suite)) {
            baseReportDir = baseReportDir.resolve("selftest");
        } else if ("negative".equals(suite)) {
            baseReportDir = baseReportDir.resolve("negative-" + negativeKind);
        }
        this.reportDir = baseReportDir;
        if (runDir.startsWith(cwd) || reportDir.startsWith(cwd)) {
            throw new QaFailure("QA_CONFIG_INVALID", "运行目录/报告目录不得位于仓库工作目录内: runDir=" + runDir + " reportDir=" + reportDir);
        }
        this.apiBase = trimSlash(vars.getOrDefault("QA_API_BASE", "http://127.0.0.1:18088"));
        this.relayBase = trimSlash(vars.getOrDefault("QA_RELAY_BASE", "http://127.0.0.1:18089"));
        validateLoopback("QA_API_BASE", apiBase);
        validateLoopback("QA_RELAY_BASE", relayBase);
        if (uriPort(apiBase) == 18089 || uriPort(relayBase) != 18089) {
            throw new QaFailure("QA_CONFIG_INVALID", "转发器必须为 127.0.0.1:18089 且不能与后端混用: relayBase=" + relayBase);
        }
        this.redisHost = first(vars, "QA_REDIS_HOST", "REDIS_HOST", "127.0.0.1");
        this.redisPort = intVal(first(vars, "QA_REDIS_PORT", "REDIS_PORT", "16389"), "QA_REDIS_PORT");
        this.redisDb = intVal(vars.getOrDefault("QA_REDIS_DB", "0"), "QA_REDIS_DB");
        if (!Set.of("127.0.0.1", "localhost", "::1").contains(redisHost) || redisPort == 6379 || redisPort <= 0 || redisPort > 65535) {
            throw new QaFailure("QA_CONFIG_INVALID", "Redis 必须为本机独立端口（不得使用 6379）: " + redisHost + ":" + redisPort);
        }
        String dbHost = first(vars, "QA_FIXTURE_DB_HOST", "QA_DB_HOST", "127.0.0.1");
        int dbPort = intVal(first(vars, "QA_FIXTURE_DB_PORT", "QA_DB_PORT", "13316"), "QA_FIXTURE_DB_PORT");
        String dbName = first(vars, "QA_FIXTURE_DB_NAME", "QA_DB_IT", "smart_travel_it");
        String fixUser = first(vars, "QA_FIXTURE_DB_USER", "MYSQL_FIXTURE_USER", "");
        String fixPass = first(vars, "QA_FIXTURE_DB_PASS", "MYSQL_FIXTURE_PASS", "");
        this.fixtureDb = new Db(dbHost, dbPort, dbName, fixUser, fixPass);
        String roHost = first(vars, "QA_READONLY_DB_HOST", "QA_DB_HOST", "127.0.0.1");
        int roPort = intVal(first(vars, "QA_READONLY_DB_PORT", "QA_DB_PORT", "13316"), "QA_READONLY_DB_PORT");
        String roName = first(vars, "QA_READONLY_DB_NAME", "QA_DB_IT", "smart_travel_it");
        String roUser = first(vars, "QA_READONLY_DB_USER", "MYSQL_READONLY_USER", "");
        String roPass = first(vars, "QA_READONLY_DB_PASS", "MYSQL_READONLY_PASS", "");
        this.roDb = new Db(roHost, roPort, roName, roUser, roPass);
        validateDb("QA_FIXTURE_DB", fixtureDb);
        validateDb("QA_READONLY_DB", roDb);
        if (fixtureDb.port != roDb.port || !fixtureDb.name.equals(roDb.name)) {
            throw new QaFailure("QA_CONFIG_INVALID", "夹具库与只读库必须指向同一联调库实例");
        }
        this.aPhone = required(vars, "JIANGNAN_TEST_PASSENGER", "");
        this.bPhone = required(vars, "JIANGNAN_TEST_OTHER_PASSENGER", "");
        this.userPassword = required(vars, "JIANGNAN_TEST_PASSWORD", "");
        this.adminUser = required(vars, "JIANGNAN_TEST_ADMIN", "");
        this.adminPassword = required(vars, "JIANGNAN_TEST_ADMIN_PASSWORD", "");
        if (aPhone.equals(bPhone)) {
            throw new QaFailure("QA_CONFIG_INVALID", "A/B 两名乘客手机号不能相同");
        }
        this.k03Rounds = intVal(vars.getOrDefault("QA_K03_ROUNDS", "30"), "QA_K03_ROUNDS");
        this.k07Triggers = intVal(vars.getOrDefault("QA_K07_TRIGGERS", "10"), "QA_K07_TRIGGERS");
        this.k08Rounds = intVal(vars.getOrDefault("QA_K08_ROUNDS", "10"), "QA_K08_ROUNDS");
        this.maxExtraRounds = intVal(vars.getOrDefault("QA_MAX_EXTRA_ROUNDS", "5"), "QA_MAX_EXTRA_ROUNDS");
        if (k03Rounds < 30 || k07Triggers < 10 || k08Rounds < 10 || maxExtraRounds < 0 || maxExtraRounds > 20) {
            throw new QaFailure("QA_CONFIG_INVALID", "K03 至少 30 轮、K07 至少 10 次、K08 至少 10 轮、补跑上限 0..20");
        }
        this.barrierTimeoutMs = longVal(vars.getOrDefault("QA_BARRIER_TIMEOUT_MS", "5000"), "QA_BARRIER_TIMEOUT_MS");
        this.requestTimeoutMs = longVal(vars.getOrDefault("QA_REQUEST_TIMEOUT_MS", "10000"), "QA_REQUEST_TIMEOUT_MS");
        this.roundTimeoutMs = longVal(vars.getOrDefault("QA_ROUND_TIMEOUT_MS", "30000"), "QA_ROUND_TIMEOUT_MS");
        if (barrierTimeoutMs < 1000 || requestTimeoutMs < 2000 || roundTimeoutMs < 5000) {
            throw new QaFailure("QA_CONFIG_INVALID", "超时阈值过小");
        }
        redactionSecrets.put("aPhone", aPhone);
        redactionSecrets.put("bPhone", bPhone);
        redactionSecrets.put("userPassword", userPassword);
        redactionSecrets.put("adminUser", adminUser);
        redactionSecrets.put("adminPassword", adminPassword);
        redactionSecrets.put("fixtureDbPassword", fixtureDb.password());
        redactionSecrets.put("roDbPassword", roDb.password());
        for (Map.Entry<String, String> e : redactionSecrets.entrySet()) {
            if (e.getValue() != null && e.getValue().length() >= 4) {
                secretValues.add(e.getValue());
            }
        }
    }

    public static QaConfig load() {
        Map<String, String> vars = new LinkedHashMap<>();
        String runId = System.getenv("QA_RUN_ID");
        Path runDir = null;
        if (System.getenv("QA_RUN_DIR") != null && !System.getenv("QA_RUN_DIR").isBlank()) {
            runDir = Paths.get(System.getenv("QA_RUN_DIR")).toAbsolutePath().normalize();
        } else if (runId != null && !runId.isBlank()) {
            runDir = Paths.get(System.getProperty("user.home"), "karate-qa-runs", runId).toAbsolutePath().normalize();
        }
        if (runDir != null) {
            loadEnvFile(runDir.resolve("run.env"), vars);
            loadEnvFile(runDir.resolve("readiness.env"), vars);
            loadEnvFile(runDir.resolve("secrets").resolve("run.env"), vars);
            loadEnvFile(runDir.resolve("secrets").resolve("readiness.env"), vars);
            String fixtureEnv = System.getenv("QA_FIXTURE_ENV_FILE");
            if (fixtureEnv == null || fixtureEnv.isBlank()) {
                fixtureEnv = vars.get("QA_FIXTURE_ENV_FILE");
            }
            if (fixtureEnv != null && !fixtureEnv.isBlank()) {
                loadEnvFile(Paths.get(fixtureEnv).toAbsolutePath().normalize(), vars);
            }
        }
        // 环境变量最高优先级
        vars.putAll(System.getenv());
        return new QaConfig(vars);
    }

    private static void loadEnvFile(Path file, Map<String, String> target) {
        if (!Files.isRegularFile(file)) return;
        try {
            for (String line : Files.readAllLines(file, StandardCharsets.UTF_8)) {
                String s = line.trim();
                if (s.isEmpty() || s.startsWith("#")) continue;
                if (s.startsWith("export ")) s = s.substring(7).trim();
                int idx = s.indexOf('=');
                if (idx <= 0) continue;
                String k = s.substring(0, idx).trim();
                String v = s.substring(idx + 1).trim();
                if ((v.startsWith("\"") && v.endsWith("\"") && v.length() >= 2) || (v.startsWith("'") && v.endsWith("'") && v.length() >= 2)) {
                    v = v.substring(1, v.length() - 1);
                }
                target.putIfAbsent(k, v);
            }
        } catch (IOException e) {
            throw new QaFailure("QA_CONFIG_INVALID", "读取环境文件失败: " + file + " : " + e.getMessage());
        }
    }

    private static String required(Map<String, String> vars, String key, String def) {
        String v = vars.get(key);
        if (v == null || v.isBlank()) {
            if (def != null && !def.isEmpty()) return def;
            throw new QaFailure("QA_CONFIG_INVALID", "缺少必需配置: " + key);
        }
        return v.trim();
    }

    private static String first(Map<String, String> vars, String key1, String key2, String def) {
        String v = vars.get(key1);
        if (v != null && !v.isBlank()) return v.trim();
        v = vars.get(key2);
        if (v != null && !v.isBlank()) return v.trim();
        return def;
    }

    private static String trimSlash(String s) {
        String t = s.trim();
        while (t.endsWith("/")) t = t.substring(0, t.length() - 1);
        return t;
    }

    private static int intVal(String v, String name) {
        try {
            return Integer.parseInt(v.trim());
        } catch (Exception e) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 必须为整数: " + v);
        }
    }

    private static long longVal(String v, String name) {
        try {
            return Long.parseLong(v.trim());
        } catch (Exception e) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 必须为整数: " + v);
        }
    }

    private static void validateLoopback(String name, String base) {
        try {
            URI u = URI.create(base);
            if (!"http".equalsIgnoreCase(u.getScheme())) {
                throw new QaFailure("QA_CONFIG_INVALID", name + " 只允许 http:// 本机地址: " + base);
            }
            String host = u.getHost();
            if (host == null || !Set.of("127.0.0.1", "localhost", "::1", "[::1]").contains(host)) {
                throw new QaFailure("QA_CONFIG_INVALID", name + " 只允许回环地址: " + base);
            }
            int port = u.getPort();
            if (port == 3306 || port == 6379 || port == 8080 || port <= 0) {
                throw new QaFailure("QA_CONFIG_INVALID", name + " 端口不得为默认库/默认服务端口: " + base);
            }
        } catch (QaFailure f) {
            throw f;
        } catch (Exception e) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 非法 URL: " + base);
        }
    }

    private static int uriPort(String base) {
        int p = URI.create(base).getPort();
        return p > 0 ? p : 80;
    }

    private static void validateDb(String name, Db db) {
        if (!Set.of("127.0.0.1", "localhost", "::1").contains(db.host)) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 只允许本机数据库主机: " + db.host);
        }
        if (db.port == 3306 || db.port == 6379 || db.port <= 0 || db.port > 65535) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 不得使用默认库端口: " + db.port);
        }
        if (db.name == null || !db.name.matches("[A-Za-z0-9_]{1,64}")) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 库名非法: " + db.name);
        }
        if (db.user == null || db.user.isBlank() || db.password == null) {
            throw new QaFailure("QA_CONFIG_INVALID", name + " 账号未配置（请检查 verify.ps1 注入的 QA_FIXTURE_DB_*/QA_READONLY_DB_*）");
        }
    }

    public String redact(String s) {
        if (s == null) return null;
        String r = s;
        for (String secret : secretValues) {
            if (secret != null && !secret.isEmpty()) {
                r = r.replace(secret, "***");
            }
        }
        return r;
    }

    public boolean containsSecret(String s) {
        if (s == null) return false;
        for (String secret : secretValues) {
            if (secret != null && secret.length() >= 4 && s.contains(secret)) return true;
        }
        return false;
    }

    public List<String> secretValues() {
        return secretValues;
    }

    public Map<String, String> secretMap() {
        return redactionSecrets;
    }
}
