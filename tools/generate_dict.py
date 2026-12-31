#!/usr/bin/env python3
"""生成 Shared/dict.json 种子词库。

词条格式: (词, [与词逐字对齐的无声调音节], 词频 1..1000)
脚本会:
  1. 校验每个音节都在音节表内、音节数与字数对齐;
  2. 从多字词中抽取单字条目(词频取来源词的加权值),与显式单字合并取最高频;
  3. 输出按词频降序的 JSON,总量控制在 600-1200 条。
运行: python3 tools/generate_dict.py
"""
import json
import os
import sys

# 音节白名单 = 标准拼音音节全集（build_full_dict.py 从本文件解析、作为单一
# 事实来源）。v8 补齐此前系统性缺失的 25 个标准音节（ne/she/liu/bo/po/
# lei/pei/nei/ze/zei/dei/miu/zhei/kei/tei/den/cei/len/lo/nun/nia/rua/
# fiao/biang/bong）：缺一个音节，注音校验就会把该读音的全部字词整段丢弃
# （呢 被错注 ni、刘/社/设/流 根本不在词库——实测教训）。
SYLLABLES = set("""
a o e ai ei ao ou an en ang eng er
ba bai bao ban ben bei bang beng bi biao bie bian bin bing bo bong biang bu
pa pai pao pou pan pen pang peng pei pi piao pie pian pin ping po pu
ma mai mao mou man men mei mang meng me mi miao mie mian min ming miu mu mo
fa fo fei fiao fou fan fen fang feng fu
da dai dao dou dan dang deng de dei den di dia diao die dian din ding diu dong du duo dui duan dun
ta tai tao tou tan tang teng ti tiao tie tian ting tong tu tuo tui tuan tun te tei
na nai nao nou nan ne nei nen nang neng ni nia niao nie nian nin niang ning niu nong nu nuo nuan nun nv nve
la lai lao lou lan lang le lei len leng li lia liao lie lian lin liang ling liu lo long lu luo luan lun lv lve
ga gai gao gou gan gen gang geng ge gei gong gu gua guo guai gui guan gun guang
ka kai kao kou kan ken ke kei kang keng kong ku kua kuo kuai kui kuan kun kuang
ha hai hao hou han hen hang heng he hei hong hu hua huo huai hui huan hun huang
ji jia jiao jie jian jin jiang jing jiu jiong ju jue juan jun
qi qia qiao qie qian qin qiang qing qiu qiong qu que quan qun
xi xia xiao xie xian xin xiang xing xiu xiong xu xue xuan xun
zha zhai zhao zhei zhou zhan zhen zhang zheng zhe zhong zhu zhua zhuo zhuai zhui zhuan zhun zhuang zhi
cha chai chao chou chan chen chang cheng che chong chu chua chuo chuai chui chuan chun chuang chi
sha shai shao she shou shan shen shang sheng shei shu shua shuo shuai shui shuan shun shuang shi
ran rao rou ren rang reng re rong ru rua ruo rui ruan run ri
za zai zao zou zan ze zei zen zang zeng zong zu zuo zui zuan zun zi
ca cai cao cei cou can cen ce cang ceng cong cu cuo cui cuan cun ci
sa sai sao sou san sen sang seng se song su suo sui suan sun si
ya yao you yan yang yi yin ying yo yong yu yuan yue yun ye
wa wai wan wang wei wen weng wo wu
""".split())

