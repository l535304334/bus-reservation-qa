@full
Feature: K10 管理员停运班次

  双座班次 A、B 各成功预订后，管理员调用 DELETE /api/admin/bus/schedules/{id} 停运班次；
  历史保留且 status=0、出发时刻不变，详情不再展示该可预订班次，互不可见对方 ID。

  @full
  Scenario: K10 停运班次后历史保留且不可再预订
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K10'))
    * assert result.passed == true
    * assert result.validRounds == 1
    * assert result.expectedWinnerCount == 2
    * assert result.expectRetired == true
    * assert result.invariantViolations == 0
    * assert result.observations.detail.A.scheduleListed == false
    * assert result.observations.detail.B.scheduleListed == false
    * assert result.observations.detail.A.reportedReservationId == null
    * assert result.observations.detail.B.reportedReservationId == null
    * assert result.observations.history.A.matchingScheduleItems.length == 1
    * assert result.observations.history.B.matchingScheduleItems.length == 1
    * assert result.observations.history.A.matchingScheduleItems[0].status == 0
    * assert result.observations.history.A.matchingScheduleItems[0].departTime != null
