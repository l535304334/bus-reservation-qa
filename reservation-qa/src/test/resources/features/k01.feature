@full
Feature: K01 未认证预订被拒绝

  未登录（不携带任何令牌）调用 POST /api/bus-line/reserve，必须被拒绝（401/UNAUTHENTICATED）
  且只读对账确认有效记录数与余座不变。

  @full
  Scenario: K01 未认证预订被拒绝且零写入
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K01'))
    * assert result.passed == true
    * assert result.expectedOutcome == 'UNAUTHENTICATED'
    * assert result.expectedZeroWrites == true
    * assert result.validRounds == 1
    * assert result.invariantViolations == 0