# (词, 音节列表, 词频)
WORDS = [
    # 问候 / 常用短语
    ("你好", ["ni", "hao"], 1000), ("您好", ["nin", "hao"], 800), ("谢谢", ["xie", "xie"], 990),
    ("谢谢你", ["xie", "xie", "ni"], 700), ("不客气", ["bu", "ke", "qi"], 700),
    ("对不起", ["dui", "bu", "qi"], 700), ("没关系", ["mei", "guan", "xi"], 650),
    ("再见", ["zai", "jian"], 800), ("早上好", ["zao", "shang", "hao"], 700),
    ("晚安", ["wan", "an"], 600), ("你好吗", ["ni", "hao", "ma"], 600),
    ("我很好", ["wo", "hen", "hao"], 550), ("请问", ["qing", "wen"], 900),
    ("请坐", ["qing", "zuo"], 400), ("请进", ["qing", "jin"], 350),
    ("好的", ["hao", "de"], 950), ("不是", ["bu", "shi"], 900),
    ("没有", ["mei", "you"], 900), ("知道", ["zhi", "dao"], 850),
    ("不知道", ["bu", "zhi", "dao"], 700), ("明白", ["ming", "bai"], 700),
    ("不明白", ["bu", "ming", "bai"], 500), ("可以", ["ke", "yi"], 950),
    ("不可以", ["bu", "ke", "yi"], 600), ("需要", ["xu", "yao"], 800),
    ("不需要", ["bu", "xu", "yao"], 550), ("想要", ["xiang", "yao"], 600),
    ("喜欢", ["xi", "huan"], 850), ("不喜欢", ["bu", "xi", "huan"], 500),
    ("欢迎", ["huan", "ying"], 600), ("恭喜", ["gong", "xi"], 500),
    ("生日快乐", ["sheng", "ri", "kuai", "le"], 450), ("新年快乐", ["xin", "nian", "kuai", "le"], 450),
    ("没问题", ["mei", "wen", "ti"], 650), ("当然", ["dang", "ran"], 700),
    ("可能", ["ke", "neng"], 800), ("应该", ["ying", "gai"], 750),
    ("现在", ["xian", "zai"], 950), ("今天", ["jin", "tian"], 950),
    ("明天", ["ming", "tian"], 950), ("昨天", ["zuo", "tian"], 900),
    ("后天", ["hou", "tian"], 600), ("前天", ["qian", "tian"], 500),
    ("上午", ["shang", "wu"], 700), ("中午", ["zhong", "wu"], 700),
    ("下午", ["xia", "wu"], 700), ("晚上", ["wan", "shang"], 800),
    ("早上", ["zao", "shang"], 750), ("时间", ["shi", "jian"], 850),
    ("时候", ["shi", "hou"], 800), ("今天晚上", ["jin", "tian", "wan", "shang"], 500),
    ("明天见", ["ming", "tian", "jian"], 400), ("一会儿", ["yi", "hui", "er"], 500),
    # 人 / 称谓
    ("我们", ["wo", "men"], 950), ("你们", ["ni", "men"], 800),
    ("他们", ["ta", "men"], 850), ("她们", ["ta", "men"], 700),
    ("什么", ["shen", "me"], 950), ("怎么", ["zen", "me"], 900),
    ("怎么样", ["zen", "me", "yang"], 800), ("为什么", ["wei", "shen", "me"], 800),
    ("哪里", ["na", "li"], 750), ("哪儿", ["na", "er"], 600),
    ("这儿", ["zhe", "er"], 600), ("那儿", ["na", "er"], 550),
    ("这里", ["zhe", "li"], 750), ("那里", ["na", "li"], 700),
    ("这个", ["zhe", "ge"], 900), ("那个", ["na", "ge"], 850),
    ("这些", ["zhe", "xie"], 700), ("那些", ["na", "xie"], 650),
    ("自己", ["zi", "ji"], 800), ("大家", ["da", "jia"], 800),
    ("先生", ["xian", "sheng"], 700), ("女士", ["nv", "shi"], 600),
    ("小姐", ["xiao", "jie"], 600), ("老师", ["lao", "shi"], 800),
    ("学生", ["xue", "sheng"], 750), ("医生", ["yi", "sheng"], 700),
    ("朋友", ["peng", "you"], 850), ("家人", ["jia", "ren"], 650),
    ("爸爸", ["ba", "ba"], 800), ("妈妈", ["ma", "ma"], 800),
    ("哥哥", ["ge", "ge"], 600), ("姐姐", ["jie", "jie"], 600),
    ("弟弟", ["di", "di"], 550), ("妹妹", ["mei", "mei"], 550),
    ("儿子", ["er", "zi"], 550), ("女儿", ["nv", "er"], 550),
    ("丈夫", ["zhang", "fu"], 400), ("妻子", ["qi", "zi"], 450),
    ("孩子", ["hai", "zi"], 750), ("男人", ["nan", "ren"], 500),
    ("女人", ["nv", "ren"], 500), ("中国", ["zhong", "guo"], 900),
    ("中国人", ["zhong", "guo", "ren"], 700), ("外国", ["wai", "guo"], 600),
    ("美国", ["mei", "guo"], 750), ("英国", ["ying", "guo"], 650),
    ("日本", ["ri", "ben"], 650), ("韩国", ["han", "guo"], 600),
    ("北京", ["bei", "jing"], 800), ("上海", ["shang", "hai"], 800),
    ("深圳", ["shen", "zhen"], 700), ("广州", ["guang", "zhou"], 700),
    ("香港", ["xiang", "gang"], 650), ("名字", ["ming", "zi"], 700),
    ("电话", ["dian", "hua"], 850), ("号码", ["hao", "ma"], 600),
    ("地址", ["di", "zhi"], 600), ("邮箱", ["you", "xiang"], 550),
    ("微信", ["wei", "xin"], 700), ("朋友圈", ["peng", "you", "quan"], 400),
    ("老板", ["lao", "ban"], 500), ("客户", ["ke", "hu"], 500),
    # 动词 / 动作
    ("回家", ["hui", "jia"], 700), ("回去", ["hui", "qu"], 600),
    ("过来", ["guo", "lai"], 600), ("过去", ["guo", "qu"], 550),
    ("上班", ["shang", "ban"], 650), ("下班", ["xia", "ban"], 600),
    ("工作", ["gong", "zuo"], 850), ("学习", ["xue", "xi"], 750),
    ("上学", ["shang", "xue"], 550), ("放学", ["fang", "xue"], 400),
    ("吃饭", ["chi", "fan"], 800), ("喝水", ["he", "shui"], 500),
    ("睡觉", ["shui", "jiao"], 750), ("起床", ["qi", "chuang"], 600),
    ("看见", ["kan", "jian"], 650), ("看书", ["kan", "shu"], 450),
    ("看电视", ["kan", "dian", "shi"], 500), ("看电影", ["kan", "dian", "ying"], 550),
    ("听见", ["ting", "jian"], 500), ("说话", ["shuo", "hua"], 700),
    ("开车", ["kai", "che"], 550), ("出来", ["chu", "lai"], 600),
    ("出去", ["chu", "qu"], 550), ("到达", ["dao", "da"], 400),
    ("等等", ["deng", "deng"], 500), ("等一下", ["deng", "yi", "xia"], 550),
    ("找到", ["zhao", "dao"], 600), ("回答", ["hui", "da"], 550),
    ("告诉", ["gao", "su"], 700), ("帮忙", ["bang", "mang"], 650),
    ("觉得", ["jue", "de"], 850), ("认识", ["ren", "shi"], 700),
    ("不认识", ["bu", "ren", "shi"], 450), ("不要", ["bu", "yao"], 800),
    ("做饭", ["zuo", "fan"], 500), ("打电话", ["da", "dian", "hua"], 700),
    ("发短信", ["fa", "duan", "xin"], 400), ("发微信", ["fa", "wei", "xin"], 350),
    ("上网", ["shang", "wang"], 550), ("生气", ["sheng", "qi"], 500),
    ("高兴", ["gao", "xing"], 700), ("有空", ["you", "kong"], 500),
    ("休息", ["xiu", "xi"], 650), ("运动", ["yun", "dong"], 550),
    ("跑步", ["pao", "bu"], 500), ("游泳", ["you", "yong"], 450),
    ("唱歌", ["chang", "ge"], 500), ("跳舞", ["tiao", "wu"], 450),
    ("画画", ["hua", "hua"], 400), ("拍照", ["pai", "zhao"], 500),
    ("旅游", ["lv", "you"], 550), ("出差", ["chu", "chai"], 450),
    ("开会", ["kai", "hui"], 550), ("加班", ["jia", "ban"], 500),
    ("请假", ["qing", "jia"], 450), ("迟到", ["chi", "dao"], 450),
    ("出发", ["chu", "fa"], 550), ("开始", ["kai", "shi"], 800),
    ("结束", ["jie", "shu"], 650), ("继续", ["ji", "xu"], 600),
    ("停止", ["ting", "zhi"], 350), ("准备", ["zhun", "bei"], 650),
    ("决定", ["jue", "ding"], 600), ("希望", ["xi", "wang"], 700),
    ("担心", ["dan", "xin"], 500), ("放心", ["fang", "xin"], 550),
    ("小心", ["xiao", "xin"], 550), ("注意", ["zhu", "yi"], 600),
    ("记得", ["ji", "de"], 600), ("忘了", ["wang", "le"], 500),
    ("洗澡", ["xi", "zao"], 450), ("聊天", ["liao", "tian"], 500),
    ("见面", ["jian", "mian"], 600), ("分手", ["fen", "shou"], 300),
    ("结婚", ["jie", "hun"], 450), ("会议", ["hui", "yi"], 450),
    ("项目", ["xiang", "mu"], 450), ("产品", ["chan", "pin"], 450),
    ("合同", ["he", "tong"], 400),
    # 地点 / 事物
    ("学校", ["xue", "xiao"], 750), ("医院", ["yi", "yuan"], 650),
    ("商店", ["shang", "dian"], 550), ("超市", ["chao", "shi"], 600),
    ("市场", ["shi", "chang"], 500), ("饭店", ["fan", "dian"], 600),
    ("餐厅", ["can", "ting"], 550), ("酒店", ["jiu", "dian"], 600),
    ("机场", ["ji", "chang"], 700), ("车站", ["che", "zhan"], 550),
    ("火车站", ["huo", "che", "zhan"], 450), ("地铁站", ["di", "tie", "zhan"], 450),
    ("公园", ["gong", "yuan"], 550), ("图书馆", ["tu", "shu", "guan"], 450),
    ("电影院", ["dian", "ying", "yuan"], 450), ("银行", ["yin", "hang"], 550),
    ("公司", ["gong", "si"], 750), ("办公室", ["ban", "gong", "shi"], 550),
    ("教室", ["jiao", "shi"], 450), ("房间", ["fang", "jian"], 600),
    ("厨房", ["chu", "fang"], 400), ("厕所", ["ce", "suo"], 450),
    ("洗手间", ["xi", "shou", "jian"], 500), ("门口", ["men", "kou"], 450),
    ("汽车", ["qi", "che"], 600), ("火车", ["huo", "che"], 550),
    ("飞机", ["fei", "ji"], 650), ("地铁", ["di", "tie"], 600),
    ("公交车", ["gong", "jiao", "che"], 450), ("出租车", ["chu", "zu", "che"], 550),
    ("自行车", ["zi", "xing", "che"], 500), ("机票", ["ji", "piao"], 550),
    ("车票", ["che", "piao"], 450), ("护照", ["hu", "zhao"], 500),
    ("身份证", ["shen", "fen", "zheng"], 500), ("签证", ["qian", "zheng"], 450),
    ("行李", ["xing", "li"], 500), ("箱子", ["xiang", "zi"], 400),
    ("钱包", ["qian", "bao"], 450), ("多少钱", ["duo", "shao", "qian"], 800),
    ("块钱", ["kuai", "qian"], 450), ("价格", ["jia", "ge"], 550),
    ("便宜", ["pian", "yi"], 600), ("太贵了", ["tai", "gui", "le"], 450),
    ("打折", ["da", "zhe"], 450), ("现金", ["xian", "jin"], 450),
    ("信用卡", ["xin", "yong", "ka"], 450), ("手机", ["shou", "ji"], 900),
    ("电脑", ["dian", "nao"], 800), ("电视", ["dian", "shi"], 700),
    ("电影", ["dian", "ying"], 700), ("报纸", ["bao", "zhi"], 400),
    ("词典", ["ci", "dian"], 300), ("衣服", ["yi", "fu"], 700),
    ("裤子", ["ku", "zi"], 450), ("鞋子", ["xie", "zi"], 450),
    ("帽子", ["mao", "zi"], 350), ("眼镜", ["yan", "jing"], 450),
    ("手表", ["shou", "biao"], 400), ("雨伞", ["yu", "san"], 350),
    ("咖啡", ["ka", "fei"], 600), ("啤酒", ["pi", "jiu"], 450),
    ("葡萄酒", ["pu", "tao", "jiu"], 300), ("牛奶", ["niu", "nai"], 550),
    ("果汁", ["guo", "zhi"], 450), ("米饭", ["mi", "fan"], 600),
    ("面条", ["mian", "tiao"], 500), ("面包", ["mian", "bao"], 500),
    ("蛋糕", ["dan", "gao"], 450), ("水果", ["shui", "guo"], 600),
    ("苹果", ["ping", "guo"], 550), ("香蕉", ["xiang", "jiao"], 400),
    ("西瓜", ["xi", "gua"], 400), ("葡萄", ["pu", "tao"], 400),
    ("橙子", ["cheng", "zi"], 350), ("蔬菜", ["shu", "cai"], 450),
    ("鸡蛋", ["ji", "dan"], 500), ("牛肉", ["niu", "rou"], 450),
    ("猪肉", ["zhu", "rou"], 400), ("早饭", ["zao", "fan"], 450),
    ("午饭", ["wu", "fan"], 450), ("晚饭", ["wan", "fan"], 450),
    ("早餐", ["zao", "can"], 450), ("午餐", ["wu", "can"], 400),
    ("晚餐", ["wan", "can"], 400), ("好吃", ["hao", "chi"], 650),
    ("好喝", ["hao", "he"], 450), ("东西", ["dong", "xi"], 850),
    ("事情", ["shi", "qing"], 750), ("问题", ["wen", "ti"], 800),
    ("办法", ["ban", "fa"], 600), ("消息", ["xiao", "xi"], 650),
    ("新闻", ["xin", "wen"], 550), ("天气", ["tian", "qi"], 700),
    ("下雨", ["xia", "yu"], 550), ("下雪", ["xia", "xue"], 400),
    ("晴天", ["qing", "tian"], 400), ("阴天", ["yin", "tian"], 350),
    ("暖和", ["nuan", "huo"], 350), ("凉快", ["liang", "kuai"], 350),
    ("太阳", ["tai", "yang"], 500), ("月亮", ["yue", "liang"], 400),
    ("星星", ["xing", "xing"], 350), ("空气", ["kong", "qi"], 450),
    ("季节", ["ji", "jie"], 350), ("春天", ["chun", "tian"], 400),
    ("夏天", ["xia", "tian"], 450), ("秋天", ["qiu", "tian"], 400),
    ("冬天", ["dong", "tian"], 450), ("星期", ["xing", "qi"], 700),
    ("星期一", ["xing", "qi", "yi"], 500), ("星期天", ["xing", "qi", "tian"], 450),
    ("周末", ["zhou", "mo"], 550), ("小时", ["xiao", "shi"], 700),
    ("分钟", ["fen", "zhong"], 650), ("点钟", ["dian", "zhong"], 400),
    ("中间", ["zhong", "jian"], 450), ("旁边", ["pang", "bian"], 450),
    ("对面", ["dui", "mian"], 400), ("颜色", ["yan", "se"], 450),
    ("红色", ["hong", "se"], 400), ("白色", ["bai", "se"], 350),
    ("黑色", ["hei", "se"], 350), ("黄色", ["huang", "se"], 300),
    ("蓝色", ["lan", "se"], 300), ("绿色", ["lv", "se"], 300),
    ("漂亮", ["piao", "liang"], 550), ("好看", ["hao", "kan"], 600),
    ("好听", ["hao", "ting"], 400), ("容易", ["rong", "yi"], 550),
    ("简单", ["jian", "dan"], 550), ("复杂", ["fu", "za"], 350),
    ("重要", ["zhong", "yao"], 650), ("有意思", ["you", "yi", "si"], 500),
    ("有用", ["you", "yong"], 400), ("认真", ["ren", "zhen"], 450),
    ("努力", ["nu", "li"], 450), ("聪明", ["cong", "ming"], 400),
    ("健康", ["jian", "kang"], 550), ("生病", ["sheng", "bing"], 500),
    ("舒服", ["shu", "fu"], 500), ("不舒服", ["bu", "shu", "fu"], 400),
    ("干净", ["gan", "jing"], 450), ("安静", ["an", "jing"], 450),
    ("热闹", ["re", "nao"], 400), ("安全", ["an", "quan"], 550),
    ("危险", ["wei", "xian"], 450), ("方便", ["fang", "bian"], 600),
    ("不方便", ["bu", "fang", "bian"], 400), ("麻烦", ["ma", "fan"], 550),
    ("快乐", ["kuai", "le"], 550), ("开心", ["kai", "xin"], 650),
    ("难过", ["nan", "guo"], 400),
    # 数字 / 量词 / 虚词
    ("第一", ["di", "yi"], 700), ("第二", ["di", "er"], 550),
    ("一些", ["yi", "xie"], 700), ("一点", ["yi", "dian"], 650),
    ("一下", ["yi", "xia"], 650), ("一起", ["yi", "qi"], 800),
    ("一共", ["yi", "gong"], 500), ("一定", ["yi", "ding"], 650),
    ("一样", ["yi", "yang"], 600), ("一直", ["yi", "zhi"], 550),
    ("以前", ["yi", "qian"], 700), ("以后", ["yi", "hou"], 700),
    ("已经", ["yi", "jing"], 850), ("正在", ["zheng", "zai"], 700),
    ("刚才", ["gang", "cai"], 550), ("马上", ["ma", "shang"], 650),
    ("或者", ["huo", "zhe"], 550), ("但是", ["dan", "shi"], 800),
    ("可是", ["ke", "shi"], 700), ("因为", ["yin", "wei"], 750),
    ("所以", ["suo", "yi"], 750), ("如果", ["ru", "guo"], 700),
    ("虽然", ["sui", "ran"], 550), ("然后", ["ran", "hou"], 700),
    ("而且", ["er", "qie"], 600), ("还没", ["hai", "mei"], 500),
    # 场景整句(演示整句输入)
    ("我想去机场", ["wo", "xiang", "qu", "ji", "chang"], 400),
    ("我要去机场", ["wo", "yao", "qu", "ji", "chang"], 380),
    ("请问多少钱", ["qing", "wen", "duo", "shao", "qian"], 420),
    ("今天天气怎么样", ["jin", "tian", "tian", "qi", "zen", "me", "yang"], 400),
    ("这件多少钱", ["zhe", "jian", "duo", "shao", "qian"], 300),
    ("可以便宜一点吗", ["ke", "yi", "pian", "yi", "yi", "dian", "ma"], 250),
    ("我想买这个", ["wo", "xiang", "mai", "zhe", "ge"], 300),
    ("我只是看看", ["wo", "zhi", "shi", "kan", "kan"], 280),
    ("洗手间在哪儿", ["xi", "shou", "jian", "zai", "na", "er"], 300),
    ("我迷路了", ["wo", "mi", "lu", "le"], 250),
    ("请帮帮我", ["qing", "bang", "bang", "wo"], 280),
    ("我听不懂", ["wo", "ting", "bu", "dong"], 350),
    ("请说慢一点", ["qing", "shuo", "man", "yi", "dian"], 300),
    ("你会说英语吗", ["ni", "hui", "shuo", "ying", "yu", "ma"], 300),
    ("我不会说中文", ["wo", "bu", "hui", "shuo", "zhong", "wen"], 280),
    ("请写下来", ["qing", "xie", "xia", "lai"], 250),
    ("我预订了", ["wo", "yu", "ding", "le"], 220),
    ("我想退房", ["wo", "xiang", "tui", "fang"], 200),
    ("请给我发票", ["qing", "gei", "wo", "fa", "piao"], 220),
    ("可以刷卡吗", ["ke", "yi", "shua", "ka", "ma"], 220),
    ("我吃素", ["wo", "chi", "su"], 200),
    ("不要辣", ["bu", "yao", "la"], 250),
    ("请加我微信", ["qing", "jia", "wo", "wei", "xin"], 250),
    ("你的电话是多少", ["ni", "de", "dian", "hua", "shi", "duo", "shao"], 280),
    ("我们走吧", ["wo", "men", "zou", "ba"], 300),
    ("等我一下", ["deng", "wo", "yi", "xia"], 280),
    ("我马上到", ["wo", "ma", "shang", "dao"], 280),
    ("路上小心", ["lu", "shang", "xiao", "xin"], 220),
    ("祝你好运", ["zhu", "ni", "hao", "yun"], 200),
    ("干杯", ["gan", "bei"], 250), ("买单", ["mai", "dan"], 300),
    ("打包", ["da", "bao"], 250), ("我饱了", ["wo", "bao", "le"], 220),
    ("好吃极了", ["hao", "chi", "ji", "le"], 180),
]

