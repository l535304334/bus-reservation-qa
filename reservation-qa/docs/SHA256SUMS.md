# SHA-256 清单（仓库侧）

> 由 `reservation-qa/scripts/manifest.ps1` 只读生成；本文件列出交付源码/脚本/文档与仓库基线文件（README/LICENSE/.gitignore/.github）的 SHA-256，供完整性复核。

- 生成时间（本地）：2026-12-29 14:36:57 +08:00
- 生成命令：`pwsh -NoProfile -File scripts\manifest.ps1 -RunId fix03`
- 基准目录（相对路径相对于此）：项目根（含 `reservation-qa/` 与只读上游快照 `jiangnan-travel/` 的父目录；不在清单中记录本机绝对路径）
- 覆盖范围：① `reservation-qa/` 下全部交付文件（递归）；② 项目根级发布文件：`README.md`、`.gitignore`、`LICENSE`（存在时纳入）；③ `.github/` 下发布工作流（存在时纳入）
- 排除目录：`reservation-qa/target/`、`reservation-qa/.git/`、`reservation-qa/reports/`、`reservation-qa/evidence/`（任意层级同名目录）；`secrets/`（防御性）；不跟随符号链接/重解析点
- 排除文件：凭据类 `*.cnf`/`*.env`/`*.pem`/`*.key`（防御性，不读取、不哈希）；清单自身 `reservation-qa/docs/SHA256SUMS.md` 及本次输出文件
- 不纳入（本地归档与运行证据，不入库、不参与哈希）：`_local_archive/`、`jiangnan-travel/`（上游只读快照，独立 git 仓库）、`reservation-qa/evidence/`
- 实际排除：目录 （无）；文件 `reservation-qa/docs/SHA256SUMS.md (清单自身)`
- 文件数：82；总字节数：1260255

