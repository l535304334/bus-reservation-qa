@full
Feature: K02 同一乘客重复预订仅一笔

  同一用户在单座班次连续三次调用 POST /api/bus-line/reserve：全部成功并返回同一 reservationId，
  只读对账仅新增 1 条有效记录、余座 0。

  @full
  Scenario: K02 同一乘客重复预订仅一笔
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K02'))
    * assert result.passed == true
    * assert result.submits == 3
    * assert result.sameReservationId == true
    * assert result.validRounds == 1
    * assert result.invariantViolations == 0
