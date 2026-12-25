import SwiftUI
import AppKit

// MARK: - 批量页 / 连拍挑选离屏快照（不开 GUI：禁止激活、窗口从不显示）

/// LabelGUI --batch-ui <photo_dir> <out.png> [--size 1440x900] [--light]
/// LabelGUI --compare-ui <photo_dir> <out.png> [--take N | --select a,b] [--keys "2,cmd:<id>,..."] [--zoom [--person N]] [--size 1440x900] [--light]
/// LabelGUI --batch-ui <photo_dir> <out.png> --timeline-only [--hover N] [--pending]   （只画时间轴 + 悬停卡片）
/// LabelGUI --batch-ui <photo_dir> <out.png> [--client-only] [--client-import-ui <回复.txt>]   （只看客户选中 / 导入客户选择对话框）
/// LabelGUI --batch-ui <photo_dir> <out.png> [--verdict 精选|可用|废片]   （先开判决筛选）
/// LabelGUI --batch-ui <photo_dir> <out.png> --delivery-ui jpeg|highlights|watermark [--delivery-json '{"size":"long:3000"}']
///     （导出 JPG / 精华 Top N / 水印页的导出设置那一段）
/// LabelGUI --batch-ui <photo_dir> <out.png> --body-clock-ui   （状态栏「N 台机身」点开的按机身对时面板）
/// LabelGUI --batch-ui <photo_dir> <out.png> --shortcuts-ui [--shortcuts-page 批量处理|水印|拼图|暗房]
///     （快捷键一览：键盘按钮、? 键、「帮助 › 快捷键一览」弹的那张表，翻到这一页；不给 = 批量处理）
///     --card-banners：批量页底下那几条存储卡横幅（后台导视频的进度、导完可以格式化 / 推出存储卡）
/// 都可以加 --events "move:x,y;click:x,y;dblclick:x,y;rclick:x,y;scroll:x,y,dy;wait:0.2"：截图前在这个离屏窗口上发假鼠标
///     （坐标 = 截图上的点，左上原点）。能送到的：悬停（onHover）、单击 / 双击（Button、TapGesture、AppKit 控件）、滚动区；
///     rclick 只打印这里的右键菜单有哪几项、不弹。送不到的：拖放、捏合、靠事件监听接鼠标的地方（拼图画布的 ⌘滚轮、右键）、
///     会弹真窗口的按钮。细节和每次实测的结果见 SnapshotEvents.swift、`--events-selftest`。
/// 都可以加 --ax-dump：截图前打印辅助功能树（输入框、滑杆这类 AppKit 控件带着值），按文字断言。
/// LabelGUI --batch-ui <photo_dir> <out.png> --review-ui|--inspector-ui [--id X] [--press "z,p,→,←,1,2,3,0,esc"]
///     （审片 / 看单张，停在 X；--press 按这几个键 —— 和真按键调同一个函数 —— 每按一下等原图、对焦遮罩解完，打印一行
///     哪张、放大开没开、原图多大、对焦高亮。截图是按完以后的样子）
/// LabelGUI --batch-ui <photo_dir> <out.png> --perf grid [--copies 15] [--size 2560x1440 -batch.thumbSize 90]
///     （截完图接着在网格里按 → ← 和数字键，打印每一下哪些视图 body 重算了几次、主线程 CPU、进程指令数：BatchPerf；
///     带改判动画的两行（数字键、直接改判 带动画）头一个数是估计 = 首圈 + 每帧 × 24 帧，见 BatchPerf.measure；
///     --copies N 先把这一场复制成 N 倍的照片。--perf 换成 set = 只量直接改判 240 下（拿 sample 用）、thresh = 右栏锐度 /
///     曝光滑杆各拖 12 格、sel = 选着 3 张时按方向键）
///
/// 和 --collage-ui 同一套：用 app 里一模一样的视图在一个从不显示的无边框窗口里布局、
/// 渲染成 PNG。界面不能开，排布有没有挤、时间轴会不会压到别的区域，只能这样看。
/// 视图偏好（@AppStorage）用命令行参数域传，比如 `-batch.gridMode 按分组` —— 参数域只活在
/// 这个进程里，不会写进任何人的设置。不传就是代码里的默认（按判决、缩略图 140）：无头时视图设置是一份临时的
/// （AppRuntime.viewDefaults），读不到设置域里以前存的，--events 拨控件也只写那份临时的。
/// 离屏快照里假装鼠标停在这张上（离屏窗口收不到鼠标，悬停才出现的按钮只能这样看）。界面运行时永远是 nil。
enum SnapshotPreview {
    @MainActor static var hoverID: String?
    /// --batch-ui --press：每按一下键以后网格的焦点在哪张（界面运行时没人读）。
    @MainActor static var gridFocus: String?
    /// 拼图检视器「印样 › 逐帧」一开始就展开（--collage-ui --contact-frames）。界面运行时永远是 false。
    @MainActor static var contactFramesOpen = false
    /// 拼图顶栏「导出 ▾」的内容画在顶栏下面、不弹真的弹出框（--collage-ui：离屏截不到弹出框的窗口）。
    /// 界面运行时永远是 false。
    @MainActor static var inlineExport = false
    /// --review-ui / --inspector-ui --press：审片 / 看单张现在的样子（哪张、放大开没开、原图是哪张的、对焦高亮），
    /// busy = 原图或遮罩还在解，--press 等它算完再打印。只有无头时才设，界面运行时永远是 nil。
    @MainActor static var viewer: (() -> (busy: Bool, text: String))?
}