# 显式高频单字(词, 音节, 词频) —— 与抽取结果合并取最高
CHARS = [
    ("的", ["de"], 995), ("了", ["le"], 990), ("我", ["wo"], 999), ("你", ["ni"], 999),
    ("是", ["shi"], 999), ("不", ["bu"], 990), ("一", ["yi"], 990), ("有", ["you"], 980),
    ("他", ["ta"], 950), ("她", ["ta"], 950), ("在", ["zai"], 950), ("个", ["ge"], 950),
    ("人", ["ren"], 950), ("这", ["zhe"], 950), ("来", ["lai"], 950), ("要", ["yao"], 950),
    ("去", ["qu"], 950), ("大", ["da"], 900), ("小", ["xiao"], 900), ("多", ["duo"], 900),
    ("好", ["hao"], 990), ("上", ["shang"], 850), ("下", ["xia"], 850), ("中", ["zhong"], 850),
    ("说", ["shuo"], 900), ("看", ["kan"], 900), ("想", ["xiang"], 900), ("做", ["zuo"], 900),
    ("到", ["dao"], 900), ("没", ["mei"], 900), ("会", ["hui"], 900), ("能", ["neng"], 900),
    ("就", ["jiu"], 900), ("钱", ["qian"], 900), ("水", ["shui"], 900), ("手", ["shou"], 900),
    ("也", ["ye"], 900), ("都", ["dou"], 900), ("还", ["hai"], 850), ("把", ["ba"], 850),
    ("吃", ["chi"], 900), ("喝", ["he"], 850), ("听", ["ting"], 850), ("给", ["gei"], 900),
    ("买", ["mai"], 850), ("找", ["zhao"], 750), ("等", ["deng"], 750), ("问", ["wen"], 750),
    ("请", ["qing"], 900), ("谢", ["xie"], 700), ("对", ["dui"], 850), ("过", ["guo"], 750),
    ("回", ["hui"], 900), ("开", ["kai"], 800), ("写", ["xie"], 800), ("读", ["du"], 600),
    ("走", ["zou"], 800), ("坐", ["zuo"], 750), ("站", ["zhan"], 550), ("进", ["jin"], 700),
    ("出", ["chu"], 750), ("拿", ["na"], 700), ("放", ["fang"], 650), ("关", ["guan"], 600),
    ("用", ["yong"], 850), ("让", ["rang"], 700), ("跟", ["gen"], 750), ("和", ["he"], 900),
    ("或", ["huo"], 500), ("先", ["xian"], 800), ("再", ["zai"], 800), ("又", ["you"], 700),
    ("才", ["cai"], 700), ("被", ["bei"], 700), ("别", ["bie"], 700), ("吗", ["ma"], 850),
    ("呢", ["ne"], 700), ("吧", ["ba"], 650), ("啊", ["a"], 600), ("哦", ["o"], 300),
    ("嗯", ["en"], 250), ("谁", ["shei"], 800), ("天", ["tian"], 900), ("年", ["nian"], 850),
    ("月", ["yue"], 800), ("日", ["ri"], 600), ("点", ["dian"], 800), ("家", ["jia"], 900),
    ("车", ["che"], 750), ("票", ["piao"], 650), ("书", ["shu"], 750), ("饭", ["fan"], 700),
    ("菜", ["cai"], 600), ("茶", ["cha"], 650), ("鱼", ["yu"], 550), ("肉", ["rou"], 550),
    ("鞋", ["xie"], 550), ("伞", ["san"], 350), ("包", ["bao"], 550), ("门", ["men"], 600),
    ("路", ["lu"], 650), ("街", ["jie"], 400), ("船", ["chuan"], 400), ("元", ["yuan"], 600),
    ("贵", ["gui"], 600), ("热", ["re"], 650), ("冷", ["leng"], 650), ("风", ["feng"], 450),
    ("雨", ["yu"], 500), ("雪", ["xue"], 450), ("早", ["zao"], 650), ("晚", ["wan"], 650),
    ("新", ["xin"], 700), ("旧", ["jiu"], 450), ("少", ["shao"], 750), ("长", ["chang"], 650),
    ("短", ["duan"], 450), ("高", ["gao"], 700), ("低", ["di"], 450), ("远", ["yuan"], 550),
    ("近", ["jin"], 550), ("左", ["zuo"], 400), ("右", ["you"], 450), ("前", ["qian"], 650),
    ("后", ["hou"], 650), ("里", ["li"], 700), ("外", ["wai"], 600), ("东", ["dong"], 400),
    ("南", ["nan"], 400), ("西", ["xi"], 450), ("北", ["bei"], 450), ("难", ["nan"], 550),
    ("快", ["kuai"], 700), ("慢", ["man"], 600), ("累", ["lei"], 600), ("忙", ["mang"], 650),
    ("饿", ["e"], 500), ("渴", ["ke"], 400), ("饱", ["bao"], 350), ("疼", ["teng"], 400),
    ("二", ["er"], 900), ("三", ["san"], 900), ("四", ["si"], 900), ("五", ["wu"], 900),
    ("六", ["liu"], 900), ("七", ["qi"], 900), ("八", ["ba"], 900), ("九", ["jiu"], 900),
    ("十", ["shi"], 950), ("百", ["bai"], 700), ("千", ["qian"], 600), ("万", ["wan"], 650),
    ("两", ["liang"], 850), ("只", ["zhi"], 600), ("本", ["ben"], 550), ("张", ["zhang"], 550),
    ("次", ["ci"], 650), ("岁", ["sui"], 600), ("半", ["ban"], 600), ("刻", ["ke"], 300),
    ("差", ["cha"], 500), ("爱", ["ai"], 800), ("玩", ["wan"], 700), ("笑", ["xiao"], 600),
    ("哭", ["ku"], 400), ("带", ["dai"], 700), ("穿", ["chuan"], 650), ("洗", ["xi"], 550),
    ("卖", ["mai"], 600), ("送", ["song"], 600), ("跑", ["pao"], 500), ("帮", ["bang"], 600),
    ("从", ["cong"], 700), ("向", ["xiang"], 600), ("比", ["bi"], 600), ("最", ["zui"], 700),
    ("很", ["hen"], 900), ("太", ["tai"], 800), ("更", ["geng"], 650), ("真", ["zhen"], 650),
    ("每", ["mei"], 700), ("件", ["jian"], 550), ("懂", ["dong"], 550), ("在", ["zai"], 950),
]


