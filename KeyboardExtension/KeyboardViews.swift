import UIKit

/// 按键动作。布局构建只负责把动作交回 KeyboardViewController 处理，
/// 组字/上屏状态机全部在 VC 里，布局本身无状态（shift 除外由 VC 传入）。
enum KeyAction {
    case input(String)        // 数字（T9）/ 字母（QWERTY 组字或英文直输）/ 符号直输
    case punctuation(String)  // 中文标点：组字中先选首选候选再上屏标点
    case segment              // 分词键（'）
    case delete
    case space
    case enter
    case shift
    case dismiss
    case nextKeyboard
    case showT9
    case showQwerty
    case showSymbols
    case toggleLanguage       // 中/英切换
}

/// 按键配色（动态颜色，随深/浅色自动切换，口径参考系统键盘）：
/// 普通键面要和键盘底色拉开层次——旧版用 .systemBackground 作键面，
/// 深色下与底色同为纯黑，按键看起来「没有分格」。
enum KeyPalette {
    /// 普通键面：浅色纯白 / 深色中灰
    static let keyFace = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.26, alpha: 1)
            : UIColor(white: 1.0, alpha: 1)
    }
    /// 普通键按下态
    static let keyFaceHighlighted = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.40, alpha: 1)
            : UIColor(white: 0.84, alpha: 1)
    }
    /// 功能键面（稍深，与普通键区分）
    static let specialFace = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.13, alpha: 1)
            : UIColor(red: 0.66, green: 0.69, blue: 0.74, alpha: 1)
    }
    /// 功能键按下态
    static let specialFaceHighlighted = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.24, alpha: 1)
            : UIColor(red: 0.76, green: 0.79, blue: 0.83, alpha: 1)
    }
    /// 键盘底色
    static let keyboardBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.10, alpha: 1)
            : UIColor(red: 0.82, green: 0.84, blue: 0.87, alpha: 1)
    }
}

class KeyButton: UIButton {
    let action: KeyAction
    private let faceColor: UIColor
    private let faceHighlightedColor: UIColor

    /// 按下态高亮：切换底色（动态颜色赋值后随外观自动重解算）
    override var isHighlighted: Bool {
        didSet { backgroundColor = isHighlighted ? faceHighlightedColor : faceColor }
    }

    init(title: String, action: KeyAction, isSpecial: Bool = false) {
        self.action = action
        self.faceColor = isSpecial ? KeyPalette.specialFace : KeyPalette.keyFace
        self.faceHighlightedColor = isSpecial ? KeyPalette.specialFaceHighlighted : KeyPalette.keyFaceHighlighted
        super.init(frame: .zero)
        setTitle(title, for: .normal)
        setTitleColor(.label, for: .normal)
        titleLabel?.font = .systemFont(ofSize: isSpecial ? 15 : 20)
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.6
        backgroundColor = faceColor
        layer.cornerRadius = 5
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 0
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 长按连删的删除键：点按删一个，0.4s 后开始以 60ms 间隔连删，抬手停止。
final class RepeatDeleteButton: KeyButton {
    var onFire: (() -> Void)?
    private var timer: Timer?

    override init(title: String, action: KeyAction, isSpecial: Bool = false) {
        super.init(title: title, action: action, isSpecial: isSpecial)
        addTarget(self, action: #selector(touchDown), for: .touchDown)
        addTarget(self, action: #selector(touchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    @objc private func touchDown() {
        onFire?()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
                self?.onFire?()
            }
        }
    }

    @objc private func touchUp() {
        timer?.invalidate()
        timer = nil
    }
}

/// 空格键（v13 手感包）：普通点按照常输入空格；长按（0.22s）后进入
/// 光标拖动模式——手指水平移动按 20pt/字符换算成字符偏移增量，
/// 经 onCursorDrag 交回 VC 调 textDocumentProxy.adjustTextPosition。
/// 方向自然：右滑增量为正（光标右移）、左滑为负。
/// 进入拖动模式后，本次点按的空格必须被吞掉：长按手势识别成功时
/// 系统会取消按钮的触摸序列（touchUpInside 不再触发），suppressTap
/// 是第二道保险——构建方的 UIAction 在调 handler 前先问
/// consumeSuppressTap()；标记在下一次 touchesBegan 时也会清零，
/// 绝不误吞下一次正常点按。松手后手势结束，普通空格行为自动恢复。
final class SpaceKeyButton: KeyButton {
    /// 拖动增量回调：参数是自上次回调以来新增的字符偏移（可正可负）
    var onCursorDrag: ((Int) -> Void)?
    /// 拖动模式进出通知（true = 进入，false = 退出）
    var onDragActiveChanged: ((Bool) -> Void)?

    private var suppressTap = false
    private var dragStartX: CGFloat = 0
    private var appliedChars = 0
    /// 光标灵敏度：20pt 水平位移 = 1 个字符
    private let pointsPerCharacter: CGFloat = 20

    override init(title: String, action: KeyAction, isSpecial: Bool = false) {
        super.init(title: title, action: action, isSpecial: isSpecial)
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = 0.22
        // 默认 allowableMovement 只有 10pt：按住后快速拖动会在识别
        // 成功前先让手势失败。放宽到近乎不限，识别只看按住时长。
        press.allowableMovement = 10_000
        addGestureRecognizer(press)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        suppressTap = false
        super.touchesBegan(touches, with: event)
    }

    /// 这次点按是否已被光标拖动消费。问过即清零。
    func consumeSuppressTap() -> Bool {
        defer { suppressTap = false }
        return suppressTap
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            suppressTap = true
            dragStartX = gesture.location(in: self).x
            appliedChars = 0
            onDragActiveChanged?(true)
        case .changed:
            let dx = gesture.location(in: self).x - dragStartX
            // Int() 向零截断：正负对称，|位移| 不足 20pt 时不动光标
            let total = Int(dx / pointsPerCharacter)
            let delta = total - appliedChars
            if delta != 0 {
                appliedChars = total
                onCursorDrag?(delta)
            }
        case .ended, .cancelled, .failed:
            onDragActiveChanged?(false)
        default:
            break
        }
    }
}

/// 布局构建器：返回纵向 UIStackView，VC 把它塞进布局容器即可。
enum KeyboardLayoutBuilder {

