import Foundation
import Testing
@testable import Seal

struct SigningGuideCatalogTests {
    @Test(arguments: [true, false], [true, false])
    func showsOnlyRelevantInstructions(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let articles = groups.flatMap(\.articles)
        #expect(Set(groups.map(\.id)).count == groups.count)
        #expect(Set(articles.map(\.id)).count == articles.count)
        #expect(articles.filter(\.addsShortcut).map(\.id) == [SigningGuideCatalog.shortcut.id])
        for article in articles {
            #expect(!article.steps.isEmpty || !article.answers.isEmpty)
            #expect(Set(article.answers.map(\.question)).count == article.answers.count)
        }
        let pairing = try #require(articles.first { $0.title == "设备配对" })
        #expect(pairing.steps.contains(PairingActivityAttributes.developerModePairingInstruction) == phone)
        #expect((pairing.steps == SealPairingGuide.computerSteps) == !phone)
        let tunnel = try #require(articles.first { $0.title == "连接回环 VPN" })
        #expect(tunnel.steps.contains { $0.contains("内置回环") } == builtIn)
    }

    @Test(arguments: [true, false], [true, false])
    func uninstallHelpUsesAvailableTunnelAndExplainsRefresh(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        let faq = try #require(groups.first { $0.title == "常见问题" })
        let article = try #require(faq.articles.first { $0.title.contains("卸载") })
        #expect(article.steps.first?.contains("内置回环") == builtIn)
        #expect(article.steps.last?.contains("下拉刷新") == true)
        #expect(article.answers.contains { $0.text.contains("从主屏幕移除") })
        #expect(article.answers.contains { $0.text.contains("30 秒") })
        for query in ["卸载", "桌面卸载", "没开回环", "已安装不消失", "下拉刷新", "xiezai", "zhuomianxiezai"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id, "query \(query)")
        }
    }

    @Test(arguments: [true, false], [true, false])
    func certificateGuideWithoutPairing(phone: Bool, builtIn: Bool) throws {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        for keyword in ["绑定设备", "免配对", "没电脑", "没配对文件", "UDID", "bangdingshebei"] {
            let guide = try #require(index.results(for: keyword).flatMap(\.articles).first { $0.title == "免配对用证书签名" })
            let steps = guide.steps.joined()
            #expect(steps.contains("已下载描述文件"))
            #expect(steps.contains("签名并安装"))
            #expect(!steps.contains("卡密"))
            #expect(!steps.contains("购买"))
        }
    }

    @Test
    func shortcutSetupStaysInShortcutsAfterAdding() {
        let steps = SigningGuideCatalog.shortcut.steps
        #expect(steps.first?.contains(SigningGuideCatalog.addShortcutTitle) == true)
        #expect(steps.first?.contains("分享菜单") == true)
        #expect(steps.contains { $0.contains("所有快捷指令") && $0.contains("卡片上的「…」") })
        #expect(steps.contains { $0.contains("连接") && $0.contains("断开") && $0.contains("同一个回环 VPN") })
        #expect(steps.last?.contains("允许访问「设置」") == true)
        #expect(!steps.contains { $0.contains("回到本页") || $0.contains("编辑指令") })
    }

    @Test
    func certificateInstructionsDistinguishDeveloperKeysFromPaidBackups() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let certificates = try #require(groups.first { $0.title == "签名证书" })
        let index = SigningGuideSearchIndex(groups)
        for (query, action, file) in [
            ("导出开发证书", "导出证书", "P12"), ("导入开发证书", "导入开发证书", "P12"),
            ("导入付费证书", "选择证书 ZIP", "描述文件"), ("导出付费证书", "备份证书与描述文件", "ZIP")
        ] {
            let result = try #require(index.results(for: query).first?.articles.first)
            #expect(certificates.articles.contains { $0.id == result.id })
            let steps = result.steps.joined()
            #expect(steps.contains(action) && steps.contains(file), "query \(query)")
            if file == "P12" {
                #expect(steps.contains("序列号") && steps.contains("本机私钥"))
            }
        }
    }

    @Test
    func storeCopyInstructionsKeepEmojiSpecificToPaidSigning() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: false, builtInTunnel: true)
        let index = SigningGuideSearchIndex(groups)
        let article = try #require(groups.flatMap(\.articles).first { $0.title == "应用多开" })
        for query in ["商店版", "表情包", "emoji", "biaoqingbao"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id)
        }
        let steps = article.steps.joined()
        #expect(steps.contains("Apple ID 签名不能加表情") && steps.contains(".copy"))
        #expect(steps.contains("付费证书签名可以加表情") && steps.contains("App Store"))
        #expect(steps.contains("com.example.app🎉") && steps.contains("签名并安装"))
        #expect(article.answers.contains { $0.text.contains(".copy2") && $0.text.contains("描述文件") })
    }

    @Test
    func findsDownloadCenterByNameAndCommonActions() throws {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: false)
        let index = SigningGuideSearchIndex(groups)
        let section = try #require(groups.first { $0.title == "更多功能" })
        let article = try #require(section.articles.first { $0.title == "下载中心" })
        let source = try #require(section.articles.first { $0.title == "添加软件源" })
        #expect(index.results(for: "打开链接").flatMap(\.articles).contains { $0.id == source.id })
        #expect(source.answers.contains { $0.text.contains("网页下载不显示在 Seal 下载中心") })
        for query in ["下载中心", "xiazaizhongxin", "xzzx", "暂停下载", "批量导入", "下载记录", "删除下载"] {
            #expect(index.results(for: query).first?.articles.first?.id == article.id, "query \(query)")
        }
        for query in ["导入待安装", "导出 LiveContainer", "添加到待签名应用", "移除下载记录"] {
            #expect(index.results(for: query).flatMap(\.articles).contains { $0.id == article.id })
        }
    }

    @Test
    func findsTitlesAnswersAndCommonSearchNames() {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: true)
        func titles(_ query: String) -> [String] {
            SigningGuideCatalog.results(for: query, in: groups).flatMap(\.articles).map(\.title)
        }
        #expect(titles("  ") == groups.flatMap(\.articles).map(\.title))
        #expect(titles(" 双开 ") == ["应用多开"])
        #expect(titles("改名").contains("修改应用名称"))
        #expect(titles("vpn").contains(SigningGuideCatalog.shortcut.title))
        #expect(titles("小组件").contains("免费 Apple ID 能装几个？"))
        #expect(titles("udid").contains("付费证书能装几个？"))
        #expect(titles("分享 IPA").first == "分享 IPA")
        #expect(titles("补导IPA").first == "导入 IPA")
        #expect(titles("验证页").first == "添加软件源")
        #expect(titles("选择版本").first == "添加软件源")
        #expect(titles("没有这篇教程").isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func pinyinSearchFindsRelevantTitlesFirst(phone: Bool, builtIn: Bool) {
        let groups = SigningGuideCatalog.groups(phonePairing: phone, builtInTunnel: builtIn)
        let index = SigningGuideSearchIndex(groups)
        func first(_ query: String) -> String? {
            index.results(for: query).first?.articles.first?.title
        }
        for query in ["peidui", "shebeipeidui", "SBPD", "shè bèi pèi duì", "设备peidui", "shebei配对", "shebeipei", "ＳＢＰＤ"] {
            #expect(first(query) == "设备配对", "query \(query)")
        }
        #expect(first("kuaijiezhiling") == "添加快捷指令")
        #expect(first("kjzl") == "添加快捷指令")
        #expect(first("kjzlwf yx") == "快捷指令无法运行")
        #expect(first("zidongxuqian") == "每天自动续签")
        #expect(first("tjzdxqkjzl") == "添加快捷指令")
        #expect(first("xndw") == "虚拟定位")
        #expect(first("daoru IPA") == "导入 IPA")
        #expect(first("drqmzs") == "导入付费证书")
        #expect(first("meitian zidong xuqian") == "每天自动续签")
        #expect(first("lianjiehuihuanvpn") == "连接回环 VPN")
        #expect(first("yingyongduokai") == "应用多开")
        #expect(first("qiyongjit") == "启用 JIT")
        #expect(first("ruanjianyuan") == "添加软件源")
        #expect(first("bucunzaiabc") == nil)
    }

    @Test
    func searchesSectionLabelsAliasesStepsQuestionsAndAnswers() {
        let groups = SigningGuideCatalog.groups(phonePairing: true, builtInTunnel: true)
        let index = SigningGuideSearchIndex(groups)
        func titles(_ q: String) -> [String] {
            index.results(for: q).flatMap(\.articles).map(\.title)
        }
        #expect(titles("  ") == groups.flatMap(\.articles).map(\.title))
        #expect(titles("shuang kai").contains("应用多开"))
        #expect(titles("kaifazhemoshi").contains("设备配对"))
        #expect(titles("yinsiyuanquan").contains("设备配对"))
        #expect(titles("meiyouzidonglianjievpn").contains("快捷指令无法运行"))
        #expect(titles("xiaozujian").contains("免费 Apple ID 能装几个？"))
        #expect(titles("cun chu yu wei hu").contains("清理存储空间"))
        #expect(titles("常见问题") == titles("changjianwenti"))
        #expect(!titles("changjianwenti").isEmpty)
        #expect(titles("cjwt") == titles("常见问题"))
        #expect(titles("wifi").contains("设备配对"))
        #expect(titles("ditu").contains("虚拟定位"))
    }
}
