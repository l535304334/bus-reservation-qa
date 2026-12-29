@full
Feature: K06 结果归属可见性

  单座班次 A 成功预订 X、B 售罄；A/B 各自查询 GET /api/bus-line/{lineId} 与
  GET /api/bus-line/reservations：A 可见 X 且 status=1、出发时刻不变，B 不可见 X。

  @full
  Scenario: K06 本人可见自己的记录、他人不可见
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K06'))
    * assert result.passed == true
    * assert result.validRounds == 1
    * assert result.invariantViolations == 0
    * assert result.observations.detail.A.httpStatus == 200
    * assert result.observations.detail.A.scheduleListed == true
    * assert result.observations.detail.A.reportedReservationId != null
    * assert result.observations.detail.B.reportedReservationId == null
    * assert result.observations.history.A.matchingScheduleItems.length == 1
    * assert result.observations.history.B.matchingScheduleItems.length == 0
    * assert result.observations.history.A.matchingScheduleItems[0].status == 1
    * assert result.observations.history.A.matchingScheduleItems[0].departTime != null
