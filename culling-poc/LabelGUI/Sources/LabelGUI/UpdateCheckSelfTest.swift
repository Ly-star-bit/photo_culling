import Foundation

// MARK: - 新版提示自检（--update-selftest）：判断、记账、要不要显示。不联网（fetch 换成假的）。

enum UpdateCheckSelfTest {
    /// --update-probe：真的联网问一次。
    @MainActor
    static func probe() -> Never {
        var done = false
        var latest: String?
        Task {
            latest = await UpdateCheck.fetchLatest()
            done = true
        }
        while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        print(latest.map { "最新版 " + $0 } ?? "没查到")
        exit(latest == nil ? 1 : 0)
    }

    @MainActor
    static func run() -> Never {
        var failed = 0
        func check(_ ok: Bool, _ name: String) {
            print((ok ? "PASS " : "FAIL ") + "新版提示：" + name)
            if !ok { failed += 1 }
        }
        func url(_ s: String) -> URL { URL(string: s)! }
        let base = "https://github.com/Ly-star-bit/photo_culling/releases"

        check(UpdateCheck.version(fromRedirect: url(base + "/tag/v1.38.0")) == "1.38.0", "跳到 tag 页认出版本号")
        check(UpdateCheck.version(fromRedirect: url(base)) == nil, "没发过版（跳回 releases）不认")
        check(UpdateCheck.version(fromRedirect: url(base + "/tag/v1.38.0-beta")) == nil, "带后缀的不认")
        check(UpdateCheck.version(fromRedirect: url(base + "/tag/nightly")) == nil, "不是 vX.Y.Z 的不认")

        check(!UpdateCheck.isRelease("0.1") && !UpdateCheck.isRelease("dev"), "本地包、裸二进制不算正式版")
        check(UpdateCheck.isRelease("1.38.0"), "1.38.0 算正式版")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func auto(_ consent: Bool?, _ ago: TimeInterval?, _ current: String = "1.38.0") -> Bool {
            UpdateCheck.shouldAutoCheck(consent: consent, lastCheck: ago.map { now.addingTimeInterval(-$0) }, now: now,
                                        current: current)
        }
        check(!auto(nil, nil) && !auto(false, nil), "没同意不查")
        check(auto(true, nil) && auto(true, 21 * 3600), "同意了、从没查过或隔够了就查")
        check(!auto(true, 3600), "一小时前查过不再查")
        check(auto(true, -3600), "时钟拨回去过照样查")
        check(!auto(true, nil, "0.1"), "本地包同意了也不查")

        func banner(_ latest: String?, _ skipped: String? = nil, manual: Bool = false) -> UpdateCheck.Banner {
            UpdateCheck.banner(latest: latest, current: "1.38.0", skipped: skipped, manual: manual)
        }
        check(banner("1.38.1") == .available("1.38.1"), "有更新的版本就提示")
        check(banner("1.100.0") == .available("1.100.0"), "按数字比，不按字符串")
        check(banner("1.38.0") == .none && banner("1.37.1") == .none, "一样或更旧不出声")
        check(banner("1.38.0", manual: true) == .upToDate("1.38.0"), "手动查：说已是最新")
        check(banner(nil) == .none && banner(nil, manual: true) == .failed, "没查到：静静查不出声，手动查照实说")
        check(banner("1.39.0", "1.39.0") == .none, "说过不再提醒的版本不提示")
        check(banner("1.39.0", "1.39.0", manual: true) == .available("1.39.0"), "手动查照样告诉")
        check(banner("1.39.1", "1.39.0") == .available("1.39.1"), "再出更新的版本照样提示")

        // 记账：内存里的。
        let store = UpdateCheck.Store.memory()
        var latest: String? = "1.39.0"
        var calls = 0
        func center(_ current: String = "1.38.0") -> UpdateCenter {
            UpdateCenter(store: store, current: current) {
                calls += 1
                return latest
            }
        }
        /// 让 center 里起的 Task 跑完。
        func settle() {
            for _ in 0..<20 { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }

        let first = center()
        first.start(now: now)
        settle()
        check(first.banner == .ask && calls == 0, "第一次打开先问，问之前不联网")
        first.setAuto(false, now: now)
        settle()
        check(first.banner == .none && calls == 0 && store.get(UpdateCheck.autoKey) as? Bool == false,
              "答「不用」：记下、不联网")
        let refused = center()
        refused.start(now: now)
        settle()
        check(refused.banner == .none && calls == 0, "下次打开不再问、不联网")
        refused.setAuto(true, now: now)
        settle()
        check(calls == 1 && refused.banner == .available("1.39.0"), "菜单里打开就查一次")
        let again = center()
        again.start(now: now.addingTimeInterval(60))
        settle()
        check(calls == 1 && again.banner == .none, "刚查过，重开不再查")
        again.start(now: now.addingTimeInterval(24 * 3600))
        settle()
        check(calls == 2 && again.banner == .available("1.39.0"), "隔一天再查")
        again.skip("1.39.0")
        let skipped = center()
        skipped.start(now: now.addingTimeInterval(48 * 3600))
        settle()
        check(calls == 3 && skipped.banner == .none, "不再提醒的版本，之后静静查也不提示")

        latest = nil
        let stamp = store.get(UpdateCheck.lastCheckKey) as? Date
        let offline = center()
        offline.start(now: now.addingTimeInterval(96 * 3600))
        settle()
        check(calls == 4 && offline.banner == .none && store.get(UpdateCheck.lastCheckKey) as? Date == stamp,
              "断网：不出声、不记检查时间")

        let local = center("0.1")
        local.start(now: now.addingTimeInterval(200 * 3600))
        settle()
        check(calls == 4 && local.banner == .none, "本地包不问也不查")

        exit(failed == 0 ? 0 : 1)
    }
}
