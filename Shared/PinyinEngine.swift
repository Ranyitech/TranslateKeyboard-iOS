import Foundation

/// 拼音引擎协议。
///
/// UI 层只依赖这个协议。当前实现是 LightPinyinEngine（纯 Swift 轻量引擎，
/// 只用于技术验证）；产品化时可替换为 librime 实现同一协议，UI 不用改。
/// 替换评估见 README「已知缺口」。
protocol PinyinEngine {

    /// 九宫格 T9：输入数字串（如 "4663"），返回候选词（已按分数排序）。
    func candidates(forT9 digits: String) -> [String]

    /// 26 键拼音：输入字母串（如 "nihao"，可含 ' 作分词符），返回候选词。
    func candidates(forPinyin letters: String) -> [String]

    /// T9 数字串当前最可能的音节切分（用于组字区显示，如 "ni'hao"）。
    func syllableHint(forT9 digits: String) -> String

    /// 26 键字母串的音节切分显示（如 "ni'hao"）。
    func syllableHint(forPinyin letters: String) -> String

    /// 记录用户选词，用于后续候选提权。
    func recordSelection(_ word: String)

    /// 上屏联想：给定刚上屏的词，返回联想词（v3 排序：bigram 后继词 >
    /// 以它开头的词组 > 少量常用虚词），供候选栏在上屏后切换到联想模式。
    func associations(after word: String) -> [String]

    /// 词库是否已加载完成（词库在后台队列异步解析，键盘首屏不等它）。
    var isDictionaryReady: Bool { get }

    /// 词库加载完成时回调一次（主线程）。已加载完成则立即回调。
    func whenDictionaryReady(_ handler: @escaping () -> Void)
}

/// 完整无声调拼音音节表（ü 以 v 代替：nv / lv / nve / lve）。
/// 切分、校验、T9 映射都以此表为准。
enum PinyinSyllables {
    static let all: [String] = [
        "a", "o", "e", "ai", "ei", "ao", "ou", "an", "en", "ang", "eng", "er",
        "ba", "bai", "bao", "ban", "ben", "bei", "bang", "beng", "bi", "biao", "bie", "bian", "bin", "bing", "bu",
        "pa", "pai", "pao", "pou", "pan", "pen", "pang", "peng", "pi", "piao", "pie", "pian", "pin", "ping", "pu",
        "ma", "mai", "mao", "mou", "man", "men", "mei", "mang", "meng", "me", "mi", "miao", "mie", "mian", "min", "ming", "mu", "mo",
        "fa", "fo", "fei", "fou", "fan", "fen", "fang", "feng", "fu",
        "da", "dai", "dao", "dou", "dan", "dang", "deng", "de", "di", "dia", "diao", "die", "dian", "din", "ding", "diu", "dong", "du", "duo", "dui", "duan", "dun",
        "ta", "tai", "tao", "tou", "tan", "tang", "teng", "ti", "tiao", "tie", "tian", "ting", "tong", "tu", "tuo", "tui", "tuan", "tun", "te",
        "na", "nai", "nao", "nou", "nan", "nen", "nang", "neng", "ni", "niao", "nie", "nian", "nin", "niang", "ning", "niu", "nong", "nu", "nuo", "nuan", "nv", "nve",
        "la", "lai", "lao", "lou", "lan", "lang", "leng", "le", "li", "lia", "liao", "lie", "lian", "lin", "liang", "ling", "long", "lu", "luo", "luan", "lun", "lv", "lve",
        "ga", "gai", "gao", "gou", "gan", "gen", "gang", "geng", "ge", "gei", "gong", "gu", "gua", "guo", "guai", "gui", "guan", "gun", "guang",
        "ka", "kai", "kao", "kou", "kan", "ken", "ke", "kang", "keng", "kong", "ku", "kua", "kuo", "kuai", "kui", "kuan", "kun", "kuang",
        "ha", "hai", "hao", "hou", "han", "hen", "hang", "heng", "he", "hei", "hong", "hu", "hua", "huo", "huai", "hui", "huan", "hun", "huang",
        "ji", "jia", "jiao", "jie", "jian", "jin", "jiang", "jing", "jiu", "jiong", "ju", "jue", "juan", "jun",
        "qi", "qia", "qiao", "qie", "qian", "qin", "qiang", "qing", "qiu", "qiong", "qu", "que", "quan", "qun",
        "xi", "xia", "xiao", "xie", "xian", "xin", "xiang", "xing", "xiu", "xiong", "xu", "xue", "xuan", "xun",
        "zha", "zhai", "zhao", "zhou", "zhan", "zhen", "zhang", "zheng", "zhe", "zhong", "zhu", "zhua", "zhuo", "zhuai", "zhui", "zhuan", "zhun", "zhuang", "zhi",
        "cha", "chai", "chao", "chou", "chan", "chen", "chang", "cheng", "che", "chong", "chu", "chua", "chuo", "chuai", "chui", "chuan", "chun", "chuang", "chi",
        "sha", "shai", "shao", "shou", "shan", "shen", "shang", "sheng", "shei", "shu", "shua", "shuo", "shuai", "shui", "shuan", "shun", "shuang", "shi",
        "ran", "rao", "rou", "ren", "rang", "reng", "re", "rong", "ru", "ruo", "rui", "ruan", "run", "ri",
        "za", "zai", "zao", "zou", "zan", "zen", "zang", "zeng", "zong", "zu", "zuo", "zui", "zuan", "zun", "zi",
        "ca", "cai", "cao", "cou", "can", "cen", "ce", "cang", "ceng", "cong", "cu", "cuo", "cui", "cuan", "cun", "ci",
        "sa", "sai", "sao", "sou", "san", "sen", "sang", "seng", "se", "song", "su", "suo", "sui", "suan", "sun", "si",
        "ya", "yao", "you", "yan", "yang", "yi", "yin", "ying", "yo", "yong", "yu", "yuan", "yue", "yun", "ye",
        "wa", "wai", "wan", "wang", "wei", "wen", "weng", "wo", "wu"
    ]

    static let set: Set<String> = Set(all)

    /// 字母 -> T9 数字
    static let t9Digit: [Character: Character] = [
        "a": "2", "b": "2", "c": "2",
        "d": "3", "e": "3", "f": "3",
        "g": "4", "h": "4", "i": "4",
        "j": "5", "k": "5", "l": "5",
        "m": "6", "n": "6", "o": "6",
        "p": "7", "q": "7", "r": "7", "s": "7",
        "t": "8", "u": "8", "v": "8",
        "w": "9", "x": "9", "y": "9", "z": "9"
    ]

    static func t9Code(of syllable: String) -> String {
        String(syllable.map { t9Digit[$0] ?? "0" })
    }
}
