import UIKit

/// TranslateKeyboard 键盘扩展主控制器。
///
/// 结构（自上而下）：
///   译文预览行 -> 候选栏（组字显示 + 候选横滚 + 地球键）-> 布局容器（T9 / QWERTY / 符号）
///
/// 组字状态机：
///   composing（T9 存数字串，QWERTY 中文存字母串）-> 点候选上屏该词并留在当前句
///   -> 句尾标点/换行结束当前句。当前句已确认的中文会被累积，
///   实时送译；点译文预览行时，把本句已上屏的中文逐字删除、整体换成译文上屏。
final class KeyboardViewController: UIInputViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {

    private enum Layout {
        case t9
        case qwerty
        case symbols(returnTo: ReturnTarget)
        enum ReturnTarget { case t9, qwerty }
    }

    private let settings = KeyboardSettings.shared
    private let engine: PinyinEngine = LightPinyinEngine()
    private let translator = GatewayTranslator()

    // MARK: 状态

    private var layout: Layout = .t9
    /// QWERTY 布局下是否为英文直输（T9 布局恒为中文）
    private var englishMode = false
    private var shifted = false
    /// 组字中的原始输入：T9 时是数字串，QWERTY 中文时是字母串（含 ' 分词符）
    private var composing = ""
    /// 当前句已确认上屏的中文（用于整句翻译与译文替换）
    private var sentenceBuffer = ""
    /// 本句已上屏字符数（点译文时需要逐字删回这么多）
    private var sentenceInsertedCount = 0
    /// 当前译文预览全文（流式累积结果）
    private var currentTranslation = ""
    /// v13 双候选的副译文（口语版）：解析到 [[B]] 段后才有值，
    /// 模型只返回一个版本时为 nil，译文行回退单译文显示。
    private var currentSecondaryTranslation: String?
    /// v13 双向翻译的英文句缓冲：QWERTY 英文直输时逐字累积
    /// （中文句走 sentenceBuffer，两条缓冲按 englishMode 分流，
    /// pendingTranslationText 与 translationTapped 的删回计数都按
    /// 当前模式取对应缓冲）。译文的来源标记也在这里记：
    /// translationSourceIsLatin 决定点译文时删回哪条缓冲的计数。
    private var latinBuffer = ""
    private var latinInsertedCount = 0
    private var translationSourceIsLatin = false
    /// v13 候选整屏展开态：展开时网格面板盖住键区（layoutView 隐藏），
    /// 收起精确恢复。任何一次 refreshCandidates 都会先收起面板，
    /// 保证网格数据永远是当前组字的全量候选。
    private var candidatesExpanded = false
    /// 上屏联想的基准词：刚上屏的词非空时，候选栏切到联想模式；
    /// 一旦开始新的组字输入就清空，恢复正常组字候选。
    private var associationBase: String?
    /// v9 候选全量列表与懒加载状态：候选全量可达后可能有几百条，
    /// 不一次性建全部按钮——组字候选先建首批 candidateBatchSize 个，
    /// 横滑接近末尾时自动续建下一批（scrollViewDidScroll 触发）。
    /// 联想模式量小（≤ 约 22 个），仍一次建完，candidateBatchMode=false。
    private var fullCandidateWords: [String] = []
    private var builtCandidateCount = 0
    private var candidateBatchMode = false
    private let candidateBatchSize = 60

    // MARK: UI

    /// 译文行（v10）：「译文 › 」前缀 Label 固定不滚 + 正文 Label 进横向
    /// ScrollView 滑动查看（旧实现正文是 truncatingTail 的单行 Label，
    /// 长译文尾部被省略号截断、永远看不到）。
    private let translationPrefixLabel = UILabel()
    private let translationBodyLabel = UILabel()
    private let translationScroll = UIScrollView()
    private let translationRow = UIView()
    /// v13 双候选：副译文与分隔符，和主译文一起排在 translationScroll
    /// 内的横排 stack 里（主 → 「｜」→ 副），副译文有独立点按区，
    /// 点它上屏它自己那条（见 secondaryTranslationTapped）。
    private let translationSeparatorLabel = UILabel()
    private let translationSecondaryLabel = UILabel()
    /// v13 目标语言快捷切换标签（「→ 英」）：钉在翻译开关 pill 右侧、
    /// 译文滚动区左侧，高 22 与 pill 齐平；点按在候选行位置展开
    /// 语言选择列表（languagePanel）。读写 settings.targetLanguage，
    /// 与容器 App 设置页同一个 key（tk.targetLanguage）。
    private let languageTagButton = UIButton(type: .system)
    /// v11 键盘内翻译开关（pill）：钉在译文行左侧。读写的是
    /// KeyboardSettings.translationEnabled（App Group UserDefaults
    /// key "tk.translationEnabled"），与容器 App 设置页的
    /// 「启用实时翻译」Toggle 同一个值，不另建平行标志。
    /// v12 外观改版：高 22、描边 + 轻阴影 + 状态指示点，两态都有
    /// 按钮感；按钮类用 TogglePillButton（isHighlighted 换底色，
    /// 与 KeyboardViews.KeyButton 的按下反馈同一做法）。
    private let translationToggleButton = TogglePillButton(type: .system)
    /// v18 静默口径的状态：翻译失败不产生任何 UI 文案（原始错误
    /// 只进 GatewayTranslator 的 os_log）。lastGoodTranslation 记
    /// 同文本上一次的成功译文——整轮重试+兜底都失败时，若失败的
    /// 正是这个文本就继续显示它，不露失败痕迹；translationFailedText
    /// 记已静默失败的文本——译文行对它回中性占位（不再假装
    /// 「翻译中…」），用户继续输入改了文本后自然进入下一轮送译。
    private var lastGoodTranslation: (text: String, primary: String, secondary: String?)?
    private var translationFailedText: String?
    private let composingLabel = UILabel()
    private let candidateScroll = UIScrollView()
    private let candidateStack = UIStackView()
    private let layoutContainer = UIView()
    private var layoutView: UIView?
    /// 候选行本体（v13 起存引用）：语言选择面板展开时把它隐藏，
    /// 面板顶替它的位置（同高 40，键盘总高不变）。
    private let candidateRowView = UIStackView()
    /// v13 候选展开钮：候选行右侧、收起钮（chevron.down）左侧，
    /// 同款 24pt 圆形底，图标 chevron.up 与收起钮区分；展开态
    /// 图标换 xmark（点它收起，面板内另有收起入口）。无组字候选
    /// 时置灰禁用（refreshCandidates 里刷）。
    private let candidateExpandButton = UIButton(type: .system)
    /// v13 语言选择面板：藏在 root stack 里（candidateRow 之后），
    /// 默认 hidden；展开时 candidateRowView 隐藏、它顶上（同高 40）。
    private let languagePanel = UIView()
    private var languageButtons: [TargetLanguage: UIButton] = [:]
    /// v13 候选网格面板：layoutContainer 的子视图，默认 hidden；
    /// 展开时 layoutView 隐藏、它盖住键区，高度 = 当前布局键区高
    /// （T9 244 / QWERTY 194 / 符号 270，由 candidateGridHeightConstraint
    /// 按布局更新）——键盘总高与收起态逐点一致（324 / 274 / 符号 350），收起即精确
    /// 恢复，不存在第二套高度口径。
    private let candidateGridPanel = UIView()
    private let candidateGridScroll = UIScrollView()
    private let candidateGridStack = UIStackView()
    private let candidateGridTitleLabel = UILabel()
    private var candidateGridHeightConstraint: NSLayoutConstraint?
    /// v17 译文展开钮：译文行右端的 24pt 圆形小钮（specialFace 底，
    /// 与候选行圆钮同款），图标 arrow.up.left.and.arrow.down.right
    /// 表「展开」语义（比候选展开钮的 chevron.up 更直白），展开态
    /// 换 xmark。有可显示译文时才可点，无译文置灰（见
    /// refreshTranslationExpandButton，refreshTranslationRow 每次刷）。
    private let translationExpandButton = UIButton(type: .system)
    /// v17 译文选择面板：layoutContainer 的子视图（与候选网格面板
    /// 同口径），默认 hidden；展开时盖住键区，每个译文版本一行
    /// （chip 标签 + 多行全文），点哪行上屏哪条并自动收起。高度 =
    /// 当前布局键区高（translationPanelHeightConstraint 随 showLayout
    /// 更新，与候选网格面板同一组数值）——展开/收起键盘总高同为
    /// 基线值（324 / 274 / 符号 350），收起精确恢复。
    private var translationsExpanded = false
    private let translationPanel = UIView()
    private let translationPanelScroll = UIScrollView()
    private let translationPanelStack = UIStackView()
    private let translationPanelTitleLabel = UILabel()
    private var translationPanelHeightConstraint: NSLayoutConstraint?
    /// v13 按键震动生成器：全程复用这两个实例并在 viewWillAppear
    /// 里 prepare，绝不每次按键新建（新建的生成器来不及 prepare，
    /// 反馈会丢且费电）。开关读 settings.hapticsEnabled。
    private let impactFeedback = UIImpactFeedbackGenerator(style: .light)
    private let selectionFeedback = UISelectionFeedbackGenerator()
    /// 键盘根视图总高度约束：常量按当前布局内容实算，showLayout 时更新（v4）
    private var rootHeightConstraint: NSLayoutConstraint?

