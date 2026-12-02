import XCTest
@testable import CatFlix

/// 换源 / 配置站点分层的纯逻辑单测。
/// 沙箱无法跑 iOS 测试，这里只保证代码可编译、断言覆盖架构验收项 1/3/4。
final class SourceSwapTests: XCTestCase {

    // MARK: - Fixtures

    /// 含 searchable=0 配置站点的 /config mock（原样来自猫源 video.sites 结构）。
    private func configJSON() -> Data {
        let text = """
        {"video":{"sites":[
          {"key":"baseset","name":"配置|中心","type":3,"api":"/config","searchable":0,"filterable":0},
          {"key":"appv7","name":"应用汇","type":3,"api":"/spider/appv7/3","searchable":1,"filterable":1},
          {"key":"libvio","name":"Libvio","type":3,"api":"/spider/libvio/3","searchable":1,"filterable":1}
        ]}}
        """
        return Data(text.utf8)
    }

    private func configSource() -> MaoSource {
        MaoSource(key: "node_baseset", name: "配置|中心",
                  api: "node://baseset|/config", searchable: 0, isPreset: false)
    }

    private func normalSource() -> MaoSource {
        MaoSource(key: "node_appv7", name: "应用汇",
                  api: "node://appv7|/spider/appv7/3", searchable: 1, isPreset: false)
    }

    // MARK: - 站点分层（Bug 1）

    func testFetchAllSitesReturnsEverySite() throws {
        let all = try NodeCatClient.decodeSites(configJSON(), filterSearchable: false)
        XCTAssertEqual(all.count, 3)
        XCTAssertTrue(all.contains { $0.name.contains("配置") },
                      "全量读取必须保留配置站点，菜单才显示配置入口")
    }

    func testFetchSitesFiltersConfigSite() throws {
        let searchable = try NodeCatClient.decodeSites(configJSON(), filterSearchable: true)
        XCTAssertEqual(searchable.count, 2)
        XCTAssertFalse(searchable.contains { $0.name.contains("配置") })
        XCTAssertTrue(searchable.allSatisfy { $0.searchable != 0 })
    }

    func testReplaceAllSourcesSkipsConfigSiteForActive() {
        let manager = SourceManager.shared
        manager.replaceAllSources([configSource(), normalSource()])
        XCTAssertEqual(manager.sources.count, 2, "配置站点仍须出现在源菜单里")
        XCTAssertEqual(manager.activeKey, normalSource().key,
                       "配置站点排第一时不得被设为激活源，否则首页播放异常")
    }

    func testIsConfigSiteDetection() {
        XCTAssertTrue(configSource().isConfigSite)
        let bare = MaoSource(key: "baseset", name: "设置", api: "", searchable: 0)
        XCTAssertTrue(bare.isConfigSite)
        let prefixed = MaoSource(key: "node_baseset", name: "设置",
                                 api: "node://baseset|/config", searchable: 0)
        XCTAssertTrue(prefixed.isConfigSite, "node:// 源带 node_ 前缀也要识别")
        XCTAssertFalse(normalSource().isConfigSite)
    }

    func testSearchPoolExcludesConfigSite() {
        let pool = PlayBridgeService.shared.searchPool([configSource(), normalSource()])
        XCTAssertEqual(pool.count, 1)
        XCTAssertEqual(pool.first?.key, normalSource().key)
    }

    // MARK: - 热重载结果解析（Bug 2）