    private static func row(_ buttons: [UIButton], height: CGFloat = 44) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: buttons)
        stack.axis = .horizontal
        stack.spacing = 6
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.heightAnchor.constraint(equalToConstant: height).isActive = true
        return stack
    }

    private static func column(_ rows: [UIStackView]) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = 6
        // v4：不能用 .fillEqually。各行都带 required 固定高度，列一旦被容器
        // 拉伸超过内容总高，fillEqually 的分布约束会与子行高度约束冲突，
        // 解算器会牺牲最后一行（底部功能行）的高度约束让它吞掉多余高度
        // （真机上被撑到约 3 倍行高）。改 .fill + 每行固定高度 + 布局总高
        // 显式定死（见各 builder 末尾），任何一行都不许吸收弹性空间。
        stack.distribution = .fill
        return stack
    }

    private static func key(_ title: String, _ action: KeyAction,
                            special: Bool = false,
                            handler: @escaping (KeyAction) -> Void) -> KeyButton {
        let button = KeyButton(title: title, action: action, isSpecial: special)
        button.addAction(UIAction { _ in handler(action) }, for: .touchUpInside)
        return button
    }

    private static func deleteKey(handler: @escaping (KeyAction) -> Void) -> RepeatDeleteButton {
        let button = RepeatDeleteButton(title: "⌫", action: .delete, isSpecial: true)
        button.onFire = { handler(.delete) }
        return button
    }

    /// 空格键（v13）：点按走 handler(.space)；长按拖动的字符增量走
    /// dragHandler。UIAction 里先问 consumeSuppressTap()——被光标
    /// 拖动消费过的那次点按不许再补一个空格。
    private static func spaceKey(handler: @escaping (KeyAction) -> Void,
                                 dragHandler: ((Int) -> Void)?) -> SpaceKeyButton {
        let button = SpaceKeyButton(title: "空格", action: .space)
        button.onCursorDrag = dragHandler
        button.addAction(UIAction { _ in
            if button.consumeSuppressTap() { return }
            handler(.space)
        }, for: .touchUpInside)
        return button
    }

    // MARK: - 九宫格 T9

    /// 左侧标点列宽度（v3：从与数字键四等分的约 93pt 收窄到 44pt）
    private static let t9SideColumnWidth: CGFloat = 44

    static func t9(handler: @escaping (KeyAction) -> Void,
                   spaceDragHandler: ((Int) -> Void)? = nil) -> UIStackView {
        // 左侧常用标点窄列 + 3x3 数字格
        func sideKey(_ title: String) -> KeyButton {
            let button = key(title, .punctuation(title), special: true, handler: handler)
            button.titleLabel?.font = .systemFont(ofSize: 14)
            return button
        }
        func digitKey(_ digit: String, _ letters: String) -> KeyButton {
            let button = KeyButton(title: digit, action: .input(digit))
            // 双层排版（仿系统九宫格）：数字大字号在上、字母小字号在下，层级分明
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineSpacing = 1
            let title = NSMutableAttributedString(
                string: digit,
                attributes: [.font: UIFont.systemFont(ofSize: 20, weight: .medium),
                             .foregroundColor: UIColor.label,
                             .paragraphStyle: paragraph])
            if !letters.isEmpty {
                title.append(NSAttributedString(
                    string: "\n" + letters,
                    attributes: [.font: UIFont.systemFont(ofSize: 8.5, weight: .semibold),
                                 .kern: 1.2,
                                 .foregroundColor: UIColor.label,
                                 .paragraphStyle: paragraph]))
            }
            button.setAttributedTitle(title, for: .normal)
            button.titleLabel?.numberOfLines = 2
            button.titleLabel?.textAlignment = .center
            button.titleLabel?.adjustsFontSizeToFitWidth = false
            button.addAction(UIAction { _ in handler(.input(digit)) }, for: .touchUpInside)
            return button
        }

        // 标点列独立成窄列（44pt），四键与数字格四行等高对齐（每行 44pt，行距 6）
        let sideColumn = UIStackView(arrangedSubviews: [
            sideKey("，"), sideKey("。"), sideKey("？"), sideKey("！")
        ])
        sideColumn.axis = .vertical
        sideColumn.spacing = 6
        sideColumn.distribution = .fillEqually
        sideColumn.widthAnchor.constraint(equalToConstant: t9SideColumnWidth).isActive = true

        // 数字格：3 列，省出的宽度全给数字键
        let grid = column([
            row([digitKey("1", ""), digitKey("2", "ABC"), digitKey("3", "DEF")]),
            row([digitKey("4", "GHI"), digitKey("5", "JKL"), digitKey("6", "MNO")]),
            row([digitKey("7", "PQRS"), digitKey("8", "TUV"), digitKey("9", "WXYZ")]),
            row([key("分词", .segment, special: true, handler: handler),
                 digitKey("0", ""),
                 deleteKey(handler: handler)])
        ])

        let main = UIStackView(arrangedSubviews: [sideColumn, grid])
        main.axis = .horizontal
        main.spacing = 6
        main.distribution = .fill
        main.heightAnchor.constraint(equalToConstant: 194).isActive = true  // 4*44 + 3*6

        let bottom = row([
            key("英", .toggleLanguage, special: true, handler: handler),
            key("26键", .showQwerty, special: true, handler: handler),
            spaceKey(handler: handler, dragHandler: spaceDragHandler),
            key("123", .showSymbols, special: true, handler: handler),
            key("↵", .enter, special: true, handler: handler)
        ], height: 44)

        // 布局总高定死：主区 194 + 间距 6 + 底部行 44 = 244
        let result = column([main, bottom])
        result.heightAnchor.constraint(equalToConstant: 244).isActive = true
        return result
    }

    // MARK: - QWERTY

    static func qwerty(english: Bool, shifted: Bool,
                       handler: @escaping (KeyAction) -> Void,
                       spaceDragHandler: ((Int) -> Void)? = nil) -> UIStackView {
        func letterRow(_ letters: String) -> UIStackView {
            let buttons = letters.map { ch -> KeyButton in
                let title = shifted ? String(ch).uppercased() : String(ch)
                return key(title, .input(title), handler: handler)
            }
            return row(buttons)
        }

        let row1 = letterRow("qwertyuiop")
        let row2 = letterRow("asdfghjkl")
        // 第三行：shift + zxcvbnm + 删除
        let row3Buttons: [UIButton] = [key("⇧", .shift, special: true, handler: handler)]
            + "zxcvbnm".map { ch -> KeyButton in
                let title = shifted ? String(ch).uppercased() : String(ch)
                return key(title, .input(title), handler: handler)
            }
            + [deleteKey(handler: handler)]
        let row3 = row(row3Buttons)

        let bottom = row([
            key(english ? "中" : "英", .toggleLanguage, special: true, handler: handler),
            key("9宫", .showT9, special: true, handler: handler),
            spaceKey(handler: handler, dragHandler: spaceDragHandler),
            key("123", .showSymbols, special: true, handler: handler),
            key("↵", .enter, special: true, handler: handler)
        ], height: 44)

        // 布局总高定死：4 行 x 44 + 3 间距 x 6 = 194
        let result = column([row1, row2, row3, bottom])
        result.heightAnchor.constraint(equalToConstant: 194).isActive = true
        return result
    }

    // MARK: - 符号页（123）

    static func symbols(backAction: KeyAction,
                        handler: @escaping (KeyAction) -> Void,
                        spaceDragHandler: ((Int) -> Void)? = nil) -> UIStackView {
        let digits = row(["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"].map { key($0, .input($0), handler: handler) })
        // v14：符号补全后单页放不下，中间区换成分组面板（中文 / 英文 /
        // 符号 三组切换 + 纵向滚动网格）。
        // v16：真机反馈 v14 面板太矮（网格只露约 1.5 行、第二行
        // 被切半），符号页单独加高——面板高 170（分段条 28 + 间隔 4
        // + 网格可视 138 = 3 x pitch 46，完整 3 行不切半，见
        // SymbolsPanelView），符号页总高 270；其余布局逐点不变。
        let panel = SymbolsPanelView(handler: handler)
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.heightAnchor.constraint(equalToConstant: 170).isActive = true
        let bottom = row([
            key("返回", backAction, special: true, handler: handler),
            spaceKey(handler: handler, dragHandler: spaceDragHandler),
            deleteKey(handler: handler),
            key("↵", .enter, special: true, handler: handler)
        ], height: 44)
        // 布局总高定死：数字 44 + 面板 170 + 底部 44 + 间距 2*6 = 270。
        // 面板是普通 UIView 不是 UIStackView，用不了 column() 的
        // [UIStackView] 签名，这里按 column() 同口径（.fill + 间距 6）
        // 手工组纵向 stack。
        let result = UIStackView(arrangedSubviews: [digits, panel, bottom])
        result.axis = .vertical
        result.spacing = 6
        result.distribution = .fill
        result.heightAnchor.constraint(equalToConstant: 270).isActive = true
        return result
    }
}