| 相对路径 | 字节数 | SHA-256 |
|---|---:|---|
| `.github/workflows/ci.yml` | 1979 | `f4be64ae82cd635a27e4498230ef6f552fef35059b43db7e1d467dd0c5034e29` |
| `.gitignore` | 780 | `e58d7c15db41fc361a113deaba2e92a7ca1f387f1d27df27ceb2fee4a545f3be` |
| `LICENSE` | 1570 | `d7dda446adc7942acbe1a80706b8f2181ea56cedb8451e0a560651de96c2ea66` |
| `README.md` | 11253 | `6722aee26119170524ffcf0e8cfc5281af5ea1f47fb6434cd0892620cc1aecfd` |
| `reservation-qa/docs/assets/report-k11-latency.png` | 202694 | `1411fcac2383972d302fd663e4afd237ddb8cc48cd0f0417a192e2989412ee2e` |
| `reservation-qa/docs/assets/report-overview.png` | 204672 | `543a4941cb2f576cbe8a2d82709c28a441618fc90803941430d9523400a55fa0` |
| `reservation-qa/docs/contract.md` | 55242 | `881d67fff85d064acaf77192961abd5b4871739685285b6c9d607f9ce08e2add` |
| `reservation-qa/docs/diff-upstream.md` | 25240 | `6196a5ed14c22e641e5a2964da44e043dbc39cdb5059615e699f99a8abd53916` |
| `reservation-qa/docs/env-notes.md` | 13861 | `62fd3c2b59b85bb6a67690dc076b1b281759381937400efa51d63d65f17de4a0` |
| `reservation-qa/docs/failure-analysis.md` | 85131 | `78738f29ac6a14786e6761adf17a855303182e21d3f11ff85dbd1b6b8887a389` |
| `reservation-qa/docs/interface.md` | 30154 | `41477b194ad09c7342fa2f7ceba5a55b78f2ea6d74d13708d01faa023642f9ef` |
| `reservation-qa/docs/replay.md` | 24699 | `7d983090b2a08d3323df37845850e6a612e3dd1c2f15c67f286cb1b8c82dab04` |
| `reservation-qa/docs/sequence.md` | 28931 | `f950805cb932cf673083c418f33b7c27ca55da71fe7d67750e32c1c5d92645e0` |
| `reservation-qa/docs/versions.md` | 15575 | `955a9b1883614ba5914a4c966272ed215c6e0b238db2d38fe63ab1eeed5855f4` |
| `reservation-qa/fixtures/k11-snapshots/bad1-duplicate-row.json` | 1074 | `4f83956b7dba6cb852d4371963b2675714d170754140e54ad66d50753ab084e8` |
| `reservation-qa/fixtures/k11-snapshots/bad2-remaining.json` | 1002 | `209158e529f23eaa8d3ec77af6fd62f3f2f4efd5e638194772e6c7fe52d9fad9` |
| `reservation-qa/fixtures/k11-snapshots/bad3-cross-user.json` | 1487 | `b86c1325f45ef21f99147a7261ebcce9d93c3a522c9ab7c585fdc536404c6d36` |
| `reservation-qa/fixtures/k11-snapshots/bad4-duplicate-id.json` | 1261 | `57544ff93d010a1dfcd55b6fbc9d468aafee524a706731b5412af22220233bb1` |
| `reservation-qa/fixtures/k11-snapshots/base.json` | 1002 | `252491b3ee197bdb428c124c37dfc69c586d157df49ebcc78e26be8146667eb3` |
| `reservation-qa/pom.xml` | 5006 | `c667135ee658aac827c0bf346be60cca55433f530953675992464685e7a66c70` |
| `reservation-qa/README.md` | 6635 | `c3f296955150570b80c65d83670195a37c400fae191b2d17e9a0ab0be3847c24` |
| `reservation-qa/scripts/_common.ps1` | 42280 | `debbfddd2687b1d14a65fe25256bd4bf63a8644613731cf2adc179c24e6582b2` |
| `reservation-qa/scripts/check-snapshot.ps1` | 3456 | `5f9d7ffe2dd71a97911e53bb862043f37b3c5f33bc9675e7125b0663ccc4cc6b` |
| `reservation-qa/scripts/ci-local.ps1` | 2993 | `b6fabd12107bac30c50bb2227e04b2e739e10512559aad49edd4a01da385ad60` |
| `reservation-qa/scripts/manifest.ps1` | 22045 | `c7ddac4c4ab9ce08976266a5a0b4a692cb997dd62e41c39d0e158a45091c8f1e` |
| `reservation-qa/scripts/netwatch.ps1` | 4315 | `3ea5130105bd9095570e9190d30b220fee02a7dce21d10304869dde6f3eabb09` |
| `reservation-qa/scripts/preflight.ps1` | 16529 | `da5a2fb97890b9efc0e8874ab484b3dabf5fc5de342d7b432e5179920a42213b` |
| `reservation-qa/scripts/README.md` | 28409 | `bd388de5289c4a3cc51dc23193f6ae18af4e19f432d65846ad11fbb443bacea2` |
| `reservation-qa/scripts/reconstruct-round.ps1` | 9304 | `e549a719aaec37f42872ab48a0b9dd2aab8cdeef7a9b9bbd6ab084ec9decaa26` |
| `reservation-qa/scripts/share-scan.ps1` | 16236 | `d72fec40b22c7eefd4b0575686395e18c941985da089437e896641366d68d624` |
| `reservation-qa/scripts/start.ps1` | 46553 | `7da95494ce07c9861dea635044fdd5c48c01de9b12fdb600c80d565506fcdd7f` |
| `reservation-qa/scripts/stop.ps1` | 23427 | `44aa4663293dc24584c469e88712fe1972cd99d9bb420a6ea8c1673412e6f199` |
| `reservation-qa/scripts/verify.ps1` | 48574 | `6f9ea5c42ba6f92bbde1fe54cbd5f0cb6e866dd487e191db20aad203e99701f1` |
| `reservation-qa/src/test/java/qa/ApiClient.java` | 9664 | `d78d58c37d876a60798d4eb1f9d65e5b023b5e0c6484554476358439c2cc6099` |
| `reservation-qa/src/test/java/qa/BlankLabelException.java` | 400 | `4e7cde3e177f00a0890f7fd7006f85d347352c03bd646bcc3557a18c0f2fe30a` |
| `reservation-qa/src/test/java/qa/DropReply.java` | 19073 | `4a5194c0cce4a60cc043ada1775591085aa6b6bb9d57dbc78ee8b0a8b9a9feb1` |
| `reservation-qa/src/test/java/qa/EvidenceRecorder.java` | 11778 | `0ac9a77b5e00954948598fc5907fe1716ad2d47ed4bebbaca4663207aeb05b78` |
| `reservation-qa/src/test/java/qa/Fixture.java` | 5994 | `07e202367a2e77a59a829e64b296b0b0221ee146d07e1aa9b14a0dd4e52cedd5` |
| `reservation-qa/src/test/java/qa/HtmlRenderer.java` | 22471 | `70e072dacdc54d1692314b4db4af42f089745c9b887913e1de453d01f5644146` |
| `reservation-qa/src/test/java/qa/Json.java` | 2053 | `515f71ae9e99e01ae79e980014cab76b0eb4c99157bdc4add49d7058cd8a8d3b` |
| `reservation-qa/src/test/java/qa/K01Case.java` | 2148 | `db1b8c599b8dc08a41ef4dce318d98a8400ab0a5b97fbc26c48743d2fda7a830` |
| `reservation-qa/src/test/java/qa/K02Case.java` | 3152 | `556c8bbc40a053b2a6c12428f9cdaa54fd7cec5c5d0263d4fb5e4e393fac8fae` |
| `reservation-qa/src/test/java/qa/K03Case.java` | 7249 | `fd0fb8fbe8605fe42bc6af70a5bdb2e517b0d4238fdb13286107b481eab15cda` |
| `reservation-qa/src/test/java/qa/K04Case.java` | 3643 | `5e8cb9066356ece4fbf4a094a439c3df4271b6979eb305deb72971d17541efd7` |
| `reservation-qa/src/test/java/qa/K05Case.java` | 2771 | `57ddffed17a32cba217f825549362d6c3d4375e397acfb8904ad45b91eac833a` |
| `reservation-qa/src/test/java/qa/K06Case.java` | 2770 | `c843214bb0cf1af5fb4c2239706ab4db4579692cd4afc7def68562069377a661` |
| `reservation-qa/src/test/java/qa/K07Case.java` | 8552 | `c6be913e6a2b92b0b89652e216aadb9516c79c4a2561046276b3113ff2186b7d` |
| `reservation-qa/src/test/java/qa/K08Case.java` | 7430 | `0612783d80f95b9d1a850fce6c420c931d57283db01d981a0856f046a22a29be` |
| `reservation-qa/src/test/java/qa/K09Case.java` | 3665 | `d330ca04e81ca3370dbe9427c1209707010545982b3d9105ce3cc3fd7af95001` |
| `reservation-qa/src/test/java/qa/K10Case.java` | 3299 | `86de0e60afb8bdb8b3dc98a8ea759da5ce019b499ca96ee6b711af6205009ba4` |
| `reservation-qa/src/test/java/qa/K11SelfCheck.java` | 7380 | `ff720e3ebcd4c4898a2d4f7e95a73742b8651c0847c36818fdb38931c4cedff9` |
| `reservation-qa/src/test/java/qa/K12Negative.java` | 8892 | `9339968e7397aad199b700f6848498fea7fc09611a617b9fa34148ac12f10280` |
| `reservation-qa/src/test/java/qa/LatencyCalculator.java` | 4536 | `3a4cf3d764f0404bd3217de8a8e318c4fad92e847bef04022e8f859342b49c1f` |
| `reservation-qa/src/test/java/qa/LedgerReader.java` | 12879 | `256ce3d17d356338a610a3493fbb13a6387daa043eb91edc0e76470504417c3d` |
| `reservation-qa/src/test/java/qa/MissingEvidenceException.java` | 408 | `e908f6dc7564e025ad1a61698a5899306518d7be77d942368634dfff98c46721` |
| `reservation-qa/src/test/java/qa/Oracle.java` | 19154 | `4e9f67db8b8b20986cd840c0961f51ece4372a5dce42e55005b30801eccfb704` |
| `reservation-qa/src/test/java/qa/QaConfig.java` | 15607 | `eebc96ed91c22ce45b6a7cd641daa1fbdd074c305dff3d551125b3021602581f` |
| `reservation-qa/src/test/java/qa/QaFailure.java` | 457 | `b0ae4d6e552647bf0f140c3459abd826436f150af11a21072a72b00f8c6ef6bc` |
| `reservation-qa/src/test/java/qa/QaRuntime.java` | 1746 | `79f6995b80f8dd19d128e1c49d0fea470b87830a33af3cd81af796f0af268790` |
| `reservation-qa/src/test/java/qa/RaceClient.java` | 5882 | `0333358b6a948e5cacd91af91c8c1c2fa00c0bb6f07d21f4774cd908022accb2` |
| `reservation-qa/src/test/java/qa/Redactor.java` | 6591 | `9793848b648f9ab99c7eb50260a838c8a8a34ff80b192ec43c8e3dc61695c824` |
| `reservation-qa/src/test/java/qa/RelayInfo.java` | 3636 | `24704686e08987e692889937d7ada4abd3630757b827b12107757411bd9c350c` |
| `reservation-qa/src/test/java/qa/ReportWriter.java` | 18937 | `81aa564d57090e1c8ee1716ed68e17cca9e9bd8fbcd3df6e3577fb99deebe5a2` |
| `reservation-qa/src/test/java/qa/ReservationTest.java` | 5849 | `15e23fb6b70ce4be86faeb7a3bfef4068597c9f2e1724941dcd44f674eb16a86` |
| `reservation-qa/src/test/java/qa/ResilienceProbeTest.java` | 10860 | `12676c0fd158a996dbb34b483ed1c42738a9b0a684bb7529db0549662228c1c0` |
| `reservation-qa/src/test/java/qa/ScenarioEngine.java` | 4793 | `bb2442afb35146d00b1cab05c1504d2d3dbd7d71e346164a1756fdfa2347c4f8` |
| `reservation-qa/src/test/java/qa/ScenarioSupport.java` | 13869 | `cd9f9d46d5057cd86270b48de80066aba1920366a35ac6eb2b2cc9a56b7e7d29` |
| `reservation-qa/src/test/java/qa/Snapshot.java` | 5843 | `6950e1411ae54a5151b843b9e3c5e3218fa04a77688cb6be0312dcdb2227f1a1` |
| `reservation-qa/src/test/java/qa/SnapshotCheckTest.java` | 2308 | `e0293763dd3f163a0b09ebcb4e2207ba401c861cb1cd18257594000b77d82f33` |
| `reservation-qa/src/test/resources/features/k01.feature` | 600 | `a54d0ebd3fe9facd590f84b74157bd1882cacafabeb42789fc41556567dba360` |
| `reservation-qa/src/test/resources/features/k02.feature` | 587 | `976243fde6048a60cf2a508eb398431bb35c4b5cfe4f92ac1f308421ea738bea` |
| `reservation-qa/src/test/resources/features/k03.feature` | 1172 | `89c0b7a140ba8a5bd92ed6740658419f9c402b724676fd12293073318c764d33` |
| `reservation-qa/src/test/resources/features/k04.feature` | 587 | `736d65075e645fecb4dc5ccf1275579a830750ad10e0eb48293dfb9e9006ddc5` |
| `reservation-qa/src/test/resources/features/k05.feature` | 566 | `243f3dc6fa622336e69b287d09e91a44ac5c6e83a03121f39e2dd0ba40c8374f` |
| `reservation-qa/src/test/resources/features/k06.feature` | 1112 | `45b3862877ead7037862abed97a5e64007f1b4d20cd8d6f99061d346fcaed305` |
| `reservation-qa/src/test/resources/features/k07.feature` | 1021 | `189c359c7568a7abbe93ac5df1941f112d65444fbca4a03afde70f22536b7df8` |
| `reservation-qa/src/test/resources/features/k08.feature` | 931 | `d7c2687b00a6ff194491565fad36dfae853a4c39b1e03941e51cf4a479192ee6` |
| `reservation-qa/src/test/resources/features/k09.feature` | 757 | `5b57a1056238f28e10d5434d45e1f187007a081d2b2471f3faf55137cebe5e15` |
| `reservation-qa/src/test/resources/features/k10.feature` | 1239 | `a64bbe2563235b030da423c240de81cd8c92856313f5a67261ecb12351256fe5` |
| `reservation-qa/src/test/resources/features/k11.feature` | 1594 | `b617a60f8086d554a71041f6d9afff90dd769ba7812aff8280abd42cecf748e9` |
| `reservation-qa/src/test/resources/karate-config.js` | 447 | `1972edbfa3a85e18b77c773288bec646572abeb08d4c8bf52b894b197864021f` |
| `reservation-qa/src/test/resources/logback-test.xml` | 534 | `c8fb1dfe1db55304f049061f3cd251b44cd98e978e6940b39b8b2b6279b4e10f` |