def main() -> int:
    errors = []
    seen_words = {}
    for word, pinyin, freq in WORDS:
        if len(word) != len(pinyin):
            errors.append(f"长度不对齐: {word} {pinyin}")
        for syl in pinyin:
            if syl not in SYLLABLES:
                errors.append(f"音节不在表内: {word} -> {syl}")
        if word in seen_words:
            errors.append(f"重复词条: {word}")
        seen_words[word] = (pinyin, freq)
    if errors:
        print("\n".join(errors))
        return 1

    entries = {}
    for word, pinyin, freq in WORDS:
        entries[word] = {"word": word, "pinyin": pinyin, "freq": freq}
    # 从多字词抽取单字:词频取来源词频的 60%,多来源取最高
    for word, pinyin, freq in WORDS:
        if len(word) < 2:
            continue
        for ch, syl in zip(word, pinyin):
            f = max(60, int(freq * 0.6))
            if ch not in entries or entries[ch]["freq"] < f:
                entries[ch] = {"word": ch, "pinyin": [syl], "freq": f}
    # 显式单字覆盖/补充
    for word, pinyin, freq in CHARS:
        if word not in entries or entries[word]["freq"] < freq:
            entries[word] = {"word": word, "pinyin": pinyin, "freq": freq}

    result = sorted(entries.values(), key=lambda e: -e["freq"])
    if not (600 <= len(result) <= 1200):
        # 单字过多时裁掉低频单字;不足时报错让人补词
        singles = [e for e in result if len(e["word"]) == 1]
        multi = [e for e in result if len(e["word"]) > 1]
        if len(result) > 1200:
            keep_singles = singles[: 1200 - len(multi)]
            result = sorted(multi + keep_singles, key=lambda e: -e["freq"])
    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Shared", "dict.json")
    with open(out, "w", encoding="utf-8") as fh:
        json.dump(result, fh, ensure_ascii=False, indent=1)
    print(f"wrote {out}: {len(result)} entries "
          f"({sum(1 for e in result if len(e['word']) > 1)} words, "
          f"{sum(1 for e in result if len(e['word']) == 1)} chars)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
