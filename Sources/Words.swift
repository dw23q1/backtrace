import Foundation
import NaturalLanguage

/// People often say in one language what a file is called in the other. This is a plain word list, not a model.
/// One line per idea. Chinese entries are two characters long, the unit the index uses.
enum Words {
    private static let list = """
    简历 履历 resume cv
    澳洲 澳大 australia australian aussie
    悉尼 sydney
    马来 malaysia malaysian
    新加 singapore
    中国 china chinese
    美国 america american
    英国 britain british
    日本 japan japanese
    香港 hongkong
    锂矿 锂电 lithium
    电池 battery batteries
    储能 storage
    回收 循环 recycling recycle recycled
    矿业 矿山 采矿 mining mine
    能源 energy
    金融 finance financial
    经济 economy economic economics
    会计 accounting
    求职 job career
    岗位 职位 role position job
    面试 interview
    申请 apply application
    作品 portfolio
    手册 指南 playbook handbook manual guide
    教程 入门 tutorial guide intro
    说明 讲解 解释 readme explainer instructions guide
    文档 文件 doc document
    笔记 notes note
    报告 汇报 report
    日报 daily
    周报 weekly
    简报 摘要 brief summary digest
    总结 汇总 小结 summary recap overview
    概览 总览 概述 overview
    结论 conclusion findings result
    结果 result results output
    计划 规划 plan planning
    方案 规格 spec proposal plan
    路线 roadmap
    清单 列表 名单 list checklist
    模板 template
    样本 样例 示例 sample example
    样张 样图 mockup sample preview
    草稿 初稿 draft
    终稿 定稿 final
    版本 version
    翻译 译文 translation translated
    中文 汉语 chinese zh cn
    英文 英语 english en
    日志 记录 log record history
    决策 决定 decision
    评审 审查 复核 审核 审计 review audit
    评委 裁判 judge
    评分 打分 score scoring rating grade
    评测 评估 evaluation eval assessment benchmark
    测试 test testing
    验证 校验 核对 validation verify verified verification check
    检查 check checklist inspection
    一致 consistency consistent
    比较 对比 comparison compare vs
    差异 区别 diff difference
    分析 analysis analyze
    研究 调研 research study
    调查 问卷 survey investigation
    访谈 采访 interview
    数据 data dataset
    来源 source sources
    指标 metric metrics indicator
    统计 statistics stats
    图表 chart graph plot
    表格 sheet table spreadsheet
    看板 仪表 dashboard board
    网页 网站 web website webpage site
    首页 主页 home index homepage
    图片 照片 image photo picture
    截图 screenshot
    海报 封面 poster cover
    视频 video
    音频 录音 audio recording
    字幕 subtitle subtitles caption
    演讲 演示 汇报 presentation slides deck
    会议 meeting
    纪要 minutes notes
    课程 网课 course class lecture
    作业 homework assignment
    论文 essay paper thesis
    大纲 提纲 outline
    参考 reference references
    文献 literature references bibliography
    考试 exam test
    学习 study learning
    阶段 phase stage
    步骤 step steps
    流程 workflow process pipeline
    任务 task tasks job
    定时 cron schedule scheduled
    自动 auto automation automatic
    唤醒 醒来 wake
    提醒 reminder alert
    窗口 window
    时间 time timing
    日期 date
    日历 calendar
    迁移 搬家 migration migrate
    备份 backup
    同步 sync
    安装 install setup
    配置 设置 config settings configuration
    权限 permission permissions
    错误 报错 error bug
    修复 修正 fix repair repairs
    故障 事故 incident failure
    更新 update
    交接 handoff handover
    助手 助理 assistant
    插件 plugin extension
    工具 tool tools
    脚本 script
    代码 code
    接口 api interface
    模型 model
    提示 prompt prompts
    产品 product
    需求 requirements requirement prd
    用户 user users
    客户 client customer
    竞品 对手 competitor competitors
    市场 market
    推广 营销 marketing promotion launch
    文案 copy copywriting
    公司 企业 company corporate
    行业 industry
    财报 earnings
    估值 valuation
    买方 buyside buy
    卖方 seller sellside
    论点 thesis
    投资 investment investing
    股票 stock stocks equity
    期权 option options
    期货 futures
    量化 quant quantitative
    因子 factor factors alpha
    回测 backtest backtesting
    策略 strategy
    交易 trade trades trading
    仓位 头寸 position sizing
    止损 stoploss stop
    收益 盈利 return returns profit
    亏损 亏钱 loss losses losing
    风险 risk
    行情 quote quotes
    价格 报价 price prices pricing
    开仓 入场 entry
    平仓 离场 exit
    盘前 premarket
    预算 budget
    费用 成本 cost costs expense expenses
    发票 收据 invoice receipt
    合同 协议 contract agreement
    租房 租约 rent rental lease
    菜单 menu
    菜谱 食谱 recipe
    晚饭 晚餐 dinner
    购物 shopping
    折扣 特价 打折 specials discount deal
    旅行 旅游 行程 trip travel itinerary
    酒店 hotel
    机票 航班 flight
    签证 visa
    邮件 email mail
    消息 信息 message
    新闻 news
    游戏 game
    关卡 level levels
    规则 rule rules
    设计 design
    隐私 privacy
    安全 security safety
    硬盘 磁盘 disk storage
    隐藏 hidden
    内存 memory
    苹果 apple aapl
    谷歌 google
    微软 microsoft
    特斯 tesla
    英伟 nvidia
    """
    private static let table: [String: [String]] = {
        var t: [String: [String]] = [:]
        for l in list.split(separator: "\n") {
            let g = l.split(separator: " ").map(String.init)
            for w in g { for o in g where o != w && !(t[w] ?? []).contains(o) { t[w, default: []].append(o) } }
        }
        return t
    }()
    static func same(_ w: String) -> [String] { table[w] ?? (w.hasSuffix("s") ? table[String(w.dropLast())] : nil) ?? [] }