    func testReloadResultDecodingSuccess() throws {
        let text = """
        {"ok":true,"generation":3,"tag":"1700000000000-abc12345"}
        """
        let result = try JSONDecoder().decode(ReloadResult.self, from: Data(text.utf8))
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.generation, 3)
        XCTAssertEqual(result.instanceTag, "1700000000000-abc12345")
        XCTAssertNil(result.error)
    }

    func testReloadResultDecodingFailure() throws {
        let text = """
        {"ok":false,"generation":3,"tag":"1700000000000-abc12345","error":"source server did not listen"}
        """
        let result = try JSONDecoder().decode(ReloadResult.self, from: Data(text.utf8))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.generation, 3)
        XCTAssertEqual(result.error, "source server did not listen")
    }

    func testReloadResultDecodingMalformedPayloadFallsBackToDefaults() throws {
        let result = try JSONDecoder().decode(ReloadResult.self, from: Data("{}".utf8))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.generation, 0)
        XCTAssertEqual(result.instanceTag, "")
    }

    // MARK: - 就绪探针三态（架构 §1.3：200+tag / 404 / 无 tag）

    func testProbeReadyOn200WithMatchingTag() {
        let verdict = SourceProbe.evaluate(statusCode: 200, actualTag: "tag-abc12345",
                                           expectedTag: "tag-abc12345", isValidJSON: true)
        XCTAssertTrue(verdict.ready)
        XCTAssertEqual(verdict.reason, "tag_match")
    }

    func testProbeRejects404EvenWithMatchingTag() {
        // 豆儿源 /health 与 / 均 404 —— 真机"did not listen"误判的同源根因。
        let verdict = SourceProbe.evaluate(statusCode: 404, actualTag: "tag-abc12345",
                                           expectedTag: "tag-abc12345", isValidJSON: true)
        XCTAssertFalse(verdict.ready)
        XCTAssertEqual(verdict.reason, "status=404")
    }

    func testProbeFailOpenOnlyWhenExpectedTagAbsent() {
        // 仅期望 tag 为空（旧版引擎）才放行。
        let absent = SourceProbe.evaluate(statusCode: 200, actualTag: "",
                                          expectedTag: "", isValidJSON: true)
        XCTAssertTrue(absent.ready)
        XCTAssertEqual(absent.reason, "tag_absent")
        // Bug1 回归：响应无 tag 但期望非空 → 必须拒绝，防止旧进程被当成新源。
        let mismatch = SourceProbe.evaluate(statusCode: 200, actualTag: "",
                                            expectedTag: "tag-abc12345", isValidJSON: true)
        XCTAssertFalse(mismatch.ready)
        XCTAssertEqual(mismatch.reason, "tag_mismatch")
    }

    func testProbeRejectsTagMismatch() {
        let verdict = SourceProbe.evaluate(statusCode: 200, actualTag: "old-process",
                                           expectedTag: "new-process", isValidJSON: true)
        XCTAssertFalse(verdict.ready, "旧进程占端口时 tag 不匹配必须继续等待")
        XCTAssertEqual(verdict.reason, "tag_mismatch")
    }

    func testProbeJSONValidationAndEmptySites() {
        XCTAssertFalse(SourceProbe.evaluate(statusCode: 200, actualTag: "t", expectedTag: "t",
                                            isValidJSON: false).ready)
        XCTAssertFalse(SourceProbe.isValidJSON(Data("<html>not json</html>".utf8)))
        XCTAssertTrue(SourceProbe.isValidJSON(Data(#"{"video":{"sites":[]}}"#.utf8)),
                      "Safe Mode 空站点是合法 JSON，另由站点数量护栏拦截")
    }

    // MARK: - 回滚失败 Safe Mode

    func testReloadResultDecodesSafeModeState() throws {
        let text = #"{"ok":false,"generation":4,"tag":"t","state":"safe_mode","error":"probe timeout"}"#
        let result = try JSONDecoder().decode(ReloadResult.self, from: Data(text.utf8))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.state, "safe_mode")
        XCTAssertEqual(result.error, "probe timeout")
    }

    func testSafeModeNeverClearsSourceList() {
        // 回滚失败 → 引擎回 ok:false + safe_mode；Swift 不拉 /config、不换列表。
        XCTAssertFalse(SourceSwapGuard.mayReplaceSources(reloadOK: false, siteCount: 0))
        XCTAssertFalse(SourceSwapGuard.mayReplaceSources(reloadOK: true, siteCount: 0),
                       "Safe Mode 空站点不得清空用户源列表")
        XCTAssertTrue(SourceSwapGuard.mayReplaceSources(reloadOK: true, siteCount: 2))
    }

    // MARK: - 状态机错乱回归（engineState=.failed 但进程仍活着）

    func testFailedStateWithLiveControlStillChoosesHotReload() {
        // engineState 刻意不参与：即使 UI 显示 failed，心跳存活也只能热重载。
        XCTAssertEqual(SourceSwapGuard.chooseReloadPath(controlAlive: true), .hotReload)
        XCTAssertEqual(SourceSwapGuard.chooseReloadPath(controlAlive: false), .coldStart)
    }

    // MARK: - 删源护栏

    func testClearSubscriptionRequiresExplicitConfirmation() {
        XCTAssertFalse(SourceSwapGuard.mayClearSubscription(userConfirmed: false))
        XCTAssertTrue(SourceSwapGuard.mayClearSubscription(userConfirmed: true))
    }

    // MARK: - v61 BugFix：幂等 / 并发合并 / 清单对齐（供 QA 直接复用）

    func testNoopSwitchRequiresBothMD5s() {
        XCTAssertTrue(SourceSwapGuard.isNoopSwitch(targetMD5: "ABC123", deployedMD5: "abc123"),
                      "同一脚本大小写不同也应识别为已是当前源")
        XCTAssertFalse(SourceSwapGuard.isNoopSwitch(targetMD5: "", deployedMD5: "abc123"),
                       "目标 MD5 为空不得吞真切换")
        XCTAssertFalse(SourceSwapGuard.isNoopSwitch(targetMD5: "abc123", deployedMD5: ""),
                       "部署 MD5 为空不得吞真切换")
        XCTAssertFalse(SourceSwapGuard.isNoopSwitch(
            targetMD5: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            deployedMD5: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"))
        XCTAssertFalse(SourceSwapGuard.isNoopSwitch(targetMD5: "", deployedMD5: ""),
                       "两侧都为空也不得判为幂等（首次部署不得被吞）")
    }

    func testReloadAdmissionCoalescesWhenInFlight() {
        XCTAssertEqual(SourceSwapGuard.admitReload(inFlight: false), .execute)
        XCTAssertEqual(SourceSwapGuard.admitReload(inFlight: true), .coalesce)
    }

    func testQueuedAddressDedupAndLatestWins() {
        XCTAssertNil(SourceSwapGuard.nextQueuedAddress(pending: nil, completed: "a.js"))
        XCTAssertNil(SourceSwapGuard.nextQueuedAddress(pending: "a.js", completed: "a.js"),
                     "相同地址重复提交必须去重，不再刷 reloadBusy 失败")
        XCTAssertEqual(SourceSwapGuard.nextQueuedAddress(pending: "b.js", completed: "a.js"), "b.js",
                       "不同地址后来者覆盖（latest-wins）")
    }

    func testMayAlignSourcesFromEngineRejectsEmptySites() {
        XCTAssertFalse(SourceSwapGuard.mayAlignSourcesFromEngine(siteCount: 0),
                       "Safe Mode 空站点不得清空清单")
        XCTAssertFalse(SourceSwapGuard.mayAlignSourcesFromEngine(siteCount: -1),
                       "负数站点数（异常响应）同样不得重建清单")
        XCTAssertTrue(SourceSwapGuard.mayAlignSourcesFromEngine(siteCount: 3))
    }

    func testSwapSuccessMessageDistinguishesNoop() {
        let noop = SourceSwapGuard.swapSuccessMessage(isNoop: true, siteCount: 5)
        let switched = SourceSwapGuard.swapSuccessMessage(isNoop: false, siteCount: 5)
        XCTAssertTrue(noop.contains("已是当前源"))
        XCTAssertTrue(switched.contains("已切换到新源"))
        XCTAssertTrue(switched.contains("5"), "文案应带站点数")
        XCTAssertFalse(noop.contains("已切换到新源"), "幂等文案不得误报已切换")
        XCTAssertFalse(switched.contains("已是当前源"), "真切换文案不得误报幂等")
    }
}
