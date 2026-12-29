@full
Feature: K11 判定器自检

  合成四类坏快照（重复有效记录 / 余座记录错误 / 跨用户可见 / 同一乘客不同成功 ID）
  直接调用 Oracle.evaluate：每类都必须被拒绝并命中对应规则 ID；合法基线快照必须通过。

  @selftest @full
  Scenario: K11 判定器自检拒绝四类坏快照
    * def runCase = Java.type('qa.QaRuntime').runCase
    * def result = JSON.parse(runCase('K11'))
    * assert result.passed == true
    * assert result.syntheticCases == 4
    * assert result.syntheticRejected == 4
    * assert result.k11.baseVerdictOk == true
    * assert result.k11.casesTotal == 4
    * assert result.k11.casesRejected == 4
    * assert result.k11.cases.length == 4
    * assert result.k11.cases[0].expectedRule == 'R03_SINGLE_RESERVATION_PER_PASSENGER'
    * assert result.k11.cases[0].rejected == true
    * match result.k11.cases[0].actualRules contains 'R03_SINGLE_RESERVATION_PER_PASSENGER'
    * assert result.k11.cases[1].expectedRule == 'R01_SOLD_SEAT_CONSERVATION'
    * assert result.k11.cases[1].rejected == true
    * match result.k11.cases[1].actualRules contains 'R01_SOLD_SEAT_CONSERVATION'
    * assert result.k11.cases[2].expectedRule == 'R06_CROSS_USER_VISIBILITY'
    * assert result.k11.cases[2].rejected == true
    * match result.k11.cases[2].actualRules contains 'R06_CROSS_USER_VISIBILITY'
    * assert result.k11.cases[3].expectedRule == 'R14_DUPLICATE_RESERVATION_ID'
    * assert result.k11.cases[3].rejected == true
    * match result.k11.cases[3].actualRules contains 'R14_DUPLICATE_RESERVATION_ID'
