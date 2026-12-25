#!/usr/bin/env python3
"""诊断这一组的端到端回归（审查 D03）：真命令行跑一遍，全部合成数据和临时目录。
进程内的那一半（提示历史、日志轮转、诊断包、失败原因、文件夹权限）在 `--diag-selftest`（Scripts/selftests.sh 里跑）；
这里验它们在命令行出口上接上了：

1. --diag-export：造一个数据目录（sessions.json 带客户名的场次文件夹和 bookmark、场次 JSON、客户备注、预览图、带路径的日志）
   和一个崩溃报告目录 → zip 里有说明 / 诊断信息 / 提示 / 场次概况 / 目录结构 / 光谱胶片的表 / 日志 / 最近的崩溃报告；没有图片文件、
   没有客户原话、bookmark、场次文件夹名、家目录；日志里的路径换成了 <场次 N>；info.txt 有界面语言、本地模型（uv / Ollama /
   模型在不在）两行。
1b. --diag-export 的目标已经有东西（文件夹、带结尾斜杠、名字以 .zip 结尾的文件夹、数据目录本身、「.」、已有的文件）→ 退出码 2，
   一个字节都不动；不以 .zip 结尾的新名字也拒绝；还没有的 .zip 照常写。
1c. --diag-export 打码不只认 sessions.json：认回过的场次（manifest 里是新位置、卷名也变了）、掉出最近场次的旧场次、
   只在「」里出现过的没登记文件夹（隐私权限拦下）、日志里只出现过一次的路径、数据目录里带客户名的文件夹、中文系统报错里
   “” 包着的文件夹名和盘名（打包的 app 拿到的是中文报错）→ zip 里哪个文件
   都没有客户名、盘名、家目录；照片文件名、盘的代号还看得出来。
2. --analyze 一个 chmod 000 的照片文件夹 → 退出码 1，说「没有权限读这个文件夹」并点名「系统设置 › 隐私与安全性 › 文件与文件夹」，
   不说「没有支持的图片文件」；空文件夹的对照组照旧说「没有支持的图片文件」。
3. --export-xmp：照片文件夹 chmod 555（写不进 .xmp）→ 「N 个失败 … ；原因：没有权限」，一个 .xmp 都没写出来。
4. --export-jpeg：导出目录 chmod 555 → 「JPG 导出: 0 成功, N 失败 (…)；原因：没有权限」；精华 Top N 建不了子文件夹 →
   「无法创建导出文件夹「Top…」: 没有权限」。

每条命令都带临时 LABELGUI_DATA_DIR、LABELGUI_NO_GUI=1。root 跑时 chmod 拦不住，2–4 记 skip。
用法: python3 -I Scripts/diag_regression.py <LabelGUI> [--keep]
"""
import importlib.util, json, os, re, shutil, stat, subprocess, sys, tempfile, zipfile

ARGS = sys.argv[1:]
if not ARGS or ARGS[0].startswith("-"):
    print(__doc__)
    sys.exit(2)
BIN = os.path.abspath(ARGS[0])
if ".app/" in BIN.lower():
    print("只跑裸二进制（.build/…/LabelGUI），不跑 .app 里的那份")
    sys.exit(2)
KEEP = "--keep" in ARGS
ON_GITHUB = os.environ.get("GITHUB_ACTIONS") == "true"
SLACK = 4.0 if ON_GITHUB else 1.0
HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(os.path.dirname(HERE), "Fixtures", "photot-session")
_spec = importlib.util.spec_from_file_location("synth_jpeg", os.path.join(HERE, "synth_jpeg.py"))
sj = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(sj)

REAL_DATA = os.path.expanduser("~/Library/Application Support/选片工具")
REAL_BEFORE = os.path.exists(REAL_DATA)
WORK = tempfile.mkdtemp(prefix="diag-reg-")
os.makedirs(os.path.join(WORK, "mcp-out"))
FAILS = []
LOCKED = []
IS_ROOT = os.geteuid() == 0


def check(cond, msg):
    print(("  PASS " if cond else "  FAIL ") + msg)
    if not cond:
        FAILS.append(msg)
        if ON_GITHUB:
            print(f"::error title=诊断回归::{msg}")
    return cond


def lock(path, mode):
    os.chmod(path, mode)
    LOCKED.append(path)


def unlock_all():
    for p in LOCKED:
        try:
            os.chmod(p, stat.S_IRWXU)
        except OSError:
            pass


