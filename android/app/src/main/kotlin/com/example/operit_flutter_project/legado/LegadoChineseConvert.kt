package com.example.operit_flutter_project.legado

/**
 * Lightweight zero-dependency Traditional ↔ Simplified Chinese converter and
 * Chinese chapter numeral normalizer for Legado 3.0 JS scripts (`java.t2s`,
 * `java.s2t`, `java.toNumChapter`).
 */
object LegadoChineseConvert {
    private const val TRAD =
        "萬與專業叢東絲丟兩嚴喪個豐臨為麗舉麼義烏樂喬習鄉書買亂爭於虧雲亞產畝親億僅從侖倉儀們價眾優會傘偉傳傷倫偽體餘傭俠偵側僑倆傾償儲兒兌黨蘭關興茲養獸內岡冊寫軍農馮決況凍淨涼減幾鳳憑凱擊劉則剛創刪別劑劇勸辦務動勵勁勞勢勳勝區醫華協單賣盧衛卻廠廳歷壓厭廁縣參雙發變敘疊臺葉號嘆嚇呂嗎噸聽啟吳吶嘔員嗚詠啞響團園圍國圖圓聖場壞塊堅壇壩塢墳墜壘墾墊廢廣莊慶庫應廟龐開異棄張彌彎彈強歸當錄徹徑復徵總戀懇惡惱懸驚懼慘懲懷態戰戲戶撲執擴掃揚換揮損搖搶護報擔擬攏揀擁擇掛摯掙擠攝擺據數敵斂斷無舊時曠顯晉晝暈暫暢術機殺雜權條來楊傑極構標棧棟欄樹樣橋檢檔樓歡歐歲殘毀氣氫湯溝沒沖澤潔潛灣濕溫濤漢漲漸漁滾滿滯濫滅靈災燦爐點煉熾爛煩燒燭煙熱愛爺爾牆狀獨獲獵貓獻環現電畫療瘋癢蓋盤睜瞞瞭確碼礙禮禍離種積稱穩競筆築簡範籠簽籌糾紅約級紀純紙紋紛紐線練組細織終紹經結繞繪給絕統繼續維網緊綠編緩緬緣縫縮縱羅罰罷聞聯聰聲職肅腸臉腦騰臟腳脫館艦艙藝節蓮藍藥虛處衝補裝製複裏襲見觀規視覽覺觸討訊記設許訴診評詞譯試詩該詳語誤說請諾讀課誰調談謀識證議讓負貢財責賢敗貨質販貪貧購貫貴費貼賀資賞賽贊贏趕趙躍跡踐車軌轉輪軟轟輕載較輔輛輩輝輯輸辭辨達遷過邁運還這進遠違連遲適選遺邊鄧鄰鄭郵鎮鏡長門閉問閒間閱閣陣陸陳險隱隨難靜頁頂項順須預領題類顧風飛飯飲飾飽馬駁駐駕驅騙驗鬧鬱魚魯鮮鳥鳴鵝鷹麥黃齊齒龍龜後髮隻乾幹係裡學寶實劍師孫婦將帥鬥島嶽嶺淵宮營論薦帳註繫錯絡鎖釋認淺寬銀鐵銅鋼槍鎧備貝錢幣鑽鐘錶鈴謠賦夢淚慾恥誠醜賤榮譽對癒斬尋贈奪賺講憶慮計劃幫窮饑餓蝦雞鴨豬獅蟲穀霧陽陰層階頓話顆鍋廚騎頭"
    private const val SIMP =
        "万与专业丛东丝丢两严丧个丰临为丽举么义乌乐乔习乡书买乱争于亏云亚产亩亲亿仅从仑仓仪们价众优会伞伟传伤伦伪体余佣侠侦侧侨俩倾偿储儿兑党兰关兴兹养兽内冈册写军农冯决况冻净凉减几凤凭凯击刘则刚创删别剂剧劝办务动励劲劳势勋胜区医华协单卖卢卫却厂厅历压厌厕县参双发变叙叠台叶号叹吓吕吗吨听启吴呐呕员呜咏哑响团园围国图圆圣场坏块坚坛坝坞坟坠垒垦垫废广庄庆库应庙庞开异弃张弥弯弹强归当录彻径复征总恋恳恶恼悬惊惧惨惩怀态战戏户扑执扩扫扬换挥损摇抢护报担拟拢拣拥择挂挚挣挤摄摆据数敌敛断无旧时旷显晋昼晕暂畅术机杀杂权条来杨杰极构标栈栋栏树样桥检档楼欢欧岁残毁气氢汤沟没冲泽洁潜湾湿温涛汉涨渐渔滚满滞滥灭灵灾灿炉点炼炽烂烦烧烛烟热爱爷尔墙状独获猎猫献环现电画疗疯痒盖盘睁瞒了确码碍礼祸离种积称稳竞笔筑简范笼签筹纠红约级纪纯纸纹纷纽线练组细织终绍经结绕绘给绝统继续维网紧绿编缓缅缘缝缩纵罗罚罢闻联聪声职肃肠脸脑腾脏脚脱馆舰舱艺节莲蓝药虚处冲补装制复里袭见观规视览觉触讨讯记设许诉诊评词译试诗该详语误说请诺读课谁调谈谋识证议让负贡财责贤败货质贩贪贫购贯贵费贴贺资赏赛赞赢赶赵跃迹践车轨转轮软轰轻载较辅辆辈辉辑输辞辩达迁过迈运还这进远违连迟适选遗边邓邻郑邮镇镜长门闭问闲间阅阁阵陆陈险隐随难静页顶项顺须预领题类顾风飞饭饮饰饱马驳驻驾驱骗验闹郁鱼鲁鲜鸟鸣鹅鹰麦黄齐齿龙龟后发只干干系里学宝实剑师孙妇将帅斗岛岳岭渊宫营论荐账注系错络锁释认浅宽银铁铜钢枪铠备贝钱币钻钟表铃谣赋梦泪欲耻诚丑贱荣誉对愈斩寻赠夺赚讲忆虑计划帮穷饥饿虾鸡鸭猪狮虫谷雾阳阴层阶顿话颗锅厨骑头"

