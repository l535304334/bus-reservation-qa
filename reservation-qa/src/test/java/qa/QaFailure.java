package qa;

/** 测试框架内的显式失败，携带稳定原因码（报告与日志使用）。 */
public class QaFailure extends RuntimeException {
    public final String code;

    public QaFailure(String code, String message) {
        super(code + ": " + message);
        this.code = code;
    }

    public QaFailure(String code, String message, Throwable cause) {
        super(code + ": " + message, cause);
        this.code = code;
    }
}