def fresh_data(label):
    return tempfile.mkdtemp(prefix=f"data-{label}-", dir=WORK)


def run(args, data, timeout=120):
    sock = tempfile.mkdtemp(prefix="sock-", dir=WORK)
    env = {k: v for k, v in os.environ.items() if not k.startswith("LABELGUI_")}
    env.update(LABELGUI_DATA_DIR=data, LABELGUI_NO_GUI="1", LABELGUI_LIVE_SOCK_ROOT=sock,
               LABELGUI_MCP_OUT=os.path.join(WORK, "mcp-out"))
    return subprocess.run([BIN] + args, env=env, capture_output=True, text=True, timeout=timeout * SLACK,
                          stdin=subprocess.DEVNULL, cwd=WORK)


def make_jpeg(path, seed, w=600, h=400):
    bmp = os.path.join(WORK, f"tmp-{seed}.bmp")
    sj.bmp_quadrants(bmp, w, h, seed=seed)
    sj.to_jpeg(bmp, path)
    os.unlink(bmp)


def session_key(path):
    r = run(["--session-key", path], fresh_data("key"))
    key = r.stdout.strip().splitlines()[-1] if r.returncode == 0 and r.stdout.strip() else ""
    if not re.match(r"^[0-9a-f]{16}$", key):
        print(f"--session-key 算不出 {path} 的 key：{r.stdout!r} {r.stderr[-300:]!r}")
        sys.exit(2)
    return key


def synth_session(label, n):
    """照片文件夹（n 张合成图，文件名用 fixture 的 id）+ 数据目录（fixture 前 n 行的 manifest、layer1：判决确定，全是精选 / 可用）。"""
    man = json.load(open(os.path.join(FIX, "manifest.json")))
    l1 = json.load(open(os.path.join(FIX, "layer1_results.json")))
    photos = os.path.join(WORK, f"photos-{label}")
    os.makedirs(photos)
    rows = []
    for i, p in enumerate(man["photos"][:n]):
        path = os.path.join(photos, p["id"] + ".JPG")
        make_jpeg(path, seed=200 + i)
        rows.append(dict(p, raw_path=path, decode_path=path, preview_path=f"previews/{p['id']}.jpg", body_serial=""))
    key = session_key(photos)
    data = fresh_data(label)
    sdir = os.path.join(data, "sessions", key)
    os.makedirs(os.path.join(sdir, "previews"))
    for q in rows:
        shutil.copy(q["raw_path"], os.path.join(sdir, "previews", q["id"] + ".jpg"))
    ids = {q["id"] for q in rows}
    json.dump({"photo_dir": photos, "photos": rows}, open(os.path.join(sdir, "manifest.json"), "w"), ensure_ascii=False)
    # 写 XMP 前会核对文件还是不是分析过的那一个：大小、修改时间记成合成图自己的（fixture 里是真照片的）。
    stamps = {q["id"]: os.stat(q["raw_path"]) for q in rows}
    for r in l1["results"]:
        if r["id"] in ids:
            r.update(src_size=stamps[r["id"]].st_size, src_mtime=stamps[r["id"]].st_mtime)
    json.dump(dict(l1, results=[r for r in l1["results"] if r["id"] in ids]),
              open(os.path.join(sdir, "layer1_results.json"), "w"), ensure_ascii=False)
    return photos, data, [q["id"] for q in rows]