/// 离屏快照的辅助功能树（--ax-dump）：AppKit 那几样控件（滑杆、分段、输入框、菜单按钮）带着值和能不能点，
/// 能按文字断言（滑杆的值是在滑杆范围里的比例：0 = 最左、1 = 最右）。SwiftUI 自己画的开关、文字不在树里。
/// 走老的按属性名取值（AXRole、AXChildren…）：新的协议方法在没接辅助功能客户端时，SwiftUI 的宿主视图
/// 不给子节点；按名字动态调，不引用已废弃的声明。
enum SnapshotAX {
    @MainActor
    static func dump(_ root: NSView) {
        let selector = NSSelectorFromString("accessibilityAttributeValue:")
        func get(_ node: NSObject, _ attribute: String) -> Any? {
            guard node.responds(to: selector) else { return nil }
            return node.perform(selector, with: attribute)?.takeUnretainedValue()
        }
        func walk(_ node: NSObject, depth: Int) {
            guard depth < 60 else { return }
            let role = get(node, "AXRole").map { "\($0)" } ?? "?"
            let name = [get(node, "AXDescription"), get(node, "AXTitle")]
                .compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: "|")
            var line = String(repeating: " ", count: depth) + role
            if !name.isEmpty { line += " 「\(name)」" }
            if let v = get(node, "AXValue") as? NSNumber {
                line += String(format: " 值=%.4f", v.doubleValue)
            } else if let v = get(node, "AXValue") as? String {
                line += " 值=「\(v)」"
            }
            if (get(node, "AXEnabled") as? NSNumber)?.boolValue == false { line += " 灰" }
            print("AX " + line)
            for child in (get(node, "AXChildren") as? [Any]) ?? [] {
                if let child = child as? NSObject { walk(child, depth: depth + 1) }
            }
        }
        walk(root, depth: 0)
    }
}

/// 快照工具给单画的根视图垫底：主题的这个颜色在 body 里读（换主题跟着重画）。界面里不用它，界面的底各自在 body 里读 AppPalette。
private struct ThemedFill: View {
    let key: KeyPath<ThemeColors, Color>
    init(_ key: KeyPath<ThemeColors, Color>) { self.key = key }
    var body: some View { ThemeCenter.shared.colors[keyPath: key] }
}