/// 符号分组面板（v14）：反馈标点不全，中英标点与常用符号补齐后
/// 共 101 个，旧版 2 行 x 10 格的固定排法放不下。改成分组——顶部
/// 分段切换（中文 / 英文 / 符号），下方是纵向滚动的等宽网格
/// （7 列，键高 40），与 v13 候选整屏展开的滚动网格同一手感。
/// v16 几何：面板总高 170 = 分段条 28 + 间隔 4 + 网格可视 138；
/// 网格 pitch = 键高 40 + 行距 6 = 46，可视 138 = 3 x 46 整除，
/// 静止时恰好完整 3 行、第四行从底边之外开始，不再切半行
/// （v14 时可视只有 60，露出 1 行整 + 半行）。
/// 选滚动不选分页的理由：符号是查用型内容，滚动网格一扫密度高；
/// 三组数量不同（29/33/39）分页不对齐、还要占键位放翻页键。
/// 点符号仍走 .input(symbol) 直输上屏、点完留在符号页——与旧版
/// 行为一致（VC 的 handleInput 在 .symbols 下直接 insertText）。
/// 当前组别存 static：VC 切布局会整页重建，实例状态会丢；
/// 会话内切走再回来组别不跳，进程重启回默认中文组。
final class SymbolsPanelView: UIView {