def section_export():
    print("1. --diag-export：zip 里该有的都有，照片、客户原话、路径都没有")
    data = fresh_data("diag")
    home = os.path.expanduser("~")
    client = "/Volumes/T7/客户李四婚礼"
    desk = os.path.join(home, "Desktop", "赵六订婚")
    bookmark = "Ym9va21hcmstZGlhZy1yZWdyZXNzaW9u"
    k1 = session_key(client)
    k2 = session_key(desk)
    sessions = [{"key": k1, "path": client, "name": "客户李四婚礼", "lastAnalyzed": "2026-11-01", "photoCount": 3,
                 "bookmark": bookmark},
                {"key": k2, "path": desk, "name": "赵六订婚", "lastAnalyzed": "2026-11-02", "photoCount": 7}]
    json.dump(sessions, open(os.path.join(data, "sessions.json"), "w"), ensure_ascii=False)
    sdir = os.path.join(data, "sessions", k1)
    os.makedirs(os.path.join(sdir, "previews"))
    json.dump({"photos": [{"id": "DSCF0001", "raw_path": client + "/DSCF0001.RAF"}]},
              open(os.path.join(sdir, "manifest.json"), "w"), ensure_ascii=False)
    json.dump({"DSCF0001": "客户回复：眼袋去掉，背景路人修掉"}, open(os.path.join(sdir, "client_notes.json"), "w"),
              ensure_ascii=False)
    make_jpeg(os.path.join(sdir, "previews", "DSCF0001.jpg"), seed=7)
    os.makedirs(os.path.join(data, "logs"))
    with open(os.path.join(data, "logs", "app.log"), "w") as f:
        f.write(f"2026-11-04 10:00:00.000 -0800 GUI[1] error batch: 照片文件夹「客户李四婚礼」不存在 ⏎ {client}/DSCF0001.RAF\n")
        f.write(f"2026-11-04 10:00:01.000 -0800 GUI[1] notice app: 启动：数据目录：{home}/Library/Application Support/选片工具\n")
    crash = os.path.join(WORK, "crash")
    os.makedirs(crash)
    with open(os.path.join(crash, "LabelGUI-2026-11-03-101010.ips"), "w") as f:
        f.write('{"procPath":"' + home + '/Applications/选片工具.app"}')
    with open(os.path.join(crash, "Finder-2026-11-03-101010.ips"), "w") as f:
        f.write("别的程序的")
    out = os.path.join(WORK, "诊断.zip")
    r = run(["--diag-export", out, "--crash-dir", crash], data)
    if not check(r.returncode == 0 and os.path.isfile(out), f"退出码 0、写出 zip（{r.returncode}：{(r.stdout + r.stderr)[-300:]!r}）"):
        return
    with zipfile.ZipFile(out) as z:
        names = [n for n in z.namelist() if not n.endswith("/")]
        texts = {n: z.read(n).decode("utf-8", "replace") for n in names}
    top = {n.split("/")[0] for n in names}
    check(len(top) == 1 and next(iter(top)).startswith("xuanpian-diagnostics-"), f"最外层一个「xuanpian-diagnostics-时间」文件夹：{sorted(top)}")
    rel = sorted(n.split("/", 1)[1] for n in names)
    want = sorted(["README.txt", "info.txt", "recent-messages.txt", "sessions.txt", "data-dir.txt", "film-luts.txt",
                   "logs/app.log", "crash-reports/LabelGUI-2026-11-03-101010.ips"])
    check(rel == want, f"文件正好是这几个（场次 JSON、sessions.json、别的程序的崩溃报告不放）：{rel}")
    listed = [l.strip() for l in r.stdout.splitlines() if l.startswith("  ")]
    check(sorted(listed) == sorted(names), "命令行打印的就是 zip 里的")
    images = [n for n in names if os.path.splitext(n)[1].lower() in (".jpg", ".jpeg", ".png", ".heic", ".raf", ".dng")]
    check(not images, f"没有图片文件：{images}")
    blob = "\n".join(texts.values())
    leaked = [s for s in ["客户李四婚礼", "赵六订婚", "眼袋", "路人", bookmark, home + "/", "DSCF0001.jpg"] if s in blob]
    check(not leaked, f"没有客户原话、bookmark、场次文件夹名、家目录、预览图名字：漏了 {leaked}")
    log = next((t for n, t in texts.items() if n.endswith("logs/app.log")), "")
    check("照片文件夹「<场次 1>」不存在 ⏎ <场次 1>/DSCF0001.RAF" in log and "~/Library/Application Support/选片工具" in log,
          "日志里的路径和「文件夹名」换成 <场次 N>，家目录换成 ~")
    summary = next((t for n, t in texts.items() if n.endswith("sessions.txt")), "")
    check(f"<场次 1>  key {k1} · 3 张" in summary and f"<场次 2>  key {k2} · 7 张" in summary, "场次概况：代号、key、张数")
    tree = next((t for n, t in texts.items() if n.endswith("data-dir.txt")), "")
    check(f"sessions/{k1}/client_notes.json" in tree and f"sessions/{k1}/previews/  （1 个文件" in tree,
          "目录结构：文件只列名字和大小，预览目录只说个数")
    # OP-10：界面语言（裸二进制没有 Info.plist，是 en；打包的 app 是 zh-Hans，CI 用 Scripts/check_package.sh 查 DMG 里那份）、
    # 本地模型要的三样（只说在不在，不写家目录下的路径）
    info = next((t for n, t in texts.items() if n.endswith("info.txt")), "")
    lang = re.search(r"^界面语言：(\S+)（系统首选：", info, re.M)
    model = re.search(r"^本地模型（可选）：(.*)$", info, re.M)
    check(lang is not None and model is not None and "minicpm-v4.6" in model.group(1)
          and "uv" in model.group(1) and "Ollama" in model.group(1),
          f"info.txt 有界面语言、本地模型（uv / Ollama / 模型）两行：{info[:600]!r}")


