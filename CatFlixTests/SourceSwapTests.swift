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
}
