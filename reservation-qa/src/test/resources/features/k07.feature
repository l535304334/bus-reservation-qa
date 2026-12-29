@full
Feature: K07 提交已确认后丢响应 + 重试幂等

  单座班次 A 经本地转发器提交 /reserve：上游 200 且只读连接确认落库后，转发器 RST 丢弃响应；
  A 显式重试必须返回同一 ID，只读对账恰 1 条有效记录、余座 0。
  上游未确认/未丢响应/未触发时该轮无效并补跑（10 次有效触发）。

  @smoke @full
  Scenario: K07 提交已确认后丢响应 + 重试幂等
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K07'))
    * assert result.passed == true
    * assert result.validTriggers == 10
    * assert result.invariantViolations == 0
    * assert result.totalRounds == result.preRegisteredTriggers + result.extraRoundsUsed
    * assert result.validTriggers + result.invalidTriggers == result.totalRounds
    * assert result.invalidTriggers == result.extraRoundsUsed
    * assert result.invalidTriggers >= result.timeoutRounds
    * assert result.invalidTriggers >= result.rateLimitedRounds