def tree_snapshot(root):
    """目录里每个文件的相对路径 → 内容（比对「一个字节都没动」）。"""
    out = {}
    for d, _, files in os.walk(root):
        for n in files:
            p = os.path.join(d, n)
            out[os.path.relpath(p, root)] = open(p, "rb").read()
    return out


def section_export_target():
    print("1b. --diag-export 的目标已经有东西：退出码 2，一个字节都不动（以前会把给的文件夹整个递归删掉）")
    data = fresh_data("diag-target")
    with open(os.path.join(data, "sessions.json"), "w") as f:
        f.write("[]")
    # 已有的文件夹（里面有东西）：照原样、带结尾斜杠、就是数据目录本身、当前目录「.」
    folder = os.path.join(WORK, "已有的文件夹")
    os.makedirs(os.path.join(folder, "子文件夹"))
    for rel, text in (("别删我.txt", "里面的东西"), ("子文件夹/也别删.json", "{}")):
        with open(os.path.join(folder, rel), "w") as f:
            f.write(text)
    zipdir = os.path.join(WORK, "名字像 zip 的文件夹.zip")
    os.makedirs(zipdir)
    with open(os.path.join(zipdir, "别删我.txt"), "w") as f:
        f.write("名字以 .zip 结尾的文件夹")
    before_folder, before_zipdir, before_data = tree_snapshot(folder), tree_snapshot(zipdir), tree_snapshot(data)
    for label, target in (("已有的文件夹", folder), ("结尾带斜杠", folder + "/"), ("名字以 .zip 结尾的文件夹", zipdir),
                          ("数据目录本身", data), ("当前目录「.」", ".")):
        r = run(["--diag-export", target], data)
        check(r.returncode == 2 and "不覆盖" in r.stdout, f"{label}：退出码 2、说不覆盖（{r.returncode}：{r.stdout.strip()[-200:]!r}）")
    check(os.path.isdir(folder) and tree_snapshot(folder) == before_folder, "已有的文件夹和里面的文件逐字节没变")
    check(os.path.isdir(zipdir) and tree_snapshot(zipdir) == before_zipdir, "名字以 .zip 结尾的文件夹没变")
    # 数据目录：启动时 app 自己会往里放 fonts/（和打包无关），原来的文件一个都不能少、不能变
    after_data = tree_snapshot(data) if os.path.isdir(data) else {}
    check(all(after_data.get(k) == v for k, v in before_data.items()), "数据目录本身：原来的文件都在、逐字节没变")
    work_zips = [n for n in os.listdir(WORK) if n.lower().endswith(".zip") and n not in ("诊断.zip", os.path.basename(zipdir))]
    check(not work_zips, f"当前目录里没多出 zip：{work_zips}")
    # 已有的文件：不覆盖
    existing = os.path.join(WORK, "已有的.zip")
    with open(existing, "wb") as f:
        f.write(b"original bytes, not a diagnostics zip")
    r = run(["--diag-export", existing], data)
    check(r.returncode == 2 and open(existing, "rb").read() == b"original bytes, not a diagnostics zip",
          f"已有的文件：退出码 2、逐字节没变（{r.returncode}）")
    # 不以 .zip 结尾的新名字：拒绝（多半是想给一个文件夹）
    for name in ("out.txt", "新文件夹"):
        target = os.path.join(WORK, name)
        r = run(["--diag-export", target], data)
        check(r.returncode == 2 and not os.path.exists(target), f"「{name}」不是 .zip：退出码 2、什么都没写（{r.returncode}）")
    # 对照组：还没有的 .zip 照常写
    fresh = os.path.join(WORK, "新的诊断.zip")
    r = run(["--diag-export", fresh], data)
    check(r.returncode == 0 and zipfile.is_zipfile(fresh), f"还没有的 .zip：照常写出（{r.returncode}）")