enum BatchUISnapshot {
    @MainActor
    static func run(flagIndex: Int, compare: Bool) -> Never {
        let args = CommandLine.arguments
        let flag = compare ? "--compare-ui" : "--batch-ui"
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), args.count > i + 1 else { return nil }
            return args[i + 1]
        }
        guard args.count > flagIndex + 2 else {
            print("用法: \(flag) <photo_dir> <out.png>")
            exit(1)
        }
        // switchSession 会写 sessions.json、清掉索引外的场次目录：只在临时数据目录里跑。
        CollageCLI.requireIsolatedDataDir(flag)
        NSApplication.shared.setActivationPolicy(.prohibited)
        let dir = URL(fileURLWithPath: args[flagIndex + 1])
        let out = URL(fileURLWithPath: args[flagIndex + 2])
        let store = BatchStore(dataDir: appDataDir, pythonRoot: appConfig.resolvedPythonRoot(dataDir: appDataDir))
        store.switchSession(to: dir)
        if let gap = option("--gap").flatMap(Double.init) { store.takeGapSec = gap }
        // --copies N：量刷新要几百张，先把这一场复制成 N 倍（BatchPerf.expand，改的是临时数据目录里的场次文件）。
        if let copies = option("--copies").flatMap(Int.init) { BatchPerf.expand(store, copies: copies) }
        // --chapter N：先开「只看这一章」（章节号从 1 数，和界面上一样）。
        if let n = option("--chapter").flatMap(Int.init) { store.chapterFilter = n - 1 }
        // --client-only：先开「只看客户选中」（客户选中先用 --client-import --apply 导进同一个数据目录）。
        if args.contains("--client-only") { store.clientPickFilter = true }
        // --verdict 精选|可用|废片：先开判决筛选（看筛选结果是 0 张时的空状态）。
        if let verdict = option("--verdict").flatMap(Verdict.init(rawValue:)) { store.verdictFilter = verdict }
        // 存储卡导入的两条横幅：--import-notice "文字" 假装有导入提醒；--finished-import 假装导完一批还没打开
        // （同时假装有任务在跑，不然 BatchView 一出来就把它打开了）。
        if let notice = option("--import-notice") { store.importNotice = notice }
        // --card-banners：后台导视频那条进度、导完三种样子（可以格式化 / 格式化前看一眼 / 推不出来）。
        if args.contains("--card-banners") {
            let card = URL(fileURLWithPath: "/Volumes/EOS_DIGITAL")
            store.videoLane.showForSnapshot(.init(
                card: "EOS_DIGITAL", source: card,
                text: CardImporter.progressLine("", files: 3, of: 8, bytes: 21 << 30, of: 64 << 30, elapsed: 80)
                    .trimmingCharacters(in: .whitespaces), fraction: 0.33))
            store.cardsDone = [
                .init(card: "A7M4", source: card, text: "存储卡「A7M4」：312 张、8 个视频导进来了，都从盘上重读核对过。可以格式化了", safe: true),
                .init(card: "Z8", source: card, text: "存储卡「Z8」：96 张导进来了，另备份了 192 个文件，都从盘上重读核对过。格式化之前看一眼：" +
                    "4 个视频没导（「视频也导入」关着）；2 个其他文件没导入（如 DSC_0001.WAV）", safe: false),
                .init(card: "R5", source: card, text: "存储卡「R5」：3 个视频导到了 图片 › 20261223 › 视频，都从盘上重读核对过。可以格式化了", safe: true,
                      eject: .failed("可能有别的程序正在用它")),
            ]
        }
        if args.contains("--finished-import") {
            store.finishedImport = CardImporter.FinishedImport(folder: dir, analyze: true, shots: 128)
            store.isRunning = true
            store.progressText = "导出 JPG 12/40"
        }

        func spin(_ seconds: Double) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
        }

        let sizeParts = (option("--size") ?? "1440x900").split(separator: "x").compactMap { Double($0) }
        let size = NSSize(width: sizeParts.first ?? 1440, height: sizeParts.count > 1 ? sizeParts[1] : 900)
        let light = args.contains("--light")

        let viewport = GridViewport()
        SnapshotPreview.hoverID = option("--hover-tile")
        let root: AnyView
        // --review-ui / --inspector-ui：审片模式 / 检视器，停在 --id 那张（默认第一张）。
        let sections: [Verdict] = [.pick, .usable, .reject]
        var order: [String] = []
        for v in sections { order += store.items.filter { $0.verdict == v }.map(\.id) }
        let startID = option("--id") ?? order.first ?? ""
        // 单画的根视图垫的底一律用 ThemedFill（颜色在它自己的 body 里读）：以前写 `.background(AppPalette.x)`，颜色在这里、建根视图
        // 那一刻就取成了定值，LABELGUI_THEME_THEN 换完主题底还是上一套，换主题比对必报 DIFF（优化分析 2026-11-18 CR-02 / TA-11）。
        if args.contains("--theme-ui") {
            // 状态栏主题按钮点开的那六张小样（popover 在离屏窗口里画不出来，单独当根视图画）。
            root = AnyView(ThemePicker().fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity).background(ThemedFill(\.canvas)))
        } else if args.contains("--shortcuts-ui") {
            let name = option("--shortcuts-page") ?? ShortcutsPage.batch.rawValue
            guard let page = ShortcutsPage(rawValue: name) else {
                print("--shortcuts-page 只认 \(ShortcutsPage.allCases.map(\.rawValue).joined(separator: "|"))：\(name)")
                exit(2)
            }
            // 底是 ShortcutsPanel 自己垫的（和真窗口、弹出框同一个），这里不另垫。
            root = AnyView(ShortcutsPanel(page: page))
        } else if let kind = option("--delivery-ui") {
            // 导出设置是 sheet 里的那一段：底和真 sheet 一样（themedSheet，TA-04；以前垫的是 card，看着像跟了主题）。
            root = AnyView(deliveryPreview(kind, store: store, json: option("--delivery-json") ?? "")
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .themedSheet())
        } else if let path = option("--client-import-ui") {
            // 导入客户选择对话框（sheet 在离屏窗口里画不出来，单独当根视图画），框里预先放好这段回复。
            let text = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(ClientReply.decode) ?? ""
            root = AnyView(ClientImportSheet(store: store, isPresented: .constant(true), text: text)
                .themedSheet())
        } else if args.contains("--body-clock-ui") {
            // 按机身对时面板（sheet 在离屏窗口里画不出来，单独当根视图画）。
            root = AnyView(BodyClockSheet(store: store, isPresented: .constant(true))
                .themedSheet())
        } else if args.contains("--review-ui") {
            // 焦点、审片开关是活的（不是 .constant）：--press 的 → / Esc 要真的翻页、退出。
            let skippable = order.contains { store.item(withID: $0).map { $0.verdict != .reject } ?? false }
            root = AnyView(ReviewSnapshotHost(store: store, order: order, skippable: skippable, startID: startID))
        } else if args.contains("--inspector-ui") {
            root = AnyView(InspectorSnapshotHost(store: store, order: order, startID: startID).themedSheet())
        } else if args.contains("--timeline-only") {
            // 只画时间轴 + 悬停卡片（--hover N = 第 N 段），下面垫一块网格色看卡片压在网格上的样子。
            let hover = option("--hover").flatMap(Int.init)
            root = AnyView(VStack(spacing: 0) {
                ChapterTimeline(segments: store.chapterSegments, viewport: GridViewport(),
                                showPending: args.contains("--pending"), minKeepers: store.minKeepersPerChapter,
                                filtered: store.activeChapterFilter, previewHover: hover) { _ in true }
                    .padding(.horizontal, 14).padding(.top, 8)
                    .zIndex(1)
                ThemedFill(\.canvas)
            }.background(ThemedFill(\.canvas)))
            for (i, seg) in store.chapterSegments.enumerated() {
                print("段 \(i): 章节 \(seg.chapter) · \(seg.count) 张 · \(seg.timeRange) · 待处理 \(seg.pendingTakes)\(seg.undated ? " · 无时间" : "")")
            }
        } else if compare {
            let request: PickRequest
            if let list = option("--select") {
                guard let r = PickRequest.forSelection(list.split(separator: ",").map(String.init), store: store) else {
                    print("--select 至少要 2 张")
                    exit(1)
                }
                request = r
            } else if let take = option("--take").flatMap(Int.init) {
                request = .take(take)
            } else if let first = store.pendingTakes.first {
                request = .take(first)
            } else {
                print("没有待处理的场")
                exit(1)
            }
            let session = PickSession(store: store, request: request, sortByScore: false)
            SnapshotPreview.hoverID = option("--hover-tile")
            for raw in (option("--keys") ?? "").split(separator: ",") {
                let key = raw.trimmingCharacters(in: .whitespaces)
                if !key.isEmpty { session.handle(key) }
            }
            print(session.describe())
            root = AnyView(PickView(store: store, session: session, zoom: args.contains("--zoom"),
                                    person: option("--person").flatMap(Int.init), onExit: { _ in }))
        } else {
            root = AnyView(BatchView(store: store, viewport: viewport))
        }
        let view = root
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor))
        // 不带 --light 时深 / 浅跟着主题（LABELGUI_THEME），appTheme() 自己设。
        let host = NSHostingView(rootView: light ? AnyView(view.appTheme().environment(\.colorScheme, .light)) : AnyView(view.appTheme()))
        host.frame = NSRect(origin: .zero, size: size)
        // --events：假鼠标（SnapshotEvents.swift）。写错了在这里就退出（退出码 2）；带了它窗口换成永远不上屏的那种。
        let eventSteps = SnapshotEvents.fromCommandLine(args)
        let window = SnapshotEvents.snapshotWindow(contentRect: host.frame, events: eventSteps != nil)
        window.appearance = light ? NSAppearance(named: .aqua) : ThemeCenter.shared.appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        // 缩略图 / 大图都是后台解的，等它们回来。
        spin(Double(option("--wait") ?? "3") ?? 3)
        host.layoutSubtreeIfNeeded()
        spin(1)
        if ThemeCenter.switchForSnapshot(window: window) { host.layoutSubtreeIfNeeded(); spin(3); host.displayIfNeeded(); spin(0.5) }
        // --show <id>：和 AI 的「给我看这张」同一条路（store.viewRequest）—— 焦点落到这张、网格滚过去。验证滚动定位找得到
        // 还没铺出来的行。--press "↓,↓,→"：接着在网格里按这几个键（和 --perf grid 同一个入口），打印每按一下焦点在哪。
        if let show = option("--show") {
            store.viewRequest = BatchStore.ViewRequest(token: UUID(), session: store.sessionDir.lastPathComponent,
                                                       ids: [show], select: false)
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); spin(0.4) }
            print("--show \(show)：焦点 \(store.viewApplied?.focus ?? "无")")
        }
        // --events "move:x,y;click:x,y;dblclick:x,y;rclick:x,y;scroll:x,y,dy;wait:0.2"：在这个离屏窗口上发假鼠标事件，
        // 每个事件打印一行它落在哪个视图上，发完照常截图（在 --press 之前：点一下格子再按键，--press 打印的焦点就是点完以后的）。
        if let eventSteps {
            let mouse = SnapshotEvents.Mouse(window: window, host: host)
            for step in eventSteps { print(mouse.run(step).line) }
            mouse.pump(0.4)
        }
        if let press = option("--press") {
            for key in press.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) where !key.isEmpty {
                BatchPerf.keys.send(key)
                for _ in 0..<2 { host.layoutSubtreeIfNeeded(); spin(0.25) }
                if let viewer = SnapshotPreview.viewer {
                    // 审片 / 看单张：原图（40 MP 约 1 秒）、对焦遮罩是后台解的，等它们回来再打印（最多 6 秒）。
                    let deadline = Date().addingTimeInterval(6)
                    while viewer().busy, Date() < deadline { host.layoutSubtreeIfNeeded(); spin(0.1) }
                    host.layoutSubtreeIfNeeded()
                    print("--press \(key)：\(viewer().text)")
                } else {
                    print("--press \(key)：焦点 \(SnapshotPreview.gridFocus ?? "无")")
                }
            }
            spin(1)
        }
        // --scroll-test：把网格（最高的那个 NSScrollView）滚到几个位置，打印时间轴认为「看得见」的章节 ——
        // 验证 Lazy 网格把滚出去的格子注销了（onDisappear），白线不会只增不减。
        if args.contains("--scroll-test") {
            func scrollViews(_ v: NSView) -> [NSScrollView] {
                (v as? NSScrollView).map { [$0] } ?? [] + v.subviews.flatMap(scrollViews)
            }
            let grids = scrollViews(host).filter { ($0.documentView?.frame.height ?? 0) > $0.bounds.height }
            guard let grid = grids.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }),
                  let doc = grid.documentView else {
                print("没找到可滚的网格")
                exit(1)
            }
            let maxY = max(0, doc.frame.height - grid.contentView.bounds.height)
            print("网格内容高 \(Int(doc.frame.height))pt，可视 \(Int(grid.contentView.bounds.height))pt")
            for fraction in [0.0, 0.25, 0.5, 0.75, 1.0, 0.0] {
                let y = doc.isFlipped ? maxY * fraction : maxY * (1 - fraction)
                grid.contentView.scroll(to: NSPoint(x: 0, y: y))
                grid.reflectScrolledClipView(grid.contentView)
                for _ in 0..<4 { host.layoutSubtreeIfNeeded(); spin(0.3) }
                let chapters = viewport.chapters.sorted().map { $0 == BatchStore.ChapterSegment.undatedID ? "无时间" : "\($0 + 1)" }
                print(String(format: "滚到 %3.0f%%：看得见的章节 ", fraction * 100) + chapters.joined(separator: ","))
            }
        }
        if args.contains("--ax-dump") { SnapshotAX.dump(host) }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            print("快照失败")
            exit(1)
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { exit(1) }
        do {
            try data.write(to: out)
        } catch {
            print("写不出 \(out.path)")
            exit(1)
        }
        print("界面快照 \(Int(size.width))x\(Int(size.height)) · \(store.items.count) 张 · 章节 \(store.chapterSegments.count) · \(out.path)")
        // 截完图再量：按键会改焦点、改判决（数据目录本来就是临时的那份），截图照旧是没按之前的样子。
        if let scenario = option("--perf") {
            // 量的是用户按下去那一下：无头时默认开着的「局部重算完再整场对一遍账」会把整场重算算进来。
            BatchStore.verifyOverrideFastPath = false
            BatchPerf.run(scenario, store: store, viewport: viewport, spin: spin)
        }
        exit(0)
    }

    /// 导出 JPG / 精华 Top N / 水印页导出设置那一段（--delivery-ui），按各自的默认、盖上 --delivery-json。
    @MainActor
    private static func deliveryPreview(_ kind: String, store: BatchStore, json: String) -> DeliveryOptionsPreview {
        switch kind {
        case "highlights":
            let options = DeliveryOptions.load(json, defaults: .highlights(legacyMaxPixel: 2048))
            let ids = store.topPicks(20).ids
            return DeliveryOptionsPreview(options: options,
                                          preview: store.jpegNamePreview(options, includeUsable: true, ids: ids, ranked: true),
                                          tokensHint: DeliveryNaming.rankTokenHint)
        case "watermark":
            let options = DeliveryOptions.load(json, defaults: DeliveryOptions())
            return DeliveryOptionsPreview(options: options, preview: "DSCF7207_wm.jpg", showsColor: false, width: 310)
        default:
            let options = DeliveryOptions.load(json, defaults: .jpegExport(legacyMaxPixel: 0, legacyQuality: 90))
            // 面板上面那行「范围」（UX-03）：离屏没有选中、不开筛选，停在「精选 + 可用」。
            let counts = store.verdictCounts
            let scopes = JPEGScopeChoice.choices(picks: counts.pick, usable: counts.usable, selected: 0,
                                                 client: store.clientPickCount, filter: nil)
            // 下面「预设」一节和按钮（GP-09）：数据目录里存的导出预设（delivery/jpeg_presets.json）。
            let presets = JPEGPresetStore(dataDir: appDataDir)
            return DeliveryOptionsPreview(options: options,
                                          preview: store.jpegNamePreview(options, includeUsable: true), scopes: scopes,
                                          presets: presets,
                                          previousNote: store.jpegPreviousNote(options: options, sets: presets.checkedSets,
                                                                               includeUsable: true, overwrite: false))
        }
    }
}