    /// Cuts out these words, but not the same characters inside other words.
    static func without(_ gone: Set<String>, _ s: String) -> String {
        guard s.contains(where: { gone.contains(String($0)) }) else { return s }
        let t = NLTokenizer(unit: .word); t.string = s
        var out = "", at = s.startIndex
        t.enumerateTokens(in: s.startIndex..<s.endIndex) { r, _ in
            if gone.contains(String(s[r])) { out += s[at..<r.lowerBound] + " "; at = r.upperBound }
            return true
        }
        return out + s[at...]
    }

    /// Chinese words of two characters or more. Single characters side by side are joined.
    static func split(_ s: String) -> [String] {
        let s = String(s.lowercased().map { Lex.simplify($0) }), t = NLTokenizer(unit: .word); t.string = s
        var out: [String] = [], loose = ""
        func flush() { if loose.count > 1 { out.append(loose) }; loose = "" }
        t.enumerateTokens(in: s.startIndex..<s.endIndex) { r, _ in
            let w = String(s[r])
            if !Lex.isCJK(w.first!) { flush() } else if w.count == 1 { loose += w } else { flush(); out.append(w) }
            return true
        }
        flush(); return out
    }

    /// Character pairs that straddle two words ("数据" + "网站" gives "据网") say little; this finds the others.
    /// Two single characters side by side are usually a name the dictionary does not know, so those count too.
    static func solid(_ s: String) -> Set<String> {
        let t = NLTokenizer(unit: .word); t.string = s
        var out = Set<String>(), single: Character?, end = s.startIndex
        t.enumerateTokens(in: s.startIndex..<s.endIndex) { r, _ in
            let c = Array(s[r])
            guard Lex.isCJK(c[0]) else { single = nil; return true }
            if c.count > 1 { for i in 0..<(c.count - 1) { out.insert(String(c[i...(i + 1)])) }; single = nil }
            else { if let p = single, r.lowerBound == end { out.insert(String([p, c[0]])) }; single = c[0] }
            end = r.upperBound
            return true
        }
        return out
    }
}