def section_export_unregistered():
    print("1c. --diag-export：没登记的客户名文件夹、认回过的场次、掉出最近场次的旧场次、日志里随便哪条路径 → zip 里哪个文件都没有客户名")
    data = fresh_data("diag-unreg")
    home = os.path.expanduser("~")
    old = "/Volumes/T7/客户周九婚礼"                       # sessions.json 里钉着的旧路径
    new = "/Volumes/T7 1/交付/周九婚礼-已交付"            # 认回以后的新位置（卷名变了、挪进一层，manifest 改到这里）
    gone = os.path.join(home, "Desktop", "吴十订婚")       # 掉出最近场次：只剩 manifest
    k1, k3 = session_key(old), session_key(gone)
    json.dump([{"key": k1, "path": old, "name": "周九婚礼-已交付", "lastAnalyzed": "2026-11-01", "photoCount": 2}],
              open(os.path.join(data, "sessions.json"), "w"), ensure_ascii=False)
    for key, photo_dir in ((k1, new), (k3, gone)):
        os.makedirs(os.path.join(data, "sessions", key))
        json.dump({"photo_dir": photo_dir, "photos": []}, open(os.path.join(data, "sessions", key, "manifest.json"), "w"),
                  ensure_ascii=False)
    # 数据目录里一个名字带客户名的文件夹（目录结构那一份也要打码）
    os.makedirs(os.path.join(data, "导出草稿", "郑十一写真"))
    os.makedirs(os.path.join(data, "logs"))
    lines = [
        f"列照片时跳过读不了的 {new}/锁着的第二机位：没有权限",
        "分析失败: 没有权限读这个文件夹「郑十一写真」：到 系统设置 › 隐私与安全性 › 文件与文件夹 › 选片工具",
        f"照片文件夹「吴十订婚」不存在 (被删除、改名或硬盘未挂载) ⏎ {gone}/DSCF0002.JPG",
        "导出到 /Volumes/客户王的移动硬盘/陈十二婚礼/精选：写入「DSCF0003.jpg」失败",
        "「冯十三挑错的」里找不到「周九婚礼-已交付」的照片",
        f"导出诊断信息 → {home}/Desktop/发给开发者/选片工具诊断-20261104-101010.zip（7 个文件）",
        # 中文的系统报错（打包的 app 写了开发语言 zh-Hans，OP-06）：列不存在的文件夹也说「文件“X”」，盘名在「宗卷」前后
        "分析失败: 未能打开文件“蒋先生婚礼精修”，因为你没有查看它的权限。",
        "导出失败: 你不能保存文件“DSCF0004.JPG”，因为“韩老师的移动硬盘”是只读宗卷。",
    ]
    with open(os.path.join(data, "logs", "app.log"), "w") as f:
        for i, line in enumerate(lines):
            f.write(f"2026-11-04 10:00:0{i}.000 -0800 GUI[1] error batch: {line}\n")
    out = os.path.join(WORK, "诊断-没登记.zip")
    r = run(["--diag-export", out], data)
    if not check(r.returncode == 0 and os.path.isfile(out), f"退出码 0、写出 zip（{r.returncode}：{(r.stdout + r.stderr)[-300:]!r}）"):
        return
    with zipfile.ZipFile(out) as z:
        texts = {n: z.read(n).decode("utf-8", "replace") for n in z.namelist() if not n.endswith("/")}
    banned = ["周九", "已交付", "吴十订婚", "郑十一写真", "客户王的移动硬盘", "陈十二婚礼", "冯十三挑错", "锁着的第二机位",
              "发给开发者", "导出草稿", "T7 1", "/Volumes/T7", home + "/", "蒋先生婚礼精修", "韩老师的移动硬盘"]
    leaks = [f"{n.split('/', 1)[-1]}：{w}" for n, t in texts.items() for w in banned if w in t]
    check(not leaks, f"zip 里哪个文件都没有客户名、盘名、家目录：漏了 {leaks}")
    log = next((t for n, t in texts.items() if n.endswith("logs/app.log")), "")
    check("/DSCF0002.JPG" in log and "「DSCF0003.jpg」" in log and "/Volumes/<盘 " in log and "<场次 1>" in log
          and "选片工具诊断-20261104-101010.zip" in log,
          f"打码以后照片文件名、盘的位置（代号）、认回的场次代号还看得出来：{log[-500:]!r}")
    check("~/Desktop/" in log, "桌面这种系统文件夹照原样（只换家目录）")
    check(re.search(r"未能打开文件“<文件夹 \d+>”，因为你没有查看它的权限", log) is not None
          and re.search(r"你不能保存文件“DSCF0004\.JPG”，因为“<盘 \d+>”是只读宗卷", log) is not None,
          "中文系统报错：文件“X”换成 <文件夹 N>、“X”是只读宗卷换成 <盘 N>，照片文件名留着")
    summary = next((t for n, t in texts.items() if n.endswith("sessions.txt")), "")
    check("「数据目录结构」里的 sessions/<key>" in summary and f"<场次 1>  key {k1}" in summary,
          f"自己的说明文字不误伤，认回的场次照样是 <场次 1>：{summary!r}")


