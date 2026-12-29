@full
Feature: K04 双座三名乘客并发

  双座班次 A 两次请求、B 一次请求并发提交：三次全部成功，A 两次返回同一 ID，
  只读对账恰 2 条有效记录（A/B 各一）、余座 0。

  @full
  Scenario: K04 双座三名乘客并发全部成功
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K04'))
    * assert result.passed == true
    * assert result.validRounds == 1
    * assert result.expectedWinnerCount == 2
    * assert result.requestOverlap == true
    * assert result.invariantViolations == 0