    /// 三组符号（组内顺序即展示顺序，高频在前）。
    /// 中文组：句读在前、引号括号居中、其他殿后；任务清单里的
    /// 全角引号 ＂ 与 “ ” 重复、『 』重复出现，均去重只列一次。
    /// 英文组：邮箱/网址高频（@ . : / _ -）按高频口径排到最前。
    static let groups: [(title: String, symbols: [String])] = [
        ("中文", ["，", "。", "、", "；", "：", "？", "！",
                  "“", "”", "‘", "’", "（", "）", "【", "】",
                  "《", "》", "〈", "〉", "「", "」", "『", "』",
                  "…", "—", "·", "～", "｜", "﹏"]),
        ("英文", [",", ".", "@", ":", "/", "_", "-",
                  "?", "!", ";", "'", "\"", "(", ")",
                  "[", "]", "{", "}", "–", "\\", "|",
                  "#", "$", "%", "^", "&", "*", "+",
                  "=", "<", ">", "~", "`"]),
        ("符号", ["¥", "€", "£", "©", "®", "™", "°",
                  "℃", "℉", "№", "§", "※", "★", "☆",
                  "✓", "✔", "✕", "→", "←", "↑", "↓",
                  "•", "◆", "●", "■", "▲", "♥", "♡",
                  "♪", "±", "×", "÷", "√", "∞", "≈",
                  "≠", "≤", "≥", "π"])
    ]

