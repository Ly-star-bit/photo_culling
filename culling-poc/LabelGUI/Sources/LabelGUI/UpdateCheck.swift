import SwiftUI
import AppKit

// MARK: - 新版提示
//
// 以前 app 里没有任何新版提示：修了问题（比如导卡误说「可以格式化了」），装着旧版的人不会知道。
// - 联网只做一件事：请求 github.com/<仓库>/releases/latest，看它跳到哪个 tag（和 install.sh 同一个办法，不走 API、
//   不怕匿名限流）。请求里不带照片、文件名、版本号、系统信息，不存 cookie。
// - 默认不联网：第一次打开在窗口底下问一次；「帮助 › 自动检查新版」随时改，「帮助 › 检查更新…」手动查一次。
// - 只有开界面那条路会查：无头命令、--app-ui、--live-host、自检都不查；本地 / 分支打的包（版本号 0.x）和裸二进制（dev）
//   也不查 —— 它们比哪个正式版都「旧」，查了每次都提示。
// - 有新版只给一条提示和「去下载」（打开那一版的 Release 页），不自动下载、不自动替换。

enum UpdateCheck {
    static let latestURL = URL(string: "https://github.com/Ly-star-bit/photo_culling/releases/latest")!

    static let autoKey = "update.autoCheck"
    static let lastCheckKey = "update.lastCheck"
    static let skipKey = "update.skipVersion"

    /// 自动检查至少隔这么久（一天开好几次也只问一次）。
    static let interval: TimeInterval = 20 * 3600

    /// 窗口底下那一条。
    enum Banner: Equatable {
        case none
        /// 还没问过要不要自动检查。
        case ask
        case checking
        case available(String)
        /// 下面两种只有手动查才显示。
        case upToDate(String)
        case failed
    }

    // MARK: 判断（纯函数，--update-selftest 逐条测）

    /// 「https://github.com/…/releases/tag/v1.38.0」→「1.38.0」。别的写法（没有发版时跳回 /releases、预发布后缀）→ nil。
    static func version(fromRedirect url: URL) -> String? {
        let parts = url.pathComponents
        guard parts.count >= 2, parts[parts.count - 2] == "tag" else { return nil }
        let tag = parts[parts.count - 1]
        guard tag.hasPrefix("v") else { return nil }
        let number = String(tag.dropFirst())
        guard let parsed = WhatsNew.parse(number), parsed.count == 3 else { return nil }
        return number
    }

    /// 正式版（1.0 起）才查。
    static func isRelease(_ version: String) -> Bool {
        guard let v = WhatsNew.parse(version), let major = v.first else { return false }
        return major >= 1
    }

    static func shouldAutoCheck(consent: Bool?, lastCheck: Date?, now: Date, current: String) -> Bool {
        guard consent == true, isRelease(current) else { return false }
        guard let lastCheck else { return true }
        // 时钟往回拨过（上次检查在「将来」）也照查，不然要等到那个时间。
        let elapsed = now.timeIntervalSince(lastCheck)
        return elapsed >= interval || elapsed < 0
    }

    /// 查完显示什么。latest = nil 是没查到（断网、GitHub 打不开）。
    static func banner(latest: String?, current: String, skipped: String?, manual: Bool) -> Banner {
        guard let latest, let new = WhatsNew.parse(latest), let cur = WhatsNew.parse(current) else {
            return manual ? .failed : .none
        }
        guard WhatsNew.older(cur, than: new) else { return manual ? .upToDate(current) : .none }
        // 手动查的时候，说过不再提醒的那一版也照样告诉。
        if !manual, skipped == latest { return .none }
        return .available(latest)
    }

    static func releasePage(_ version: String) -> URL {
        URL(string: "https://github.com/Ly-star-bit/photo_culling/releases/tag/v\(version)")!
    }

    // MARK: 记账

    /// app 里写 UserDefaults.standard；自检用内存里的（建临时的 suite 会在 ~/Library/Preferences 留空 plist，见 WhatsNew.Ledger）。
    struct Store {
        let get: (String) -> Any?
        let set: (String, Any) -> Void

        static var standard: Store {
            Store(get: { UserDefaults.standard.object(forKey: $0) }, set: { UserDefaults.standard.set($1, forKey: $0) })
        }

        static func memory() -> Store {
            final class Box { var values: [String: Any] = [:] }
            let box = Box()
            return Store(get: { box.values[$0] }, set: { box.values[$0] = $1 })
        }
    }

    // MARK: 联网

    /// 不跟着跳转：要的就是那个 302 的 Location。
    private final class StopRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetchLatest(from url: URL = latestURL) async -> String? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.httpShouldSetCookies = false
        config.httpAdditionalHeaders = ["User-Agent": "PhotoCulling"]
        let session = URLSession(configuration: config, delegate: StopRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (300..<400).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              let target = URL(string: location, relativeTo: url)?.absoluteURL else { return nil }
        return version(fromRedirect: target)
    }
}

/// 界面上的状态。整个进程一份（菜单和窗口底下那条看的是同一个）。
@MainActor
final class UpdateCenter: ObservableObject {
    static let shared = UpdateCenter()

