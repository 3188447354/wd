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
        #expect(first("drqmzs") == "导入签名证书")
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
