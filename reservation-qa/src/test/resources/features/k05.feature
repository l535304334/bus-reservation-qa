@full
Feature: K05 售罄后重复预订无新增

  单座班次 A 预订成功 X → B 再订收到 400 已售罄 → A 再订仍返回 X；
  只读对账仅 1 条有效记录、余座 0。

  @full
  Scenario: K05 售罄后重复预订无新增
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K05'))
    * assert result.passed == true
    * assert result.expectedWinnerCount == 1
    * assert result.expectedLoserOutcome == 'SOLD_OUT'
    * assert result.validRounds == 1
    * assert result.invariantViolations == 0
