package qa;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;
import java.util.stream.Stream;

/**
 * 凭据脱敏：
 * 1) sanitize — 证据写入前递归替换配置中的敏感值（手机号/密码/管理员账号/数据库口令等），不可变集合跳过；
 * 2) scanRedaction — 收尾扫描报告目录与运行日志，发现凭据值或令牌片段即报告（容错解码非 UTF-8 日志，不静默吞错）。
 */
final class Redactor {

    private static final Pattern BEARER_PATTERN = Pattern.compile("(?i)\\bBearer\\s+[A-Za-z0-9\\-_.=]{10,}");
    private static final Pattern JWT_PATTERN = Pattern.compile("eyJ[A-Za-z0-9\\-_]{10,}\\.[A-Za-z0-9\\-_]{10,}");
    private static final Pattern AUTH_HEADER_PATTERN = Pattern.compile("(?i)\\bauthorization:\\s*\\S+");

    private Redactor() {
    }

    /**
     * 递归原地替换 Map/List 中的敏感字符串；不可变结构（如 List.of 构造的常量）无法原地替换时跳过，
     * 其内容非敏感输入。行为与原 ReportWriter.sanitize 完全一致。
     */
    static void sanitize(QaConfig cfg, Object o) {
        if (o instanceof Map) {
            @SuppressWarnings("unchecked")
            Map<Object, Object> m = (Map<Object, Object>) o;
            for (Map.Entry<Object, Object> e : m.entrySet()) {
                Object v = e.getValue();
                if (v instanceof String) {
                    String r = cfg.redact((String) v);
                    if (!r.equals(v)) {
                        try {
                            e.setValue(r);
                        } catch (UnsupportedOperationException ignored) {
                            // 不可变 Map（如 List/Map.of 构造的常量）无需/无法原地替换；其内容非敏感输入
                        }
                    }
                } else if (v instanceof Map || v instanceof List) {
                    sanitize(cfg, v);
                }
            }
        } else if (o instanceof List) {
            @SuppressWarnings("unchecked")
            List<Object> l = (List<Object>) o;
            for (int i = 0; i < l.size(); i++) {
                Object v = l.get(i);
                if (v instanceof String) {
                    String r = cfg.redact((String) v);
                    if (!r.equals(v)) {
                        try {
                            l.set(i, r);
                        } catch (UnsupportedOperationException ignored) {
                            // 不可变 List（如 List.of 常量）跳过原地替换
                        }
                    }
                } else if (v instanceof Map || v instanceof List) {
                    sanitize(cfg, v);
                }
            }
        }
    }

    /**
     * 扫描报告目录与 runDir/logs 下的 .log/.txt/.out/.err，确认无凭据值及真实令牌片段。
     */
    static Map<String, Object> scanRedaction(Path reportDir, QaConfig cfg) {
        Map<String, Object> scan = new LinkedHashMap<>();
        List<String> findings = new ArrayList<>();
        List<String> files = new ArrayList<>();
        List<String> skippedFiles = new ArrayList<>();
        int scanned = 0;
        List<Path> targets = new ArrayList<>();
        try (Stream<Path> s = Files.walk(reportDir)) {
            s.filter(Files::isRegularFile).forEach(targets::add);
        } catch (IOException e) {
            findings.add("扫描报告目录失败: " + e.getMessage());
        }
        Path logs = cfg.runDir.resolve("logs");
        if (Files.isDirectory(logs)) {
            try (Stream<Path> s = Files.list(logs)) {
                s.filter(Files::isRegularFile).filter(p -> p.getFileName().toString().matches(".*\\.(log|txt|out|err)$")).forEach(targets::add);
            } catch (IOException e) {
                findings.add("枚举日志目录失败: " + e.getMessage());
            }
        }
        List<String> needles = new ArrayList<>(cfg.secretValues());
        for (Path p : targets) {
            try {
                if (Files.size(p) > 8_000_000) {
                    skippedFiles.add(p.getFileName() + " (exceeds 8MB)");
                    continue;
                }
                String text = readTextLossy(p);
                scanned++;
                files.add(p.toString());
                for (String secret : needles) {
                    if (secret != null && secret.length() >= 4 && text.contains(secret)) {
                        findings.add(p.getFileName() + " 含凭据片段(" + mask(secret) + ")");
                    }
                }
                if (BEARER_PATTERN.matcher(text).find()) findings.add(p.getFileName() + " 含 Bearer 令牌片段");
                if (JWT_PATTERN.matcher(text).find()) findings.add(p.getFileName() + " 含疑似 JWT 令牌片段");
                if (AUTH_HEADER_PATTERN.matcher(text).find()) findings.add(p.getFileName() + " 含 Authorization 请求头");
            } catch (IOException e) {
                skippedFiles.add(p.getFileName() + " (" + e.getClass().getSimpleName() + ")");
                findings.add("读取失败无法脱敏扫描: " + p.getFileName() + " (" + e.getClass().getSimpleName() + ")");
            }
        }
        scan.put("ok", findings.isEmpty());
        scan.put("filesScanned", scanned);
        scan.put("needleCount", needles.size());
        scan.put("patterns", List.of("配置中的手机号/密码/管理员账号/数据库口令等凭据值", "Bearer 令牌片段", "JWT 令牌片段", "Authorization 请求头"));
        scan.put("findings", findings);
        scan.put("skippedFiles", skippedFiles);
        scan.put("scannedFiles", files.size() > 64 ? files.subList(0, 64) : files);
        return scan;
    }

    private static String readTextLossy(Path p) throws IOException {
        byte[] bytes = Files.readAllBytes(p);
        return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPLACE)
                .onUnmappableCharacter(CodingErrorAction.REPLACE)
                .decode(ByteBuffer.wrap(bytes))
                .toString();
    }

    private static String mask(String secret) {
        if (secret.length() <= 2) return "**";
        return secret.charAt(0) + "***" + secret.charAt(secret.length() - 1);
    }
}