    private static var selectedGroupIndex = 0

    private let handler: (KeyAction) -> Void
    private var tabButtons: [UIButton] = []
    private let scrollView = UIScrollView()
    private let gridStack = UIStackView()

    init(handler: @escaping (KeyAction) -> Void) {
        self.handler = handler
        super.init(frame: .zero)
        buildTabs()
        buildScroll()
        selectGroup(Self.selectedGroupIndex, rebuild: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 顶部分段切换条：specialFace 底 + 圆角的仿分段控件，
    /// 选中段 keyFace 底 + .label 字 + 轻阴影，未选中透明底 + 次色字。
    private func buildTabs() {
        let bar = UIView()
        bar.backgroundColor = KeyPalette.specialFace
        bar.layer.cornerRadius = 8
        bar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 2
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        for (index, group) in Self.groups.enumerated() {
            let button = UIButton(type: .system)
            button.setTitle(group.title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 13, weight: .semibold)
            button.layer.cornerRadius = 6
            button.addAction(UIAction { [weak self] _ in
                self?.selectGroup(index, rebuild: true)
            }, for: .touchUpInside)
            tabButtons.append(button)
            stack.addArrangedSubview(button)
        }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -2)
        ])
    }

    private func buildScroll() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        // 防模糊（v6 同款教训）：关掉 iOS 26 滚动区四边软边缘效果，
        // 否则贴着滚动区边缘的符号行会被渐进模糊。
        if #available(iOS 26.0, *) {
            for effect in [scrollView.topEdgeEffect, scrollView.bottomEdgeEffect,
                           scrollView.leftEdgeEffect, scrollView.rightEdgeEffect] {
                effect.style = .hard
                effect.isHidden = true
            }
        }
        addSubview(scrollView)
        gridStack.axis = .vertical
        gridStack.spacing = 6
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(gridStack)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 32),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            gridStack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            gridStack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            gridStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            gridStack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            gridStack.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        ])
    }

    /// 切组：刷 tab 选中态 + 按组重建网格 + 滚动复位到顶。
    private func selectGroup(_ index: Int, rebuild: Bool) {
        Self.selectedGroupIndex = index
        for (i, button) in tabButtons.enumerated() {
            let selected = i == index
            button.backgroundColor = selected ? KeyPalette.keyFace : .clear
            button.setTitleColor(selected ? .label : .secondaryLabel, for: .normal)
            button.layer.shadowColor = UIColor.black.cgColor
            button.layer.shadowOffset = CGSize(width: 0, height: 1)
            button.layer.shadowOpacity = selected ? 0.2 : 0
            button.layer.shadowRadius = 0
        }
        guard rebuild else { return }
        for arranged in gridStack.arrangedSubviews {
            gridStack.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        let symbols = Self.groups[index].symbols
        let columns = 7
        var start = 0
        while start < symbols.count {
            let slice = symbols[start..<min(start + columns, symbols.count)]
            var cells: [UIView] = []
            for symbol in slice {
                let button = KeyButton(title: symbol, action: .input(symbol))
                button.addAction(UIAction { [weak self] _ in
                    self?.handler(.input(symbol))
                }, for: .touchUpInside)
                cells.append(button)
            }
            // 末行补透明占位，保持 fillEqually 下每格等宽对齐
            while cells.count < columns { cells.append(UIView()) }
            let rowStack = UIStackView(arrangedSubviews: cells)
            rowStack.axis = .horizontal
            rowStack.spacing = 6
            rowStack.distribution = .fillEqually
            rowStack.translatesAutoresizingMaskIntoConstraints = false
            rowStack.heightAnchor.constraint(equalToConstant: 40).isActive = true
            gridStack.addArrangedSubview(rowStack)
            start += columns
        }
        scrollView.setContentOffset(.zero, animated: false)
    }
}
