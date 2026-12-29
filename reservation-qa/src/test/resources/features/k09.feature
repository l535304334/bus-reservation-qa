@full
Feature: K09 新旧入口交替提交

  双座班次交替调用 POST /api/bus-line/reserve 与 POST /api/bus-line/purchase：
  两入口语义一致，同一用户返回同一 ID，A/B 各占 1 座；只读对账 2 条有效记录、余座 0。

  @full
  Scenario: K09 新旧入口交替提交语义一致
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K09'))
    * assert result.passed == true
    * assert result.submits == 4
    * assert result.expectedWinnerCount == 2
    * assert result.aReservationId != null
    * assert result.bReservationId != null
    * assert result.aReservationId != result.bReservationId
    * assert result.validRounds == 1
    * assert result.invariantViolations == 0
