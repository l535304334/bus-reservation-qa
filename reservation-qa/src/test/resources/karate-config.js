function fn() {
  // 所有真实 HTTP 请求均由 ScenarioEngine/ApiClient 发出（使用 JDK HttpClient、独立采集耗时与错误分类）；
  // Karate 仅作为特征文件与场景编排驱动，不设置隐式重试。
  karate.configure('connectTimeout', 5000);
  karate.configure('readTimeout', 15000);
  karate.configure('logPrettyRequest', false);
  karate.configure('logPrettyResponse', false);
  return { suite: karate.env };
}