    // MARK: 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        buildUI()
        showLayout(.t9)
        refreshCandidates()
        refreshTranslationRow()
        // 词库在后台异步加载，好了之后刷一遍候选（首屏不等词库）
        engine.whenDictionaryReady { [weak self] in
            self?.refreshCandidates()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 从容器 App 改完设置回来，重新读一遍共享设置
        refreshTranslationRow()
        refreshTranslation()
        // v13：震动生成器提前 prepare，按键时反馈不延迟
        if settings.hapticsEnabled {
            impactFeedback.prepare()
            selectionFeedback.prepare()
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        // 外部文本变化（如宿主 App 清空输入框）时，句缓冲可能失效；
        // 原型阶段只做保守处理：上下文为空则重置当前句。
        if (textDocumentProxy.documentContextBeforeInput ?? "").isEmpty && composing.isEmpty {
            sentenceBuffer = ""
            sentenceInsertedCount = 0
            latinBuffer = ""
            latinInsertedCount = 0
        }
    }

    // MARK: UI 构建

    private func buildUI() {
        view.backgroundColor = KeyPalette.keyboardBackground

        // 键盘总高度按内容实算：译文行 26 + 候选行 40 + 键区（布局自带定死总高）
        // + root 间距 8 + 上下边距 6。旧值写死 308 与任何布局都对不上，宿主授予
        // 高度与内容不符时，多余高度会被弹性布局灌进键行（v4 底部行被撑 3 倍的
        // 链条之一）。常量改存起来，由 showLayout 按当前布局更新；
        // 初始布局是 T9，先给 324（v5 紧凑化后的实算值）。
        rootHeightConstraint = view.heightAnchor.constraint(equalToConstant: 324)
        rootHeightConstraint?.priority = .defaultHigh
        rootHeightConstraint?.isActive = true

        // 译文预览行（v10 改横滑）：前缀「译文 › 」固定不滚，正文放进横向
        // ScrollView，单行不换行、Label 按文本内容定宽，contentSize 即文本
        // 全宽——长译文尾部不再被省略号吞掉，用户左右滑即可看全。
        // 约束模式与候选栏滚动区同款（已真机验证）：正文 Label 四边钉
        // contentLayoutGuide、高钉 frameLayoutGuide，纵向不可滚。
        translationPrefixLabel.text = "译文 › "
        translationPrefixLabel.font = .systemFont(ofSize: 15)
        translationPrefixLabel.textColor = .secondaryLabel
        translationPrefixLabel.isHidden = true
        translationPrefixLabel.setContentHuggingPriority(.required, for: .horizontal)
        translationPrefixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        translationBodyLabel.font = .systemFont(ofSize: 15)
        translationBodyLabel.textColor = .secondaryLabel
        // .byClipping：正文绝不生成省略号，截断只许发生在可视区之外
        translationBodyLabel.lineBreakMode = .byClipping
        translationBodyLabel.numberOfLines = 1
        // v13 双候选：主/副译文与分隔符排进一个横向 stack 再整体进
        // 滚动区（约束模式与候选栏同款：stack 四边钉 contentLayoutGuide、
        // 高钉 frameLayoutGuide）。主译文吸收横向富余（左对齐文本，
        // frame 变宽不影响字形位置），副译文不许被拉伸——它的点按区
        // 必须恰好是它自己的文字宽。
        translationSeparatorLabel.text = "｜"
        translationSeparatorLabel.font = .systemFont(ofSize: 15)
        translationSeparatorLabel.textColor = .tertiaryLabel
        translationSeparatorLabel.isHidden = true
        translationSeparatorLabel.setContentHuggingPriority(.required, for: .horizontal)
        translationSecondaryLabel.font = .systemFont(ofSize: 15)
        translationSecondaryLabel.textColor = .secondaryLabel
        translationSecondaryLabel.lineBreakMode = .byClipping
        translationSecondaryLabel.numberOfLines = 1
        translationSecondaryLabel.isHidden = true
        translationSecondaryLabel.isUserInteractionEnabled = true
        translationSecondaryLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        translationSecondaryLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        // 副译文独立点按区：点它只上屏副译文。整行 tap 对落在副译文
        // 上的触摸在 delegate 里排除（见 shouldReceive），不会误触
        // 主译文上屏。cancelsTouchesInView=false 与整行 tap 同口径：
        // 拖动时 tap 自动失败、滚动 pan 接管。
        let secondaryTap = UITapGestureRecognizer(target: self, action: #selector(secondaryTranslationTapped))
        secondaryTap.cancelsTouchesInView = false
        translationSecondaryLabel.addGestureRecognizer(secondaryTap)
        let translationTextStack = UIStackView(arrangedSubviews: [
            translationBodyLabel, translationSeparatorLabel, translationSecondaryLabel
        ])
        translationTextStack.axis = .horizontal
        translationTextStack.spacing = 8
        translationTextStack.translatesAutoresizingMaskIntoConstraints = false
        translationScroll.addSubview(translationTextStack)
        translationScroll.showsHorizontalScrollIndicator = false
        translationScroll.contentInsetAdjustmentBehavior = .never
        // 防模糊（v6 同款教训）：iOS 26 滚动区软边缘效果会把靠近边缘的
        // 内容渐进模糊，译文首尾正贴滚动区左右沿，四边必须关掉，
        // 否则刚修好的可读性又被边缘模糊带糊回去。
        if #available(iOS 26.0, *) {
            for effect in [translationScroll.topEdgeEffect, translationScroll.bottomEdgeEffect,
                           translationScroll.leftEdgeEffect, translationScroll.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        NSLayoutConstraint.activate([
            translationTextStack.leadingAnchor.constraint(equalTo: translationScroll.contentLayoutGuide.leadingAnchor),
            translationTextStack.trailingAnchor.constraint(equalTo: translationScroll.contentLayoutGuide.trailingAnchor),
            translationTextStack.topAnchor.constraint(equalTo: translationScroll.contentLayoutGuide.topAnchor),
            translationTextStack.bottomAnchor.constraint(equalTo: translationScroll.contentLayoutGuide.bottomAnchor),
            translationTextStack.heightAnchor.constraint(equalTo: translationScroll.frameLayoutGuide.heightAnchor)
        ])

        // 前缀 + 滚动区横排进译文行；前缀 hidden 时 stack 自动收起其宽度，
        // 滚动区顺势补到行首（状态文案无前缀、整行可用）。
        let translationContent = UIStackView(arrangedSubviews: [translationPrefixLabel, translationScroll])
        translationContent.axis = .horizontal
        translationContent.spacing = 0
        translationContent.translatesAutoresizingMaskIntoConstraints = false
        translationRow.addSubview(translationContent)
        translationRow.backgroundColor = .secondarySystemBackground
        translationRow.layer.cornerRadius = 6
        translationRow.layer.masksToBounds = true
        // 手势冲突处理：tap 挂在整行（前缀与滚动区都覆盖到），且
        // cancelsTouchesInView = false——触摸同时到达滚动区：轻点时触摸
        // 基本不动，tap 正常识别、上屏完整译文；拖动时触摸移动超出 tap
        // 的容忍范围，tap 自动失败，滚动区的 pan 接管滑动。
        // 两者不会互相吞掉。
        let translationTap = UITapGestureRecognizer(target: self, action: #selector(translationTapped))
        translationTap.cancelsTouchesInView = false
        // v11：delegate 用来把落在翻译开关 pill 上的触摸排除在整行 tap
        // 之外（见 gestureRecognizer(_:shouldReceive:)），否则点开关
        // 关翻译的同时会把已有译文误上屏。
        translationTap.delegate = self
        translationRow.addGestureRecognizer(translationTap)

        // v11 翻译开关 pill：钉在译文行左侧、垂直居中；正文 stack 的
        // leading 改钉到 pill 右侧（见下方约束）。
        // v12 尺寸与质感：高 22（译文行 26 内上下各留 2）、圆角 11 胶囊，
        // 字号 13 semibold，左右内边距 12，整体更饱满；1pt 描边
        // （颜色随开/关状态，见 refreshTranslationToggle）+ 轻微阴影，
        // 两态都立得住「可点控件」的轮廓；标题带状态指示点（小圆点
        // 像微型开关的 knob），开/关一眼可读。
        translationToggleButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        translationToggleButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        translationToggleButton.layer.cornerRadius = 11
        translationToggleButton.layer.borderWidth = 1
        translationToggleButton.layer.shadowColor = UIColor.black.cgColor
        translationToggleButton.layer.shadowOpacity = 0.16
        translationToggleButton.layer.shadowRadius = 2.5
        translationToggleButton.layer.shadowOffset = CGSize(width: 0, height: 1)
        translationToggleButton.setContentHuggingPriority(.required, for: .horizontal)
        translationToggleButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        translationToggleButton.translatesAutoresizingMaskIntoConstraints = false
        translationToggleButton.addAction(UIAction { [weak self] _ in self?.translationToggleTapped() }, for: .touchUpInside)
        translationRow.addSubview(translationToggleButton)
        refreshTranslationToggle()

        // v13 语言标签：与 pill 同高 22 的描边小 chip（底色用普通键面
        // 与行底拉开层次、橙字明示可点），标题「→ 英」由
        // refreshLanguageTag 按 settings.targetLanguage 刷。
        // 译文行宽有限：pill + 标签 + 滚动区三者横排，滚动区吃剩余
        // 宽度（译文本来就可横滑，不怕窄）。
        languageTagButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        languageTagButton.setTitleColor(.systemOrange, for: .normal)
        languageTagButton.backgroundColor = KeyPalette.keyFace
        languageTagButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 9, bottom: 0, right: 9)
        languageTagButton.layer.cornerRadius = 11
        languageTagButton.layer.borderWidth = 1
        languageTagButton.layer.borderColor = UIColor.separator.cgColor
        languageTagButton.setContentHuggingPriority(.required, for: .horizontal)
        languageTagButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        languageTagButton.translatesAutoresizingMaskIntoConstraints = false
        languageTagButton.addAction(UIAction { [weak self] _ in self?.languageTagTapped() }, for: .touchUpInside)
        translationRow.addSubview(languageTagButton)
        refreshLanguageTag()

        // v17 译文展开钮：译文行右端 24pt 圆形小钮（与候选行圆钮
        // 同款：specialFace 底、圆角 12 成正圆）。译文行只有 26 高，
        // 24pt 钮上下各留 1pt。滚动区 trailing 改钉到它左侧——
        // 长译文横滑时从钮下穿过，钮本身不滚。
        translationExpandButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right",
                                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)),
                                         for: .normal)
        translationExpandButton.tintColor = .label
        translationExpandButton.backgroundColor = KeyPalette.specialFace
        translationExpandButton.layer.cornerRadius = 12
        translationExpandButton.translatesAutoresizingMaskIntoConstraints = false
        translationExpandButton.addAction(UIAction { [weak self] _ in self?.toggleTranslationPanel() }, for: .touchUpInside)
        translationRow.addSubview(translationExpandButton)
        refreshTranslationExpandButton()
        NSLayoutConstraint.activate([
            translationToggleButton.leadingAnchor.constraint(equalTo: translationRow.leadingAnchor, constant: 8),
            translationToggleButton.centerYAnchor.constraint(equalTo: translationRow.centerYAnchor),
            translationToggleButton.heightAnchor.constraint(equalToConstant: 22),
            languageTagButton.leadingAnchor.constraint(equalTo: translationToggleButton.trailingAnchor, constant: 6),
            languageTagButton.centerYAnchor.constraint(equalTo: translationRow.centerYAnchor),
            languageTagButton.heightAnchor.constraint(equalToConstant: 22),
            translationExpandButton.trailingAnchor.constraint(equalTo: translationRow.trailingAnchor, constant: -8),
            translationExpandButton.centerYAnchor.constraint(equalTo: translationRow.centerYAnchor),
            translationExpandButton.widthAnchor.constraint(equalToConstant: 24),
            translationExpandButton.heightAnchor.constraint(equalToConstant: 24),
            translationContent.leadingAnchor.constraint(equalTo: languageTagButton.trailingAnchor, constant: 6),
            translationContent.trailingAnchor.constraint(equalTo: translationExpandButton.leadingAnchor, constant: -6),
            translationContent.topAnchor.constraint(equalTo: translationRow.topAnchor),
            translationContent.bottomAnchor.constraint(equalTo: translationRow.bottomAnchor)
        ])

        // 候选栏
        composingLabel.font = .systemFont(ofSize: 15, weight: .medium)
        composingLabel.textColor = .systemOrange
        composingLabel.setContentHuggingPriority(.required, for: .horizontal)
        composingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        candidateStack.axis = .horizontal
        candidateStack.spacing = 4
        candidateStack.alignment = .center
        candidateStack.translatesAutoresizingMaskIntoConstraints = false
        candidateScroll.addSubview(candidateStack)
        candidateScroll.delegate = self
        candidateScroll.showsHorizontalScrollIndicator = false
        // 候选区防裁切/防发糊（v3）：关掉系统自动 content inset 调整——
        // 键盘扩展里 .automatic 会给滚动区加顶部 inset，候选内容被顶着
        // 滚动区上沿裁掉，字形上部像蒙了层毛边；背景给完全不透明的键盘底色，
        // 不让任何系统半透明衬底透进候选区。
        candidateScroll.contentInsetAdjustmentBehavior = .never
        candidateScroll.backgroundColor = KeyPalette.keyboardBackground
        // v6 纠正真因：候选字上部发糊不是裁切。按几何算，按钮在 40pt 行内
        // 居中（frame y=4..36），字形框上下都有余量，代码里也没有任何渐变/
        // 遮罩层；真机截图的像素证据是字形被糊成光斑、峰值亮度只剩约 1/4
        // ——是模糊，不是硬切。真因是 iOS 26 UIScrollView 的软边缘效果
        // （soft edge effect）：它会把靠近滚动区边缘的内容渐进模糊，候选
        // 字形顶部距滚动区上沿只有约 9pt，正落在上沿的模糊带里；拼音串
        // Label 不在滚动区内，所以独它清晰。v3 把行高做到 48 后字形顶距边
        // 约 13pt、模糊弱到不可见，才被误判成 inset/裁切问题。这里把四边
        // 边缘效果全部关掉，候选行高保持 v5 的 40pt 不动。
        if #available(iOS 26.0, *) {
            for effect in [candidateScroll.topEdgeEffect, candidateScroll.bottomEdgeEffect,
                           candidateScroll.leftEdgeEffect, candidateScroll.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        NSLayoutConstraint.activate([
            candidateStack.leadingAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.leadingAnchor, constant: 4),
            candidateStack.trailingAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.trailingAnchor, constant: -4),
            candidateStack.topAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.topAnchor),
            candidateStack.bottomAnchor.constraint(equalTo: candidateScroll.contentLayoutGuide.bottomAnchor),
            candidateStack.heightAnchor.constraint(equalTo: candidateScroll.frameLayoutGuide.heightAnchor)
        ])

        // v12：候选行不再放地球键——v2 加的 next-keyboard 图标按钮
        // 与系统区左下角自带的地球键重复，要求去掉；这里删的只是
        // 我们自己加的这个按钮，系统层面的切换入口不受影响。

        // v13 候选展开钮：候选行右侧、收起钮左侧，同款 24pt 圆形底
        // （specialFace）；图标 chevron.up 与收起钮的 chevron.down
        // 明确区分，展开态换 xmark 表示可收起（面板内另有收起入口）。
        // 同样包一层等宽透明容器防 stack 纵向拉变形。
        candidateExpandButton.setImage(UIImage(systemName: "chevron.up",
                                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)),
                                       for: .normal)
        candidateExpandButton.tintColor = .label
        candidateExpandButton.backgroundColor = KeyPalette.specialFace
        candidateExpandButton.layer.cornerRadius = 12
        candidateExpandButton.translatesAutoresizingMaskIntoConstraints = false
        candidateExpandButton.addAction(UIAction { [weak self] _ in self?.toggleCandidateGrid() }, for: .touchUpInside)
        let expandContainer = UIView()
        expandContainer.setContentHuggingPriority(.required, for: .horizontal)
        expandContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        expandContainer.addSubview(candidateExpandButton)
        NSLayoutConstraint.activate([
            candidateExpandButton.widthAnchor.constraint(equalToConstant: 24),
            candidateExpandButton.heightAnchor.constraint(equalToConstant: 24),
            candidateExpandButton.centerXAnchor.constraint(equalTo: expandContainer.centerXAnchor),
            candidateExpandButton.centerYAnchor.constraint(equalTo: expandContainer.centerYAnchor),
            expandContainer.widthAnchor.constraint(equalToConstant: 24)
        ])

        // v11 收起按钮：候选行右侧。SF Symbol
        // chevron.down 小图标（11pt bold）+ 极淡圆形底衬托
        // （KeyPalette.specialFace），24pt 见方，尺寸克制、
        // 不抢眼。candidateRow 是 .fill 对齐的 stack、行高 40，
        // 按钮直接进 stack 会被纵向拉满、圆底拉变形，所以先包一层
        // 等宽透明容器，按钮在容器内居中，圆底保持正圆。
        let dismissButton = UIButton(type: .system)
        dismissButton.setImage(UIImage(systemName: "chevron.down",
                                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)),
                               for: .normal)
        dismissButton.tintColor = .label
        dismissButton.backgroundColor = KeyPalette.specialFace
        dismissButton.layer.cornerRadius = 12
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.addAction(UIAction { [weak self] _ in self?.dismissKeyboard() }, for: .touchUpInside)
        let dismissContainer = UIView()
        dismissContainer.setContentHuggingPriority(.required, for: .horizontal)
        dismissContainer.setContentCompressionResistancePriority(.required, for: .horizontal)
        dismissContainer.addSubview(dismissButton)
        NSLayoutConstraint.activate([
            dismissButton.widthAnchor.constraint(equalToConstant: 24),
            dismissButton.heightAnchor.constraint(equalToConstant: 24),
            dismissButton.centerXAnchor.constraint(equalTo: dismissContainer.centerXAnchor),
            dismissButton.centerYAnchor.constraint(equalTo: dismissContainer.centerYAnchor),
            dismissContainer.widthAnchor.constraint(equalToConstant: 24)
        ])

        candidateRowView.addArrangedSubview(composingLabel)
        candidateRowView.addArrangedSubview(candidateScroll)
        candidateRowView.addArrangedSubview(expandContainer)
        candidateRowView.addArrangedSubview(dismissContainer)
        candidateRowView.axis = .horizontal
        candidateRowView.spacing = 6
        // 候选行高：v3 曾 40 -> 48pt（当时以为是防裁切）；v5 紧凑化回到 40pt。
        // v6 定案：发糊真因是滚动区软边缘效果（已在上方关掉），与行高无关，
        // 40pt 保持不变；按钮 32pt 在行内居中，字形框（17pt，约 9.9..30.2pt）
        // 完整落在行内，.never inset 与不透明底保留。
        candidateRowView.heightAnchor.constraint(equalToConstant: 40).isActive = true

        buildLanguagePanel()
        buildCandidateGridPanel()
        buildTranslationPanel()

        layoutContainer.translatesAutoresizingMaskIntoConstraints = false

        let root = UIStackView(arrangedSubviews: [translationRow, candidateRowView, languagePanel, layoutContainer])
        root.axis = .vertical
        root.spacing = 4
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 3),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3),
            translationRow.heightAnchor.constraint(equalToConstant: 26)
        ])
    }

    /// v13 语言选择面板：高 40（与候选行同高，展开/收起键盘总高
    /// 不变），默认 hidden。内容 = 横向滚动的语言按钮列（6 种语言
    /// 全名，选中态橙底白字）+ 右侧固定关闭钮。点某个语言即写回
    /// settings.targetLanguage 并收起（见 selectTargetLanguage）。
    private func buildLanguagePanel() {
        languagePanel.isHidden = true
        languagePanel.backgroundColor = KeyPalette.keyboardBackground
        languagePanel.heightAnchor.constraint(equalToConstant: 40).isActive = true

        let languageStack = UIStackView()
        languageStack.axis = .horizontal
        languageStack.spacing = 6
        languageStack.alignment = .center
        languageStack.translatesAutoresizingMaskIntoConstraints = false
        for language in TargetLanguage.allCases {
            let button = UIButton(type: .system)
            button.setTitle(language.displayName, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
            button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
            button.layer.cornerRadius = 8
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
            button.addAction(UIAction { [weak self] _ in self?.selectTargetLanguage(language) }, for: .touchUpInside)
            languageButtons[language] = button
            languageStack.addArrangedSubview(button)
        }
        let languageScroll = UIScrollView()
        languageScroll.addSubview(languageStack)
        languageScroll.showsHorizontalScrollIndicator = false
        languageScroll.contentInsetAdjustmentBehavior = .never
        languageScroll.translatesAutoresizingMaskIntoConstraints = false
        // 同 v6 口径：关掉 iOS 26 滚动区软边缘效果，免得首尾按钮发糊
        if #available(iOS 26.0, *) {
            for effect in [languageScroll.topEdgeEffect, languageScroll.bottomEdgeEffect,
                           languageScroll.leftEdgeEffect, languageScroll.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        NSLayoutConstraint.activate([
            languageStack.leadingAnchor.constraint(equalTo: languageScroll.contentLayoutGuide.leadingAnchor),
            languageStack.trailingAnchor.constraint(equalTo: languageScroll.contentLayoutGuide.trailingAnchor),
            languageStack.topAnchor.constraint(equalTo: languageScroll.contentLayoutGuide.topAnchor),
            languageStack.bottomAnchor.constraint(equalTo: languageScroll.contentLayoutGuide.bottomAnchor),
            languageStack.heightAnchor.constraint(equalTo: languageScroll.frameLayoutGuide.heightAnchor)
        ])
        let closeButton = UIButton(type: .system)
        closeButton.setImage(UIImage(systemName: "xmark",
                                     withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)),
                             for: .normal)
        closeButton.tintColor = .label
        closeButton.backgroundColor = KeyPalette.specialFace
        closeButton.layer.cornerRadius = 12
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.addAction(UIAction { [weak self] _ in self?.closeLanguagePanel() }, for: .touchUpInside)
        languagePanel.addSubview(languageScroll)
        languagePanel.addSubview(closeButton)
        NSLayoutConstraint.activate([
            languageScroll.leadingAnchor.constraint(equalTo: languagePanel.leadingAnchor),
            languageScroll.topAnchor.constraint(equalTo: languagePanel.topAnchor),
            languageScroll.bottomAnchor.constraint(equalTo: languagePanel.bottomAnchor),
            languageScroll.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),
            closeButton.trailingAnchor.constraint(equalTo: languagePanel.trailingAnchor, constant: -2),
            closeButton.centerYAnchor.constraint(equalTo: languagePanel.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24)
        ])
        refreshLanguagePanel()
    }

    /// v13 候选网格面板：layoutContainer 的子视图（不是 root stack
    /// 成员），默认 hidden；展开时盖住键区。结构 = 标题行（30pt：
    /// 左「全部候选 · N」、右「收起」钮）+ 纵向滚动的网格区。
    /// 高度约束存 candidateGridHeightConstraint，由 showLayout 按
    /// 当前布局键区高更新（T9 244 / QWERTY 194 / 符号 270），与 layoutView 等高
    /// ——展开/收起两种状态下键盘总高同为基线值，不溢出不错位。
    private func buildCandidateGridPanel() {
        candidateGridPanel.isHidden = true
        candidateGridPanel.backgroundColor = KeyPalette.keyboardBackground
        candidateGridPanel.translatesAutoresizingMaskIntoConstraints = false
        layoutContainer.addSubview(candidateGridPanel)
        candidateGridHeightConstraint = candidateGridPanel.heightAnchor.constraint(equalToConstant: 244)
        NSLayoutConstraint.activate([
            candidateGridPanel.leadingAnchor.constraint(equalTo: layoutContainer.leadingAnchor),
            candidateGridPanel.trailingAnchor.constraint(equalTo: layoutContainer.trailingAnchor),
            candidateGridPanel.topAnchor.constraint(equalTo: layoutContainer.topAnchor),
            candidateGridHeightConstraint!
        ])

        candidateGridTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        candidateGridTitleLabel.textColor = .secondaryLabel
        candidateGridTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        let collapseButton = UIButton(type: .system)
        collapseButton.setTitle("收起", for: .normal)
        collapseButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        collapseButton.setTitleColor(.systemOrange, for: .normal)
        collapseButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 2)
        collapseButton.translatesAutoresizingMaskIntoConstraints = false
        collapseButton.addAction(UIAction { [weak self] _ in self?.toggleCandidateGrid() }, for: .touchUpInside)
        candidateGridPanel.addSubview(candidateGridTitleLabel)
        candidateGridPanel.addSubview(collapseButton)
        NSLayoutConstraint.activate([
            candidateGridTitleLabel.leadingAnchor.constraint(equalTo: candidateGridPanel.leadingAnchor, constant: 8),
            candidateGridTitleLabel.topAnchor.constraint(equalTo: candidateGridPanel.topAnchor),
            candidateGridTitleLabel.heightAnchor.constraint(equalToConstant: 30),
            collapseButton.trailingAnchor.constraint(equalTo: candidateGridPanel.trailingAnchor, constant: -4),
            collapseButton.topAnchor.constraint(equalTo: candidateGridPanel.topAnchor),
            collapseButton.heightAnchor.constraint(equalToConstant: 30)
        ])

        candidateGridStack.axis = .vertical
        candidateGridStack.spacing = 4
        candidateGridStack.alignment = .leading
        candidateGridStack.translatesAutoresizingMaskIntoConstraints = false
        candidateGridScroll.addSubview(candidateGridStack)
        candidateGridScroll.showsVerticalScrollIndicator = false
        candidateGridScroll.contentInsetAdjustmentBehavior = .never
        candidateGridScroll.translatesAutoresizingMaskIntoConstraints = false
        // 同 v6 口径：关掉 iOS 26 滚动区软边缘效果，免得网格首尾行发糊
        if #available(iOS 26.0, *) {
            for effect in [candidateGridScroll.topEdgeEffect, candidateGridScroll.bottomEdgeEffect,
                           candidateGridScroll.leftEdgeEffect, candidateGridScroll.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        NSLayoutConstraint.activate([
            candidateGridStack.leadingAnchor.constraint(equalTo: candidateGridScroll.contentLayoutGuide.leadingAnchor, constant: 8),
            candidateGridStack.trailingAnchor.constraint(equalTo: candidateGridScroll.contentLayoutGuide.trailingAnchor, constant: -8),
            candidateGridStack.topAnchor.constraint(equalTo: candidateGridScroll.contentLayoutGuide.topAnchor, constant: 2),
            candidateGridStack.bottomAnchor.constraint(equalTo: candidateGridScroll.contentLayoutGuide.bottomAnchor, constant: -2),
            candidateGridStack.widthAnchor.constraint(equalTo: candidateGridScroll.frameLayoutGuide.widthAnchor, constant: -16)
        ])
        candidateGridPanel.addSubview(candidateGridScroll)
        NSLayoutConstraint.activate([
            candidateGridScroll.leadingAnchor.constraint(equalTo: candidateGridPanel.leadingAnchor),
            candidateGridScroll.trailingAnchor.constraint(equalTo: candidateGridPanel.trailingAnchor),
            candidateGridScroll.topAnchor.constraint(equalTo: candidateGridPanel.topAnchor, constant: 30),
            candidateGridScroll.bottomAnchor.constraint(equalTo: candidateGridPanel.bottomAnchor)
        ])
    }

    /// v17 译文选择面板：layoutContainer 的子视图（与候选网格面板
    /// 同口径），默认 hidden；展开时盖住键区。结构 = 标题行（30pt：
    /// 左「选择译文」、右「收起」钮）+ 纵向滚动的版本行列表。
    /// 高度约束存 translationPanelHeightConstraint，由 showLayout
    /// 按当前布局键区高更新（T9 244 / QWERTY 194 / 符号 270），与
    /// 候选网格面板同一组数值——展开/收起键盘总高同为基线值。
    /// 版本行在 rebuildTranslationPanelRows 里按当前译文重建。
    private func buildTranslationPanel() {
        translationPanel.isHidden = true
        translationPanel.backgroundColor = KeyPalette.keyboardBackground
        translationPanel.translatesAutoresizingMaskIntoConstraints = false
        layoutContainer.addSubview(translationPanel)
        translationPanelHeightConstraint = translationPanel.heightAnchor.constraint(equalToConstant: 244)
        NSLayoutConstraint.activate([
            translationPanel.leadingAnchor.constraint(equalTo: layoutContainer.leadingAnchor),
            translationPanel.trailingAnchor.constraint(equalTo: layoutContainer.trailingAnchor),
            translationPanel.topAnchor.constraint(equalTo: layoutContainer.topAnchor),
            translationPanelHeightConstraint!
        ])

        translationPanelTitleLabel.text = "选择译文"
        translationPanelTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        translationPanelTitleLabel.textColor = .secondaryLabel
        translationPanelTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        let collapseButton = UIButton(type: .system)
        collapseButton.setTitle("收起", for: .normal)
        collapseButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
        collapseButton.setTitleColor(.systemOrange, for: .normal)
        collapseButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 2)
        collapseButton.translatesAutoresizingMaskIntoConstraints = false
        collapseButton.addAction(UIAction { [weak self] _ in self?.toggleTranslationPanel() }, for: .touchUpInside)
        translationPanel.addSubview(translationPanelTitleLabel)
        translationPanel.addSubview(collapseButton)
        NSLayoutConstraint.activate([
            translationPanelTitleLabel.leadingAnchor.constraint(equalTo: translationPanel.leadingAnchor, constant: 8),
            translationPanelTitleLabel.topAnchor.constraint(equalTo: translationPanel.topAnchor),
            translationPanelTitleLabel.heightAnchor.constraint(equalToConstant: 30),
            collapseButton.trailingAnchor.constraint(equalTo: translationPanel.trailingAnchor, constant: -4),
            collapseButton.topAnchor.constraint(equalTo: translationPanel.topAnchor),
            collapseButton.heightAnchor.constraint(equalToConstant: 30)
        ])

        translationPanelStack.axis = .vertical
        translationPanelStack.spacing = 8
        translationPanelStack.alignment = .fill
        translationPanelStack.translatesAutoresizingMaskIntoConstraints = false
        translationPanelScroll.addSubview(translationPanelStack)
        translationPanelScroll.showsVerticalScrollIndicator = false
        translationPanelScroll.contentInsetAdjustmentBehavior = .never
        translationPanelScroll.translatesAutoresizingMaskIntoConstraints = false
        // 同 v6 口径：关掉 iOS 26 滚动区软边缘效果，免得版本行发糊
        if #available(iOS 26.0, *) {
            for effect in [translationPanelScroll.topEdgeEffect, translationPanelScroll.bottomEdgeEffect,
                           translationPanelScroll.leftEdgeEffect, translationPanelScroll.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        NSLayoutConstraint.activate([
            translationPanelStack.leadingAnchor.constraint(equalTo: translationPanelScroll.contentLayoutGuide.leadingAnchor, constant: 8),
            translationPanelStack.trailingAnchor.constraint(equalTo: translationPanelScroll.contentLayoutGuide.trailingAnchor, constant: -8),
            translationPanelStack.topAnchor.constraint(equalTo: translationPanelScroll.contentLayoutGuide.topAnchor, constant: 2),
            translationPanelStack.bottomAnchor.constraint(equalTo: translationPanelScroll.contentLayoutGuide.bottomAnchor, constant: -2),
            translationPanelStack.widthAnchor.constraint(equalTo: translationPanelScroll.frameLayoutGuide.widthAnchor, constant: -16)
        ])
        translationPanel.addSubview(translationPanelScroll)
        NSLayoutConstraint.activate([
            translationPanelScroll.leadingAnchor.constraint(equalTo: translationPanel.leadingAnchor),
            translationPanelScroll.trailingAnchor.constraint(equalTo: translationPanel.trailingAnchor),
            translationPanelScroll.topAnchor.constraint(equalTo: translationPanel.topAnchor, constant: 30),
            translationPanelScroll.bottomAnchor.constraint(equalTo: translationPanel.bottomAnchor)
        ])
    }

    private func showLayout(_ newLayout: Layout) {
        layout = newLayout
        // 根高度随布局更新：键区 T9 = 244、QWERTY = 194、符号 = 270
        // （v16 符号页单独加高，网格完整 3 行，见 KeyboardViews），
        // 总高 = 26（译文）+ 40（候选）+ 键区 + 8（root 间距）+ 6（上下边距）
        switch newLayout {
        case .t9: rootHeightConstraint?.constant = 324
        case .qwerty: rootHeightConstraint?.constant = 274
        case .symbols: rootHeightConstraint?.constant = 350
        }
        // v13：切布局时两个临时面板一律收起（网格数据是旧布局的候选、
        // 语言面板也该回候选行）；网格面板高度跟新布局键区高走。
        // v17：译文选择面板同理一律收起，高度跟新布局键区高走。
        candidatesExpanded = false
        candidateGridPanel.isHidden = true
        refreshExpandButtonIcon()
        translationsExpanded = false
        translationPanel.isHidden = true
        refreshTranslationExpandButton()
        closeLanguagePanel()
        switch newLayout {
        case .t9:
            candidateGridHeightConstraint?.constant = 244
            translationPanelHeightConstraint?.constant = 244
        case .qwerty:
            candidateGridHeightConstraint?.constant = 194
            translationPanelHeightConstraint?.constant = 194
        case .symbols:
            candidateGridHeightConstraint?.constant = 270
            translationPanelHeightConstraint?.constant = 270
        }
        layoutView?.removeFromSuperview()
        let handler: (KeyAction) -> Void = { [weak self] action in self?.handle(action) }
        // v13 手感包：空格长按拖动的字符增量回调（三个布局共用）
        let dragHandler: (Int) -> Void = { [weak self] delta in self?.handleSpaceDrag(delta) }
        let built: UIView
        switch newLayout {
        case .t9:
            built = KeyboardLayoutBuilder.t9(handler: handler, spaceDragHandler: dragHandler)
        case .qwerty:
            built = KeyboardLayoutBuilder.qwerty(english: englishMode, shifted: shifted, handler: handler, spaceDragHandler: dragHandler)
        case .symbols(let target):
            built = KeyboardLayoutBuilder.symbols(backAction: target == .t9 ? .showT9 : .showQwerty, handler: handler, spaceDragHandler: dragHandler)
        }
        built.translatesAutoresizingMaskIntoConstraints = false
        layoutContainer.addSubview(built)
        // v4：布局视图只贴上/左/右，不贴底——它自带定死总高（244/194/符号 270）。
        // 宿主若授予比请求更高的键盘高度，残余高度只会落在 layoutContainer
        // 里键区下方的空白（透出键盘底色），绝不进任何一行键。
        NSLayoutConstraint.activate([
            built.leadingAnchor.constraint(equalTo: layoutContainer.leadingAnchor),
            built.trailingAnchor.constraint(equalTo: layoutContainer.trailingAnchor),
            built.topAnchor.constraint(equalTo: layoutContainer.topAnchor)
        ])
        layoutView = built
    }

    // MARK: 按键处理

    // MARK: v13 按键震动反馈

    /// 普通输入键（字母/数字/标点/分词/空格点按）：轻震一下。
    /// 生成器是 VC 的复用实例（viewWillAppear 已 prepare），
    /// 开关关时直接返回。空格的长按拖动不走这里（见 handleSpaceDrag）。
    private func fireLightHaptic() {
        guard settings.hapticsEnabled else { return }
        impactFeedback.impactOccurred()
    }

    /// 候选点选与功能键（删除/回车/切换/开关等）：选择反馈震动。
    private func fireSelectionHaptic() {
        guard settings.hapticsEnabled else { return }
        selectionFeedback.selectionChanged()
    }

    /// v13 空格长按拖动：SpaceKeyButton 按 20pt/字符换算出的增量
    /// 到这里，逐字符调 adjustTextPosition 移动文档光标（正 = 右移）。
    /// 组字中光标不在文档里（组字串尚未上屏），拖动不生效；
    /// 每跨一个字符给一次选择反馈（开关关时自动静默）。
    private func handleSpaceDrag(_ delta: Int) {
        guard delta != 0, composing.isEmpty else { return }
        textDocumentProxy.adjustTextPosition(byCharacterOffset: delta)
        fireSelectionHaptic()
    }

    private func handle(_ action: KeyAction) {
        // v13 震动分发：普通输入键 .light，功能键 selectionChanged
        switch action {
        case .input, .punctuation, .segment, .space:
            fireLightHaptic()
        case .delete, .enter, .shift, .dismiss, .nextKeyboard,
             .showT9, .showQwerty, .showSymbols, .toggleLanguage:
            fireSelectionHaptic()
        }
        switch action {
        case .input(let value):
            handleInput(value)
        case .punctuation(let mark):
            commitTopCandidateIfNeeded()
            associationBase = nil
            insertSentenceText(mark)
            if "。？！".contains(mark) { endSentence() }
            refreshAll()
        case .segment:
            if isChineseComposing { composing += "'" ; refreshCandidates() }
        case .delete:
            handleDelete()
        case .space:
            handleSpace()
        case .enter:
            if !composing.isEmpty { commitTopCandidateIfNeeded() } else { textDocumentProxy.insertText("\n"); endSentence() }
            refreshAll()
        case .shift:
            shifted.toggle()
            if case .qwerty = layout { showLayout(.qwerty) }
        case .dismiss:
            dismissKeyboard()
        case .nextKeyboard:
            advanceToNextInputMode()
        case .showT9:
            englishMode = false
            associationBase = nil
            showLayout(.t9)
        case .showQwerty:
            associationBase = nil
            showLayout(.qwerty)
        case .showSymbols:
            let target: Layout.ReturnTarget
            switch layout {
            case .t9: target = .t9
            default: target = .qwerty
            }
            showLayout(.symbols(returnTo: target))
        case .toggleLanguage:
            toggleLanguage()
        }
    }

    /// 当前布局是否为中文组字模式（T9 恒是；QWERTY 看 englishMode）
    private var isChineseComposing: Bool {
        switch layout {
        case .t9: return true
        case .qwerty: return !englishMode
        case .symbols: return false
        }
    }

    private func handleInput(_ value: String) {
        // 开始新的组字输入，退出上屏联想模式
        associationBase = nil
        switch layout {
        case .symbols:
            textDocumentProxy.insertText(value)
        case .t9:
            composing += value
            refreshCandidates()
        case .qwerty:
            if englishMode {
                textDocumentProxy.insertText(value)
                // v13 双向：英文直输也要进翻译管线——逐字记入英文句
                // 缓冲（存的是实际插入的文本，含 shift 大写），
                // pendingTranslationText 在英文模式下取这条缓冲，
                // GatewayTranslator 按拉丁主导自动译成中文。
                latinBuffer += value
                latinInsertedCount += value.count
                if shifted { shifted = false; showLayout(.qwerty) }
                refreshTranslation()
            } else {
                composing += value.lowercased()
                refreshCandidates()
            }
        }
    }

    private func handleDelete() {
        if !composing.isEmpty {
            composing.removeLast()
            refreshCandidates()
            refreshTranslation()
        } else {
            associationBase = nil
            textDocumentProxy.deleteBackward()
            refreshCandidates()
            if englishMode {
                // 英文模式删的是英文句缓冲（与中文句缓冲互不串扰）
                if !latinBuffer.isEmpty {
                    latinBuffer.removeLast()
                    latinInsertedCount = max(0, latinInsertedCount - 1)
                    refreshTranslation()
                }
            } else if !sentenceBuffer.isEmpty {
                sentenceBuffer.removeLast()
                sentenceInsertedCount = max(0, sentenceInsertedCount - 1)
                refreshTranslation()
            }
        }
    }

    private func handleSpace() {
        if !composing.isEmpty {
            commitTopCandidateIfNeeded()
            associationBase = nil
        } else {
            textDocumentProxy.insertText(" ")
            if englishMode {
                // 英文空格是词间分隔，要进英文句缓冲（句缓冲只记中文
                // 的旧口径在 v13 双向后不再成立）；末尾的 refreshAll
                // 会带着新缓冲重新送译。
                latinBuffer += " "
                latinInsertedCount += 1
            }
        }
        refreshAll()
    }

    private func toggleLanguage() {
        associationBase = nil
        if englishMode {
            englishMode = false
            showLayout(.t9)
        } else {
            englishMode = true
            composing = ""
            showLayout(.qwerty)
        }
        refreshCandidates()
    }

    // MARK: 候选与组字

    private var currentCandidates: [String] {
        guard !composing.isEmpty else { return [] }
        switch layout {
        case .t9: return engine.candidates(forT9: composing)
        case .qwerty: return engine.candidates(forPinyin: composing)
        case .symbols: return []
        }
    }

    private func refreshCandidates() {
        // v13：候选数据一变，网格面板先收起（它展示的是上一份全量
        // 列表）；点网格里的候选上屏也经这里，天然满足「上屏后
        // 自动收起」。展开钮可用态在本函数各出口统一刷。
        if candidatesExpanded {
            candidatesExpanded = false
            candidateGridPanel.isHidden = true
            layoutView?.isHidden = false
            refreshExpandButtonIcon()
        }
        candidateStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        builtCandidateCount = 0
        fullCandidateWords = []
        candidateBatchMode = false
        if composing.isEmpty {
            composingLabel.text = ""
        } else {
            switch layout {
            case .t9: composingLabel.text = engine.syllableHint(forT9: composing)
            case .qwerty: composingLabel.text = engine.syllableHint(forPinyin: composing)
            case .symbols: composingLabel.text = ""
            }
        }
        // 上屏联想模式：没有组字输入、刚有词上屏时，候选栏切成联想词
        if composing.isEmpty, let base = associationBase {
            for word in engine.associations(after: base) {
                candidateStack.addArrangedSubview(makeCandidateButton(word, highlighted: false) { [weak self] in
                    self?.selectAssociation(word)
                })
            }
            candidateScroll.setContentOffset(.zero, animated: false)
            refreshExpandButtonState()
            return
        }
        // v9：组字候选全量可能有几百条，只存列表、先建首批，余下靠
        // 横滑懒加载续建（见 buildNextCandidateBatch / scrollViewDidScroll）
        candidateBatchMode = true
        fullCandidateWords = currentCandidates
        buildNextCandidateBatch()
        candidateScroll.setContentOffset(.zero, animated: false)
        refreshExpandButtonState()
    }

    /// v9 懒加载：把全量候选的下一批（candidateBatchSize 个）建成按钮
    /// 追加到候选栏末尾。首选候选（index 0）的高亮样式只在第一批出现。
    private func buildNextCandidateBatch() {
        guard candidateBatchMode else { return }
        let end = min(builtCandidateCount + candidateBatchSize, fullCandidateWords.count)
        guard end > builtCandidateCount else { return }
        for index in builtCandidateCount..<end {
            let candidate = fullCandidateWords[index]
            candidateStack.addArrangedSubview(makeCandidateButton(candidate, highlighted: index == 0) { [weak self] in
                self?.selectCandidate(candidate)
            })
        }
        builtCandidateCount = end
    }

    /// v9 懒加载触发：横滑到接近已建内容末尾（剩余不足 260pt）时续建
    /// 下一批，直到全量建完。contentSize 尚未布局（width=0）时不触发，
    /// 避免刷新瞬间把批次误建满。
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === candidateScroll, candidateBatchMode,
              builtCandidateCount < fullCandidateWords.count,
              candidateScroll.contentSize.width > 0 else { return }
        let remaining = candidateScroll.contentSize.width
            - candidateScroll.bounds.width - candidateScroll.contentOffset.x
        if remaining < 260 {
            buildNextCandidateBatch()
        }
    }

    // MARK: v13 候选整屏展开（网格面板）

    /// 展开钮可用态：只有组字候选模式（candidateBatchMode）且全量
    /// 列表非空时可点；联想模式与空组字时置灰。图标随展开态切换
    /// （chevron.up = 可展开，xmark = 已展开可收起）。
    private func refreshExpandButtonState() {
        let enabled = candidateBatchMode && !fullCandidateWords.isEmpty
        candidateExpandButton.isEnabled = enabled
        candidateExpandButton.alpha = enabled ? 1 : 0.35
        refreshExpandButtonIcon()
    }

    private func refreshExpandButtonIcon() {
        let name = candidatesExpanded ? "xmark" : "chevron.up"
        candidateExpandButton.setImage(UIImage(systemName: name,
                                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)),
                                       for: .normal)
    }

    /// 展开/收起切换（展开钮与面板内「收起」钮共用）。
    /// 展开：用当前全量候选重建网格 -> 面板显示、键区隐藏。
    /// 收起：面板隐藏、键区恢复。键盘总高两种状态相同（面板与
    /// 键区等高，见 buildCandidateGridPanel），无高度跳变。
    private func toggleCandidateGrid() {
        fireSelectionHaptic()
        candidatesExpanded.toggle()
        if candidatesExpanded {
            // v17：两个键区面板互斥——展开候选网格前先收起译文面板
            // （此时 candidatesExpanded 已为 true，closeTranslationPanel
            // 不会把键区误恢复出来）
            if translationsExpanded { closeTranslationPanel() }
            rebuildCandidateGrid()
            candidateGridPanel.isHidden = false
            layoutView?.isHidden = true
            candidateGridScroll.setContentOffset(.zero, animated: false)
        } else {
            candidateGridPanel.isHidden = true
            layoutView?.isHidden = false
        }
        refreshExpandButtonIcon()
    }

    /// 按按钮实际固有宽度贪心分行重建网格：数据 = fullCandidateWords
    /// 全量（v9 口径，不是第一屏的 60 个）。每行是一个横向 stack
    /// （高 40、按钮 32，与候选栏同款按钮），行宽超过可用宽就换行；
    /// 可用宽 = 键盘宽 - root 边距 8 - 网格左右内边距 16 - 余量 2。
    private func rebuildCandidateGrid() {
        candidateGridStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        candidateGridTitleLabel.text = "全部候选 · \(fullCandidateWords.count)"
        let available = max(120, view.bounds.width - 26)
        var rowStack: UIStackView?
        var rowWidth: CGFloat = 0
        for (index, word) in fullCandidateWords.enumerated() {
            let button = makeCandidateButton(word, highlighted: index == 0) { [weak self] in
                self?.selectCandidate(word)
            }
            let width = button.intrinsicContentSize.width
            if let current = rowStack, rowWidth + 6 + width <= available {
                current.addArrangedSubview(button)
                rowWidth += 6 + width
            } else {
                let row = UIStackView()
                row.axis = .horizontal
                row.spacing = 6
                row.alignment = .center
                row.heightAnchor.constraint(equalToConstant: 40).isActive = true
                row.addArrangedSubview(button)
                candidateGridStack.addArrangedSubview(row)
                rowStack = row
                rowWidth = width
            }
        }
    }

    private func makeCandidateButton(_ title: String, highlighted: Bool,
                                     onTap: @escaping () -> Void) -> UIButton {
        let button = UIButton(type: .system)
        button.setTitle(title, for: .normal)
        button.setTitleColor(.label, for: .normal)
        button.titleLabel?.font = .systemFont(ofSize: highlighted ? 17 : 16,
                                              weight: highlighted ? .semibold : .regular)
        button.titleLabel?.lineBreakMode = .byTruncatingTail
        // 不再用 contentEdgeInsets 撑高度（iOS 15 起已弃用、新系统上行为不稳）：
        // 改显式高度（v3 为 36pt，v5 紧凑化缩到 32pt）。v6 候选字号再降一档
        // （首选 17pt semibold、行高约 20.3pt；其余 16pt、行高约 19.1pt），
        // 按钮在 40pt 行内居中（y=4..36），字形框约 9.9..30.2pt，上下各留
        // 约 10pt 余量；发糊的真因是滚动区软边缘效果，已在 buildUI 里关掉。
        // 水平留白靠 stack 间距与固有宽度（含文字宽度）实现。
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        button.contentEdgeInsets = UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        if highlighted {
            // 首选候选加粗 + 高亮底色，和后面的候选拉开层级
            button.backgroundColor = .secondarySystemBackground
            button.layer.cornerRadius = 6
        }
        button.addAction(UIAction { _ in onTap() }, for: .touchUpInside)
        return button
    }

    private func selectCandidate(_ word: String) {
        fireSelectionHaptic()
        engine.recordSelection(word)
        insertSentenceText(word)
        composing = ""
        // 上屏后候选栏切到这个词的联想词
        associationBase = word
        refreshAll()
    }

    /// 点联想词：上屏，并把联想基准推进到这个词（可连续联想）
    private func selectAssociation(_ word: String) {
        fireSelectionHaptic()
        engine.recordSelection(word)
        insertSentenceText(word)
        associationBase = word
        refreshAll()
    }

    private func commitTopCandidateIfNeeded() {
        guard !composing.isEmpty, let top = currentCandidates.first else {
            composing = ""
            return
        }
        engine.recordSelection(top)
        insertSentenceText(top)
        composing = ""
    }

    /// 把一段中文记入当前句并上屏
    private func insertSentenceText(_ text: String) {
        textDocumentProxy.insertText(text)
        sentenceBuffer += text
        sentenceInsertedCount += text.count
    }

    private func endSentence() {
        sentenceBuffer = ""
        sentenceInsertedCount = 0
        latinBuffer = ""
        latinInsertedCount = 0
        translationSourceIsLatin = false
        currentTranslation = ""
        currentSecondaryTranslation = nil
        translationFailedText = nil
        associationBase = nil
        translator.cancelPending()
        refreshTranslationRow()
    }

    private func refreshAll() {
        refreshCandidates()
        refreshTranslation()
    }

    // MARK: 实时翻译

    /// 当前待译文本：英文模式 = 英文句缓冲（v13 双向，译成中文）；
    /// 中文模式 = 已确认的中文 + 组字中的首选候选（预览用，译成
    /// 设置的目标语言）。方向的最终判定在 GatewayTranslator 里
    /// 按汉字/拉丁计数做（isLatinDominant），这里只管供文本。
    private var pendingTranslationText: String {
        if englishMode { return latinBuffer }
        var text = sentenceBuffer
        if !composing.isEmpty, let top = currentCandidates.first {
            text += top
        }
        return text
    }

    private func refreshTranslation() {
        refreshTranslationRow()
        guard settings.translationEnabled, hasFullAccess else {
            translator.cancelPending()
            return
        }
        let text = pendingTranslationText
        guard !text.isEmpty else {
            currentTranslation = ""
            currentSecondaryTranslation = nil
            translationFailedText = nil
            refreshTranslationRow()
            return
        }
        // 记下这批译文的来源缓冲，点译文上屏时按它删回（见
        // commitTranslation）；后续输入会再走一遍本函数刷新标记。
        translationSourceIsLatin = englishMode
        let requestedText = text
        translator.scheduleTranslation(of: text, onUpdate: { [weak self] primary, secondary in
            guard let self else { return }
            if !primary.isEmpty {
                // 记下同文本的上次成功译文（v18 静默兜底用）；本轮
                // 若曾静默失败过，成功到达即解除失败标记
                self.lastGoodTranslation = (text: requestedText, primary: primary, secondary: secondary)
                if self.translationFailedText == requestedText {
                    self.translationFailedText = nil
                }
            }
            self.currentTranslation = primary
            self.currentSecondaryTranslation = secondary
            self.refreshTranslationRow()
        }, onFailure: { [weak self] in
            // v18 静默失败：不显示任何错误文案。有同文本的上次成功
            // 译文就恢复显示它；没有就清空并标记本轮已失败，译文行
            // 回中性占位（refreshTranslationRow 据
            // translationFailedText 判定，不再显示「翻译中…」假象）。
            guard let self else { return }
            if let good = self.lastGoodTranslation, good.text == requestedText {
                self.currentTranslation = good.primary
                self.currentSecondaryTranslation = good.secondary
            } else {
                self.currentTranslation = ""
                self.currentSecondaryTranslation = nil
                self.translationFailedText = requestedText
            }
            self.refreshTranslationRow()
        })
    }

    private func refreshTranslationRow() {
        refreshTranslationToggle()
        refreshLanguageTag()
        refreshTranslationExpandButton()
        syncTranslationPanel()
        if !settings.translationEnabled {
            showTranslationStatus("翻译已关闭", color: .tertiaryLabel)
            return
        }
        if !hasFullAccess {
            // 无完全访问：明确提示，但不影响打字
            showTranslationStatus("开启「完全访问」后可用实时翻译", color: .tertiaryLabel)
            return
        }
        if !currentTranslation.isEmpty {
            // 有译文：前缀亮出，正文进滚动区；每次更新（含流式）滚动
            // 复位到最左，不自动追尾，后半段由用户自己滑。
            // v13 双候选：副译文非空时在主译文后以「｜」分隔跟排
            // （横滑可见），副译文点按上屏走它自己的手势；流式期间
            // B 段没到之前副译文保持隐藏，只显示主译文。
            translationPrefixLabel.isHidden = false
            translationBodyLabel.text = currentTranslation
            translationBodyLabel.textColor = .label
            if let secondary = currentSecondaryTranslation, !secondary.isEmpty {
                translationSeparatorLabel.isHidden = false
                translationSecondaryLabel.isHidden = false
                translationSecondaryLabel.text = secondary
            } else {
                translationSeparatorLabel.isHidden = true
                translationSecondaryLabel.isHidden = true
            }
            translationScroll.setContentOffset(.zero, animated: false)
        } else if pendingTranslationText.isEmpty || pendingTranslationText == translationFailedText {
            // 无待译文本，或本轮送译已静默失败（v18）：中性占位，
            // 不显示任何错误、也不假装还在翻译中
            showTranslationStatus("译文将实时显示在这里，点按上屏", color: .tertiaryLabel)
        } else {
            showTranslationStatus("翻译中…", color: .secondaryLabel)
        }
    }

    /// 状态类文案（关闭/无完全访问/占位/翻译中）：无前缀，
    /// 正文整段落在滚动区里（短文案不滚动，长文案也可滑看全），
    /// 滚动位置一律复位最左。状态态下副译文与分隔符一律隐藏。
    private func showTranslationStatus(_ text: String, color: UIColor) {
        translationPrefixLabel.isHidden = true
        translationSeparatorLabel.isHidden = true
        translationSecondaryLabel.isHidden = true
        translationBodyLabel.text = text
        translationBodyLabel.textColor = color
        translationScroll.setContentOffset(.zero, animated: false)
    }

    // MARK: v11 键盘内翻译开关

    /// 开关 pill 的外观：完全由 settings.translationEnabled 决定。
    /// v12 精致化：标题 = 状态指示点（8pt 小圆点，像微型开关的
    /// knob）+ 文案，两态都靠它和描边读出「这是个开关」——
    /// 开 = 主题橙（与组字拼音串同色系）底、白字、白点，
    ///       描边用白 0.35 在橙底上压出轮廓；
    /// 关 = KeyPalette.specialFace 浅底、.label 深字、中灰点，
    ///       描边用 .separator 实色勾边，不再灰成一片像标签。
    /// 底色写入 TogglePillButton 的 faceColor/highlightedFaceColor，
    /// 按下时由按钮类按 isHighlighted 自动换到按下底色（开态压深
    /// 一档的橙、关态用 specialFaceHighlighted，与 KeyButton 同口径）。
    /// refreshTranslationRow 每次刷新都会调用它，所以从容器 App
    /// 设置页改完开关切回键盘（viewWillAppear）时 pill 也会同步。
    private func refreshTranslationToggle() {
        let enabled = settings.translationEnabled
        let title = enabled ? "翻译 · 开" : "翻译 · 关"
        let textColor: UIColor = enabled ? .white : .label
        let dotColor: UIColor = enabled ? .white : .systemGray
        // 指示点用小一号字号的实心圆字形，与正文同基线排在文案左侧
        let attributed = NSMutableAttributedString(
            string: "● ",
            attributes: [.font: UIFont.systemFont(ofSize: 8, weight: .semibold),
                         .foregroundColor: dotColor])
        attributed.append(NSAttributedString(
            string: title,
            attributes: [.font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                         .foregroundColor: textColor]))
        translationToggleButton.setTitle(title, for: .normal)
        translationToggleButton.setTitleColor(textColor, for: .normal)
        translationToggleButton.setAttributedTitle(attributed, for: .normal)
        if enabled {
            translationToggleButton.faceColor = .systemOrange
            translationToggleButton.highlightedFaceColor = UIColor.systemOrange.withAlphaComponent(0.72)
            translationToggleButton.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        } else {
            translationToggleButton.faceColor = KeyPalette.specialFace
            translationToggleButton.highlightedFaceColor = KeyPalette.specialFaceHighlighted
            translationToggleButton.layer.borderColor = UIColor.separator.cgColor
        }
        // faceColor 的 didSet 只在非按下态刷底色；状态切换瞬间若正处
        // 按下态，这里按当前 isHighlighted 补刷一次，保证颜色不滞后。
        translationToggleButton.backgroundColor = translationToggleButton.isHighlighted
            ? translationToggleButton.highlightedFaceColor
            : translationToggleButton.faceColor
    }

    /// 点开关：把新状态写回共享设置（KeyboardSettings
    /// .translationEnabled，App Group key "tk.translationEnabled"），
    /// 容器 App 设置页的 Toggle 读同一个值，反之亦然。
    /// - 关：cancelPending 取消在途请求（防抖等待中与流式接收中
    ///   都算），清掉已有译文，译文行走 v10 状态通道
    ///   显示「翻译已关闭」；此后 refreshTranslation 开头的守卫
    ///   （guard settings.translationEnabled）会拦住一切新送译，
    ///   translationTapped 也因同一条件直接返回、点行不上屏。
    /// - 开：调用 refreshTranslation，对当前已输入内容（句缓冲 +
    ///   组字首选）按现有流程重新触发一次翻译；完全访问等其余
    ///   守卫仍在 refreshTranslation 内部把关。
    private func translationToggleTapped() {
        fireSelectionHaptic()
        let enabled = !settings.translationEnabled
        settings.translationEnabled = enabled
        if enabled {
            refreshTranslation()
        } else {
            translator.cancelPending()
            currentTranslation = ""
            currentSecondaryTranslation = nil
            translationFailedText = nil
            refreshTranslationRow()
        }
    }

    // MARK: v13 目标语言快捷切换

    /// 语言标签文案：完全由 settings.targetLanguage 决定（与容器
    /// App 设置页同一个值 tk.targetLanguage）。refreshTranslationRow
    /// 每次刷新都会调它——从 App 设置页改完语言切回键盘
    /// （viewWillAppear）时标签自动同步，反之亦然。
    private func refreshLanguageTag() {
        languageTagButton.setTitle("→ \(settings.targetLanguage.shortName)", for: .normal)
    }

    /// 点语言标签：在候选行位置展开/收起语言选择面板。展开时
    /// candidateRowView 隐藏、languagePanel 顶上（同高 40，
    /// 键盘总高不变）；再点一次标签则收起恢复候选行。
    private func languageTagTapped() {
        fireSelectionHaptic()
        if languagePanel.isHidden {
            refreshLanguagePanel()
            languagePanel.isHidden = false
            candidateRowView.isHidden = true
        } else {
            closeLanguagePanel()
        }
    }

    /// 面板里每个语言按钮的选中态：当前目标语言橙底白字，
    /// 其余 specialFace 底 + 深字，一眼可读。
    private func refreshLanguagePanel() {
        for (language, button) in languageButtons {
            let selected = language == settings.targetLanguage
            button.backgroundColor = selected ? .systemOrange : KeyPalette.specialFace
            button.setTitleColor(selected ? .white : .label, for: .normal)
        }
    }

    /// 点选语言：写回共享设置（settings.targetLanguage，
    /// tk.targetLanguage，与容器 App 设置页双向同步），收起面板，
    /// 并对当前已输入内容按新目标语言重新送译一次（翻译关闭或
    /// 无完全访问时 refreshTranslation 内部守卫会拦住，只更标签）。
    private func selectTargetLanguage(_ language: TargetLanguage) {
        settings.targetLanguage = language
        closeLanguagePanel()
        refreshLanguageTag()
        refreshTranslation()
        fireSelectionHaptic()
    }

    private func closeLanguagePanel() {
        languagePanel.isHidden = true
        candidateRowView.isHidden = false
    }

    /// 译文行整行 tap（点按上屏）不许落在翻译开关 pill 上：pill 在
    /// translationRow 内部、整行 tap 的 cancelsTouchesInView=false
    /// 本会让两者同时触发——关开关的同一下若先上屏了译文就全乱了。
    /// 让手势对 pill 区域的触摸直接不接收；pill 自己的
    /// touchUpInside 不受手势影响，照常触发。
    /// 译文行整行 tap（点按上屏）不许落在这些子控件上：
    /// - 翻译开关 pill（v11）：关开关的同一下会把已有译文误上屏；
    /// - 语言标签（v13）：点它该展开语言面板，不是上屏；
    /// - 副译文 Label（v13）：它有自己的 tap，只上屏副译文那条，
    ///   整行 tap 若同时触发会把主译文也顶上去；
    /// - 译文展开钮（v17）：点它该展开/收起版本选择面板，不是上屏。
    /// 这些控件自己的动作（touchUpInside / 各自的手势）不受影响。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let touched = touch.view else { return true }
        if touched.isDescendant(of: translationToggleButton)
            || touched.isDescendant(of: languageTagButton)
            || touched.isDescendant(of: translationSecondaryLabel)
            || touched.isDescendant(of: translationExpandButton) {
            return false
        }
        return true
    }

    /// 点译文行：上屏主译文
    @objc private func translationTapped() {
        commitTranslation(currentTranslation)
    }

    /// 点副译文：只上屏副译文那条全文（独立点按区）
    @objc private func secondaryTranslationTapped() {
        guard let secondary = currentSecondaryTranslation else { return }
        commitTranslation(secondary)
    }

    // MARK: v17 译文展开选择面板

    /// 展开钮可用态与图标：有可显示的译文（翻译开 + 完全访问 +
    /// 主译文非空）时才可点，否则置灰；展开态图标
    /// 换 xmark 表示可收起（与候选展开钮同口径）。refreshTranslationRow
    /// 每次刷新都会调用，流式译文一到钮就亮。
    private func refreshTranslationExpandButton() {
        let available = settings.translationEnabled && hasFullAccess
            && !currentTranslation.isEmpty
        translationExpandButton.isEnabled = available || translationsExpanded
        translationExpandButton.alpha = translationExpandButton.isEnabled ? 1 : 0.35
        let name = translationsExpanded ? "xmark" : "arrow.up.left.and.arrow.down.right"
        let size: CGFloat = translationsExpanded ? 11 : 10
        translationExpandButton.setImage(UIImage(systemName: name,
                                                 withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .bold)),
                                         for: .normal)
    }

    /// 面板与译文状态同步（refreshTranslationRow 开头调用）：展开
    /// 期间译文被清空/关翻译就自动收起；流式更新时用最新
    /// 译文重建版本行，面板里看到的永远是当前版本。
    private func syncTranslationPanel() {
        guard translationsExpanded else { return }
        let usable = settings.translationEnabled && hasFullAccess
            && !currentTranslation.isEmpty
        if usable {
            rebuildTranslationPanelRows()
        } else {
            closeTranslationPanel()
        }
    }

    /// 展开/收起切换（展开钮与面板内「收起」钮共用）。展开：先
    /// 收起候选网格面板（两个键区面板互斥）-> 用当前译文重建
    /// 版本行 -> 面板显示、键区隐藏。收起走 closeTranslationPanel。
    /// 键盘总高不变（面板与键区等高，见 buildTranslationPanel）。
    private func toggleTranslationPanel() {
        if translationsExpanded {
            fireSelectionHaptic()
            closeTranslationPanel()
            return
        }
        guard settings.translationEnabled, hasFullAccess,
              !currentTranslation.isEmpty else { return }
        fireSelectionHaptic()
        if candidatesExpanded {
            candidatesExpanded = false
            candidateGridPanel.isHidden = true
            refreshExpandButtonIcon()
        }
        translationsExpanded = true
        rebuildTranslationPanelRows()
        translationPanel.isHidden = false
        layoutView?.isHidden = true
        translationPanelScroll.setContentOffset(.zero, animated: false)
        refreshTranslationExpandButton()
    }

    private func closeTranslationPanel() {
        translationsExpanded = false
        translationPanel.isHidden = true
        // 候选网格面板展开时键区归它盖着，不能把键区放出来
        if !candidatesExpanded {
            layoutView?.isHidden = false
        }
        refreshTranslationExpandButton()
    }

    /// 按当前译文重建版本行：主译文一行（chip「A 直译」），副译文
    /// 非空再加一行（chip「B 口语」）；只有一个版本时就一行——
    /// 长译文单版本也能借这个面板多行看全。
    private func rebuildTranslationPanelRows() {
        translationPanelStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let primary = currentTranslation
        translationPanelStack.addArrangedSubview(makeTranslationVersionRow(chip: "A 直译", text: primary) { [weak self] in
            self?.selectTranslationVersion(primary)
        })
        if let secondary = currentSecondaryTranslation, !secondary.isEmpty {
            translationPanelStack.addArrangedSubview(makeTranslationVersionRow(chip: "B 口语", text: secondary) { [weak self] in
                self?.selectTranslationVersion(secondary)
            })
        }
    }

    /// 一个版本行：圆角底（secondarySystemBackground）整行可点；
    /// 左侧 chip 小标签（橙底白字）钉在顶部，右侧译文 Label 多行
    /// 换行完整显示（numberOfLines=0，绝不单行截断——这是这个
    /// 面板存在的意义）。行是 TappableRowView，点按回调挂在行上。
    private func makeTranslationVersionRow(chip chipText: String, text: String,
                                           onTap: @escaping () -> Void) -> UIView {
        let row = TappableRowView()
        row.backgroundColor = .secondarySystemBackground
        row.layer.cornerRadius = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        row.onTap = onTap

        let chip = UIButton(type: .system)
        chip.setTitle(chipText, for: .normal)
        chip.titleLabel?.font = .systemFont(ofSize: 11, weight: .semibold)
        chip.setTitleColor(.white, for: .normal)
        chip.backgroundColor = .systemOrange
        chip.contentEdgeInsets = UIEdgeInsets(top: 2, left: 7, bottom: 2, right: 7)
        chip.layer.cornerRadius = 5
        chip.isUserInteractionEnabled = false
        chip.setContentHuggingPriority(.required, for: .horizontal)
        chip.setContentCompressionResistancePriority(.required, for: .horizontal)
        chip.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(chip)

        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 15)
        label.textColor = .label
        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)

        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 10),
            chip.topAnchor.constraint(equalTo: row.topAnchor, constant: 10),
            label.leadingAnchor.constraint(equalTo: chip.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: row.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -8)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(translationVersionRowTapped(_:)))
        row.addGestureRecognizer(tap)
        return row
    }

    @objc private func translationVersionRowTapped(_ recognizer: UITapGestureRecognizer) {
        guard let row = recognizer.view as? TappableRowView else { return }
        row.onTap?()
    }

    /// 点某个版本行：收起面板并上屏这一条（commitTranslation 内部
    /// 还有守卫与 v17 上屏清洗，剥完为空则不上屏）。
    private func selectTranslationVersion(_ text: String) {
        fireSelectionHaptic()
        closeTranslationPanel()
        commitTranslation(text)
    }

    /// 把本句已上屏原文整体替换为指定译文：组字中的内容还没上屏、
    /// 直接清掉；已上屏部分逐字删回——删哪条缓冲的计数按译文来源
    /// 标记（translationSourceIsLatin）：中文句删 sentenceInsertedCount，
    /// 英文句删 latinInsertedCount（v13 双向）。
    /// v17 上屏前最后一道清洗：文本先过 GatewayTranslator
    /// .sanitizeForCommit（与解析段内清洗同一套规则）——显示层
    /// 理论上已经干净，这里是防线末端：万一哪条路径漏过一个版本
    /// 标签，也绝不许它进用户输入框；剥完为空直接放弃上屏。
    private func commitTranslation(_ text: String) {
        let cleaned = GatewayTranslator.sanitizeForCommit(text)
        guard settings.translationEnabled, hasFullAccess,
              !cleaned.isEmpty else { return }
        composing = ""
        let deleteCount = translationSourceIsLatin ? latinInsertedCount : sentenceInsertedCount
        for _ in 0..<deleteCount {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(cleaned)
        endSentence()
        refreshCandidates()
    }
}

/// v17 译文版本行：整行可点的 UIView，点按回调直接挂在行上
/// （rebuild 时逐行赋值），免去用字典按视图查闭包的绕法。
private final class TappableRowView: UIView {
    var onTap: (() -> Void)?
}

/// v12 翻译开关 pill 的按钮类：与 KeyboardViews.KeyButton 同一做法——
/// isHighlighted 变化时在常态底色/按下底色之间切换，给明确的按下
/// 反馈。两种状态的底色对由 refreshTranslationToggle 按开关状态
/// 写入 faceColor / highlightedFaceColor，本类只负责切换。
private final class TogglePillButton: UIButton {
    var faceColor: UIColor = .clear {
        didSet { if !isHighlighted { backgroundColor = faceColor } }
    }
    var highlightedFaceColor: UIColor = .clear
    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? highlightedFaceColor : faceColor }
    }
}
