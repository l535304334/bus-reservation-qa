@full
Feature: K03 单座并发竞争

  单座班次 30 个有效独立轮次：每轮 A、A、B 三个请求（A1/A2 为同一乘客两次独立请求）
  通过客户端屏障同时起跑 /reserve：A 赢则 A1/A2 均 200 且同 ID、B 400 已售罄；
  B 赢则仅 B 200、A1/A2 均 400 已售罄；只读对账恰 1 条有效记录、余座 0。
  无重叠/超时/429 等无效轮次如实保留并补跑，不覆盖失败。

  @smoke @full
  Scenario: K03 单座 30 轮 A、A、B 并发竞争
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K03'))
    * assert result.passed == true
    * assert result.preRegisteredRounds == 30
    * assert result.validRounds == 30
    * assert result.invariantViolations == 0
    * assert result.totalRounds == result.preRegisteredRounds + result.extraRoundsUsed
    * assert result.validRounds + result.invalidRounds == result.totalRounds
    * assert result.extraRoundsUsed == result.invalidRounds
    * assert result.invalidRounds >= result.nonOverlapRounds
    * assert result.invalidRounds >= result.timeoutRounds
    * assert result.invalidRounds >= result.rateLimitedRounds