    private val t2sMap: HashMap<Char, Char> by lazy {
        HashMap<Char, Char>(TRAD.length * 2).apply {
            for (i in TRAD.indices) {
                put(TRAD[i], SIMP[i])
            }
        }
    }

    private val s2tMap: HashMap<Char, Char> by lazy {
        HashMap<Char, Char>(SIMP.length * 2).apply {
            for (i in SIMP.indices) {
                putIfAbsent(SIMP[i], TRAD[i])
            }
        }
    }

    fun t2s(text: String): String {
        if (text.isEmpty()) return text
        val sb = StringBuilder(text.length)
        for (c in text) {
            sb.append(t2sMap[c] ?: c)
        }
        return sb.toString()
    }

    fun s2t(text: String): String {
        if (text.isEmpty()) return text
        val sb = StringBuilder(text.length)
        for (c in text) {
            sb.append(s2tMap[c] ?: c)
        }
        return sb.toString()
    }

    private val chapterNumRegex = Regex("""(第)([〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+)(章|节|回|集|卷|话|部|篇|折)""")
    private val volumeNumRegex = Regex("""(卷)([〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+)""")

    fun toNumChapter(title: String?): String? {
        if (title.isNullOrBlank()) return title
        val replaced = chapterNumRegex.replace(title) { m ->
            val num = parseChineseNumber(m.groupValues[2])
            if (num != null) "${m.groupValues[1]}$num${m.groupValues[3]}" else m.value
        }
        return volumeNumRegex.replace(replaced) { m ->
            val num = parseChineseNumber(m.groupValues[2])
            if (num != null) "${m.groupValues[1]}$num" else m.value
        }
    }

    private fun parseChineseNumber(raw: String): Long? {
        var total = 0L
        var section = 0L
        var current = 0L
        var hasDigit = false
        for (c in raw) {
            val digit = when (c) {
                '〇', '零' -> 0L
                '一', '壹' -> 1L
                '二', '两', '贰' -> 2L
                '三', '叁' -> 3L
                '四', '肆' -> 4L
                '五', '伍' -> 5L
                '六', '陆' -> 6L
                '七', '柒' -> 7L
                '八', '捌' -> 8L
                '九', '玖' -> 9L
                else -> -1L
            }
            if (digit >= 0L) {
                current = digit
                hasDigit = true
                continue
            }
            when (c) {
                '十', '拾' -> {
                    section += (if (current == 0L && !hasDigit) 1L else current) * 10L
                    current = 0L
                    hasDigit = true
                }
                '百', '佰' -> {
                    section += (if (current == 0L) 1L else current) * 100L
                    current = 0L
                    hasDigit = true
                }
                '千', '仟' -> {
                    section += (if (current == 0L) 1L else current) * 1000L
                    current = 0L
                    hasDigit = true
                }
                '万' -> {
                    section += current
                    total += (if (section == 0L) 1L else section) * 10000L
                    section = 0L
                    current = 0L
                    hasDigit = true
                }
                else -> return null
            }
        }
        return if (hasDigit) total + section + current else null
    }
}
