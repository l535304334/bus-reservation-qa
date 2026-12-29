@full
Feature: K08 转发前中断

  单座班次 A 经本地转发器提交 /reserve：转发器在转发上游前中断连接；
  只读对账首先确认零写入（0 条记录、余座不变），A 显式重试后恰落 1 条记录、余座 0。

  @full
  Scenario: K08 转发前中断零写入、重试后恰一笔
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K08'))
    * assert result.passed == true
    * assert result.preRegisteredRounds == 10
    * assert result.validRounds == 10
    * assert result.invariantViolations == 0
    * assert result.totalRounds == result.preRegisteredRounds + result.extraRoundsUsed
    * assert result.validRounds + result.invalidRounds == result.totalRounds
    * assert result.invalidRounds == result.extraRoundsUsed
    * assert result.invalidRounds >= result.timeoutRounds
    * assert result.invalidRounds >= result.rateLimitedRounds
