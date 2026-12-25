import SwiftUI

struct ContentView: View {
    /// store 和当前 tab 都在 AppModel 里（App 级，见 AppModel.swift）。
    @ObservedObject var model: AppModel
    // 五个 store 照旧各自观察：哪个一变 body 就重算，和以前一模一样（拼图预览每重渲一次也算一次）。
    @ObservedObject var store: LabelStore
    @ObservedObject var batchStore: BatchStore
    @ObservedObject var cardCenter: CardImportCenter
    /// 插卡的导入框后到、把「这一版新增」收起来了：收起以后再给导入框一次（被顶掉的 sheet 不会自己补弹）。
    @State private var requeueCardOffer = false
    @ObservedObject private var watermarkStore: WatermarkStore
    @ObservedObject private var collageStore: CollageStore

    init(model: AppModel) {
        self.model = model
        store = model.labels
        batchStore = model.batch
        cardCenter = model.cardCenter
        watermarkStore = model.watermark
        collageStore = model.collage
    }

    var body: some View {
        TabView(selection: $model.tab) {
            BatchView(store: batchStore, proofWatermark: { [watermarkStore] in watermarkStore.proofWatermark() })
                // 长任务的进度、跑完 / 出错写在页签上（优化分析 NU11）：在拼图页、水印页也看得见导卡、分析、导出到哪了。
                // ContentView 本来就观察 batchStore，进度一变这里跟着重算，不多一份订阅。
                .tabItem { Label(model.batchTabTitle, systemImage: "square.grid.3x3") }
                .tag(AppTab.batch)

            WatermarkView(store: watermarkStore, batchStore: batchStore)
                .tabItem { Label("水印", systemImage: "signature") }
                .tag(AppTab.watermark)

            CollageView(store: collageStore, batchStore: batchStore, watermarkStore: watermarkStore)
                .tabItem { Label("拼图", systemImage: "rectangle.3.offgrid") }
                .tag(AppTab.collage)

            labelingTab
                .tabItem { Label("标注校准", systemImage: "checklist") }
                .tag(AppTab.labeling)
        }
        // 有新版 / 问要不要自动检查（UpdateCheck.swift）：窗口最底下一条，没话说时不占地方。
        .safeAreaInset(edge: .bottom, spacing: 0) { UpdateBanner(center: UpdateCenter.shared) }
        // 批量页多选「拼图」：切到拼图页、带照片进托盘、直接排一版。
        .onChange(of: batchStore.collageRequest) { _, request in
            guard let ids = request, !ids.isEmpty else { return }
            batchStore.collageRequest = nil
            model.openCollage(batchIDs: ids)
        }
        // 批量页多选「进托盘」：切到拼图页、只进托盘（客户选中的做相册走这里）。
        .onChange(of: batchStore.collageTrayRequest) { _, request in
            guard let ids = request, !ids.isEmpty else { return }
            batchStore.collageTrayRequest = nil
            model.openCollageTray(batchIDs: ids)
        }
        // 水印页「拼图 (N) →」/「套到当前拼图」：原图 + 水印设置交给拼图页（水印在拼图里实时画）。
        .onChange(of: watermarkStore.collageRequest) { _, request in
            guard let request else { return }
            watermarkStore.collageRequest = nil
            model.openCollage(watermark: request)
        }
        // 插了相机存储卡：问要不要导入（导入的进度在批量页顶栏，点「导入」就切过去）。
        .sheet(item: $cardCenter.offer) { _ in
            CardImportSheet(center: cardCenter, store: batchStore) { model.tab = .batch }
                .themedSheet()
        }
        .onAppear { cardCenter.start() }
        // 「这一版新增」（升级后第一次打开弹一次、「帮助 › 这一版新增」随时再看）：「带我去」先关弹框再去。
        .sheet(isPresented: $model.whatsNewShown) {
            WhatsNewSheet(notes: WhatsNew.notes, onGo: { destination in
                model.whatsNewShown = false
                // 等弹框收起再切页签、描边（不然描边亮在弹框底下）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { model.go(destination) }
            }, onClose: { model.whatsNewShown = false })
            .themedSheet()
            .onAppear { WhatsNew.recordShown() }
        }
        // 插卡的导入框后到（第一次读可移除宗卷要等系统授权）：先收起「这一版新增」让导入框出来 —— 同一个视图上两个 sheet
        // 只能出一个。版本号是弹框出现时记的，收起的这次已经算看过了；要再看在「帮助 › 这一版新增」。
        .onChange(of: cardCenter.offer != nil) { _, hasOffer in
            guard hasOffer, model.whatsNewShown else { return }
            requeueCardOffer = true
            model.whatsNewShown = false
        }
        .onChange(of: model.whatsNewShown) { _, shown in
            guard !shown, requeueCardOffer else { return }
            requeueCardOffer = false
            guard let offer = cardCenter.offer else { return }
            cardCenter.offer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                if cardCenter.offer == nil { cardCenter.offer = offer }
            }
        }
        // 标题栏副标题：AI 连着 / 正在操作 / 刚做了什么（§9.6a，四个 tab 都在）。不连 AI 时是空的，和以前一样。
        .modifier(LiveIndicatorSubtitle(indicator: model.indicator))
        // 全 app 一套点缀色和卡片样式（AppTheme.swift）。挂在修饰链最后：以前挂在 TabView 上，上面两个 .sheet 在它外层，
        // 「这一版新增」「存储卡导入」两个弹框拿不到主题（优化分析 2026-11-10 R4）。
        .appTheme()
    }

    private var labelingTab: some View {
        NavigationSplitView {
            SidebarView(store: store)
        } detail: {
            if let error = store.loadError {
                Text(error).foregroundStyle(AppPalette.reject).padding()
            } else if let photo = store.currentPhoto {
                DetailView(store: store, photo: photo)
                    .id(photo.id)
            } else {
                Text("没有照片，先在批量处理页跑一次分析")
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("已标注 \(store.labeledCount) / \(store.photos.count)")
            }
        }
        .navigationTitle("选片工具")
    }
}