    @Published private(set) var banner = UpdateCheck.Banner.none
    /// 菜单上那个勾。nil = 还没问过（菜单里显示成没勾）。
    @Published private(set) var consent: Bool?

    private let store: UpdateCheck.Store
    private let current: String
    private let fetch: () async -> String?
    private var checkedOnLaunch = false

    init(store: UpdateCheck.Store = .standard, current: String = WhatsNew.appVersion,
         fetch: @escaping () async -> String? = { await UpdateCheck.fetchLatest() }) {
        self.store = store
        self.current = current
        self.fetch = fetch
        consent = store.get(UpdateCheck.autoKey) as? Bool
    }

    /// 开界面时调一次：没问过就问；同意过、离上次够久就静静查一下。
    func checkOnLaunch(now: Date = Date()) {
        guard !checkedOnLaunch else { return }
        checkedOnLaunch = true
        guard !AppRuntime.headless, ProcessInfo.processInfo.environment["LABELGUI_NO_GUI"] != "1" else { return }
        start(now: now)
    }

    /// checkOnLaunch 去掉「无头不查」那一层（自检直接调，fetch 换成假的）。
    func start(now: Date) {
        guard UpdateCheck.isRelease(current) else { return }
        guard let consent else {
            banner = .ask
            return
        }
        let last = store.get(UpdateCheck.lastCheckKey) as? Date
        guard UpdateCheck.shouldAutoCheck(consent: consent, lastCheck: last, now: now, current: current) else { return }
        Task { await check(manual: false, now: now) }
    }

    /// 回答第一次那个问题，或者在菜单里开关。
    func setAuto(_ on: Bool, now: Date = Date()) {
        consent = on
        store.set(UpdateCheck.autoKey, on)
        if banner == .ask { banner = .none }
        if on, UpdateCheck.isRelease(current) { Task { await check(manual: false, now: now) } }
    }

    func check(manual: Bool, now: Date = Date()) async {
        if manual {
            // 版本号不是正式版的包没法比。
            guard UpdateCheck.isRelease(current) else {
                banner = .failed
                return
            }
            banner = .checking
        }
        let latest = await fetch()
        // 查到了才记时间：断网的时候下次打开接着查。
        if latest != nil { store.set(UpdateCheck.lastCheckKey, now) }
        let result = UpdateCheck.banner(latest: latest, current: current,
                                        skipped: store.get(UpdateCheck.skipKey) as? String, manual: manual)
        // 静静查没查出东西：别把「问一次」那条盖掉。
        if manual || result != .none { banner = result }
    }

    func skip(_ version: String) {
        store.set(UpdateCheck.skipKey, version)
        banner = .none
    }

    func dismiss() { banner = .none }
}

// MARK: - 界面

/// 主窗口底下那一条。没有可说的时候什么都不画、不占地方。
struct UpdateBanner: View {
    @ObservedObject var center: UpdateCenter
    @Environment(\.openURL) private var openURL

    var body: some View {
        if center.banner != .none {
            HStack(spacing: 10) {
                content
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }

    @ViewBuilder private var content: some View {
        switch center.banner {
        case .none:
            EmptyView()
        case .ask:
            Image(systemName: "arrow.down.circle").foregroundStyle(AppPalette.secondary)
            Text("要不要每天查一次有没有新版？只向 GitHub 问最新版本号，不发任何照片或信息。")
            Spacer(minLength: 12)
            Button("不用") { center.setAuto(false) }
            Button("好，帮我查") { center.setAuto(true) }
        case .checking:
            ProgressView().controlSize(.small)
            Text("正在检查更新…")
            Spacer(minLength: 12)
        case .available(let version):
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(AppPalette.secondary)
            Text("有新版 \(version)（现在是 \(WhatsNew.appVersion)）。")
            Spacer(minLength: 12)
            Button("这一版不再提醒") { center.skip(version) }
            Button("以后再说") { center.dismiss() }
            Button("去下载") {
                guard !AppRuntime.headless else { return }
                openURL(UpdateCheck.releasePage(version))
                center.dismiss()
            }
        case .upToDate(let version):
            Image(systemName: "checkmark.circle").foregroundStyle(AppPalette.secondary)
            Text("现在的 \(version) 就是最新版。")
            Spacer(minLength: 12)
            Button("知道了") { center.dismiss() }
        case .failed:
            Image(systemName: "exclamationmark.triangle").foregroundStyle(AppPalette.secondary)
            Text(UpdateCheck.isRelease(WhatsNew.appVersion) ? "没查到：连不上 GitHub，过一会儿再试。"
                                                            : "这个包的版本号是 \(WhatsNew.appVersion)，不是正式版，没法比。")
            Spacer(minLength: 12)
            Button("知道了") { center.dismiss() }
        }
    }
}

/// 「帮助」菜单里的两项。
struct UpdateMenuItems: View {
    @ObservedObject var center: UpdateCenter

    var body: some View {
        Button("检查更新…") { Task { await center.check(manual: true) } }
        Toggle("自动检查新版", isOn: Binding(get: { center.consent == true }, set: { center.setAuto($0) }))
    }
}