/// --review-ui：审片外面包一层，焦点和审片开关是活的 @State（ReviewView 拿的是绑定，给 .constant 的话 → / Esc 都是空按）。
private struct ReviewSnapshotHost: View {
    let store: BatchStore
    let order: [String]
    let skippable: Bool
    @State private var focusedID: String?
    @State private var reviewMode = true

    init(store: BatchStore, order: [String], skippable: Bool, startID: String) {
        self.store = store
        self.order = order
        self.skippable = skippable
        _focusedID = State(initialValue: startID.isEmpty ? nil : startID)
    }

    var body: some View {
        if reviewMode {
            ReviewView(store: store, orderIDs: order, rejectsSkippable: skippable,
                       focusedID: $focusedID, reviewMode: $reviewMode)
        } else {
            Text("已退出审片").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// --inspector-ui：看单张外面包一层，关闭（Esc）是真的关掉。
private struct InspectorSnapshotHost: View {
    let store: BatchStore
    let order: [String]
    let startID: String
    @State private var inspectedID: String?

    init(store: BatchStore, order: [String], startID: String) {
        self.store = store
        self.order = order
        self.startID = startID
        _inspectedID = State(initialValue: startID)
    }

    var body: some View {
        Group {
            if inspectedID != nil {
                PhotoInspector(store: store, inspectedID: $inspectedID, gridOrder: order,
                               initialID: startID, onPickTake: { _ in })
            } else {
                Text("看单张已关闭").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: inspectedID) {
            if inspectedID == nil { SnapshotPreview.viewer = { (false, "看单张已关闭") } }
        }
    }
}