def section_analyze():
    print("2. --analyze 读不了的照片文件夹：说没有权限、点名系统设置")
    if IS_ROOT:
        print("  skip root 跑：chmod 000 拦不住")
        return
    locked = os.path.join(WORK, "photos-locked")
    os.makedirs(locked)
    make_jpeg(os.path.join(locked, "DSCF0001.JPG"), seed=11)
    lock(locked, 0)
    r = run(["--analyze", locked], fresh_data("locked"))
    err = r.stdout + r.stderr
    check(r.returncode == 1 and "没有权限读这个文件夹「photos-locked」" in err
          and "系统设置 › 隐私与安全性 › 文件与文件夹" in err and "没有支持的图片文件" not in err,
          f"chmod 000：退出码 1，权限 + 系统设置，不说没有图片：{err.strip()[-300:]!r}")
    empty = os.path.join(WORK, "photos-empty")
    os.makedirs(empty)
    r = run(["--analyze", empty], fresh_data("empty"))
    err = r.stdout + r.stderr
    check(r.returncode == 1 and "没有支持的图片文件" in err and "没有权限" not in err, "空文件夹的对照组照旧说没有图片")


def section_xmp():
    print("3. --export-xmp 写不进照片文件夹：逐个失败说原因")
    if IS_ROOT:
        print("  skip root 跑：chmod 555 拦不住")
        return
    photos, data, ids = synth_session("xmp", 4)
    lock(photos, stat.S_IRUSR | stat.S_IXUSR | stat.S_IRGRP | stat.S_IXGRP)
    r = run(["--export-xmp", photos], data)
    out = r.stdout + r.stderr
    check(f"XMP: 0 个成功, {len(ids)} 个失败" in out and "；原因：没有权限" in out,
          f"「0 个成功, {len(ids)} 个失败 (…)；原因：没有权限」：{out.strip()[-400:]!r}")
    written = [n for n in os.listdir(photos) if n.lower().endswith(".xmp")]
    check(not written, f"一个 .xmp 都没写出来：{written}")


def section_jpeg():
    print("4. --export-jpeg 写不进导出目录：逐张失败说原因")
    if IS_ROOT:
        print("  skip root 跑：chmod 555 拦不住")
        return
    photos, data, ids = synth_session("jpeg", 3)
    dest = os.path.join(WORK, "导出-只读")
    os.makedirs(dest)
    lock(dest, stat.S_IRUSR | stat.S_IXUSR | stat.S_IRGRP | stat.S_IXGRP)
    r = run(["--export-jpeg", photos, "--dest", dest, "--scope", "picks+usable"], data)
    out = r.stdout + r.stderr
    check(r.returncode == 1 and f"JPG 导出: 0 成功, {len(ids)} 失败 (" in out and "；原因：没有权限" in out,
          f"逐张：「0 成功, {len(ids)} 失败 (…)；原因：没有权限」：{out.strip()[-400:]!r}")
    r = run(["--export-jpeg", photos, "--dest", dest, "--scope", "top:2"], data)
    out = r.stdout + r.stderr
    check(re.search(r"无法创建导出文件夹「Top2_[^」]+」: 没有权限", out) is not None,
          f"精华建不了子文件夹：「无法创建导出文件夹「Top2_…」: 没有权限」：{out.strip()[-300:]!r}")
    check(os.listdir(dest) == [], "导出目录里什么都没写")


try:
    section_export()
    section_export_target()
    section_export_unregistered()
    section_analyze()
    section_xmp()
    section_jpeg()
finally:
    unlock_all()

if not REAL_BEFORE and os.path.exists(REAL_DATA):
    check(False, f"跑之前没有 {REAL_DATA}，跑完有了：哪条命令没走临时数据目录")
print()
print("诊断回归全部通过" if not FAILS else f"诊断回归 {len(FAILS)} 项失败")
if KEEP:
    print(f"工作目录留着：{WORK}")
else:
    shutil.rmtree(WORK, ignore_errors=True)
sys.exit(1 if FAILS else 0)
