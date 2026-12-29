package qa;

/**
 * 报告收尾时证据文件为空（attempts.jsonl / ledger.csv / scenarios 缺失）的拒绝异常。
 * 空证据不能被汇总为“通过”，必须让套件失败。
 */
public class MissingEvidenceException extends QaFailure {

    public static final String CODE = "EVIDENCE_MISSING";

    public MissingEvidenceException(String message) {
        super(CODE, message);
    }
}
