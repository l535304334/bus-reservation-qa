package qa;

/**
 * 角色/归属标签为空时的证据写入拒绝异常。
 * 错误码固定为 K12_EMPTY_LABEL（负向自测 upstream 的 empty-label 分支据此判定“已拒绝”）。
 */
public class BlankLabelException extends QaFailure {

    public static final String CODE = "K12_EMPTY_LABEL";

    public BlankLabelException(String message) {
        super(CODE, message);
    }
}
