#!/usr/bin/env python3
"""存储卡导入回归：造一张假卡，跑 --ingest 的各种情况，检查目标文件夹、账本，以及卡上的文件从头到尾没被动过。

用法: python3 card_import_regression.py <LabelGUI 可执行文件> [工作目录]
不需要真照片（导入不解码，文件内容用随机字节）；工作目录不给就用临时目录，跑完删掉。
数据安全相关（只读存储卡、绝不覆盖、复制后校验、取消不留半截），改 CardImport.swift 先跑它。
"""
import csv, hashlib, json, os, random, re, shutil, subprocess, sys, tempfile, time

BIN = sys.argv[1]
WORK = sys.argv[2] if len(sys.argv) > 2 else tempfile.mkdtemp(prefix="card-import-")
CLEANUP = len(sys.argv) <= 2
shutil.rmtree(WORK, ignore_errors=True)
os.makedirs(WORK)
CARD = os.path.join(WORK, "card")
OLD = time.mktime((2026, 10, 1, 9, 30, 0, 0, 0, -1))   # 卡上照片的修改时间
rng = random.Random(7)
failures = []


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        failures.append(msg)


def put(rel, data=None, src=None):
    path = os.path.join(CARD, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if src:
        shutil.copyfile(src, path)
    else:
        with open(path, "wb") as f:
            f.write(data)
    os.utime(path, (OLD, OLD))
    return path


def rand(n):
    return bytes(rng.getrandbits(8) for _ in range(n)) if n < 4096 else os.urandom(n)


# 100CANON：IMG_0001..0004 是 RAW+JPG，IMG_0005 只有 JPG；IMG_0001.CR3 做大一点（测文件中间取消）
put("DCIM/100CANON/IMG_0001.CR3", rand(40 << 20))
put("DCIM/100CANON/IMG_0001.JPG", rand(1_200_000))
for n in [2, 3, 4]:
    put(f"DCIM/100CANON/IMG_000{n}.CR3", rand(3 << 20))
    put(f"DCIM/100CANON/IMG_000{n}.JPG", rand(1_000_000 + n * 1000))
put("DCIM/100CANON/IMG_0005.JPG", rand(900_000))
put("DCIM/100CANON/MVI_0006.MP4", rand(2 << 20))          # 视频：放进「视频」子文件夹
put("DCIM/100CANON/MVI_0006.THM", rand(9000))             # 缩略图：不导
put("DCIM/100CANON/._IMG_0001.JPG", rand(4096))           # AppleDouble：不导
# 101CANON：编号转了一圈，又是 IMG_0001，内容不一样 → 整组改名 IMG_0001_2
put("DCIM/101CANON/IMG_0001.CR3", rand(3 << 20))
put("DCIM/101CANON/IMG_0001.JPG", rand(1_100_000))
put(".Trashes/501/IMG_9999.JPG", rand(500_000))  # 隐藏：不导
put("MISC/IMG_8888.JPG", rand(500_000))          # DCIM 外：不导


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def tree(root):
    out = {}
    for d, _, files in os.walk(root):
        for f in files:
            p = os.path.join(d, f)
            st = os.stat(p)
            out[os.path.relpath(p, root)] = (st.st_size, int(st.st_mtime), sha(p))
    return out


card_before = tree(CARD)


def run(data, dest, *extra):
    env = dict(os.environ, LABELGUI_DATA_DIR=data)
    r = subprocess.run([BIN, "--ingest", CARD, "--dest", dest, *extra], env=env,
                       capture_output=True, text=True, timeout=300)
    print("    " + r.stdout.strip().replace("\n", "\n    "))
    if r.stderr.strip():
        print("    [stderr] " + r.stderr.strip()[:400])
    return r


def listing(dest):
    return sorted(f for f in os.listdir(dest)) if os.path.isdir(dest) else []


src = lambda rel: os.path.join(CARD, rel)
DATA1 = os.path.join(WORK, "data1")
D1 = os.path.join(WORK, "dest1")

print("A. 新卡导入")
r = run(DATA1, D1)
check(r.returncode == 0, "退出码 0")
expected = ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001_2.CR3", "IMG_0001_2.JPG", "IMG_0002.CR3", "IMG_0002.JPG",
            "IMG_0003.CR3", "IMG_0003.JPG", "IMG_0004.CR3", "IMG_0004.JPG", "IMG_0005.JPG", "视频"]
check(listing(D1) == expected, f"目标文件 = {listing(D1)}")
check(listing(os.path.join(D1, "视频")) == ["MVI_0006.MP4"], f"视频在「视频」子文件夹里，缩略图 THM 没导（{listing(os.path.join(D1, '视频'))}）")
pairs = {"IMG_0001.CR3": "DCIM/100CANON/IMG_0001.CR3", "IMG_0001.JPG": "DCIM/100CANON/IMG_0001.JPG",
         "IMG_0001_2.CR3": "DCIM/101CANON/IMG_0001.CR3", "IMG_0001_2.JPG": "DCIM/101CANON/IMG_0001.JPG",
         "IMG_0005.JPG": "DCIM/100CANON/IMG_0005.JPG", "视频/MVI_0006.MP4": "DCIM/100CANON/MVI_0006.MP4"}
check(all(sha(os.path.join(D1, k)) == sha(src(v)) for k, v in pairs.items()), "内容和卡上逐字节一致（含改名的 101CANON）")
check(all(int(os.stat(os.path.join(D1, f)).st_mtime) == int(OLD)
          for f in [n for n in listing(D1) if n != "视频"] + ["视频/MVI_0006.MP4"]), "修改时间和原片一样（视频也是）")
ledger = json.load(open(os.path.join(DATA1, "import_ledger.json")))["entries"]
check(len(ledger) == 12, f"账本 12 条：11 个照片文件 + 1 个视频（实际 {len(ledger)}）")
renamed = [k for k, v in ledger.items() if v["dest"].endswith("IMG_0001_2.CR3")]
check(len(renamed) == 1 and renamed[0].startswith("IMG_0001.CR3|"), "改名的那张在账本里按卡上原名记")

print("B. 再插一次：全部按账本跳过")
r = run(DATA1, D1)
check("要导入：没有" in r.stdout and "以前导入过 6 张" in r.stdout, "0 个要导入，以前导入过 6 张")
check(listing(D1) == expected, "目标没多东西")

print("C. 勾「以前导入过的也再导一遍」导进同一个文件夹：内容一样的都认出来，不重复")
r = run(DATA1, D1, "--reimport")
check("要导入：没有" in r.stdout and "目标里已有 6 张" in r.stdout, "0 个要导入，目标里已有 6 张")
check(listing(D1) == expected, "目标没多东西")

print("D. 目标里预先放了：别的照片同名、只剩 xmp、半套（JPG 已在）、同大小不同内容")
D2 = os.path.join(WORK, "dest2")
os.makedirs(D2)
with open(os.path.join(D2, "IMG_0002.JPG"), "wb") as f:                                    # 别的照片
    f.write(rand(800_000))
open(os.path.join(D2, "IMG_0003.xmp"), "w").write("<x:xmpmeta/>")                          # 孤零零的 xmp
shutil.copyfile(src("DCIM/100CANON/IMG_0004.JPG"), os.path.join(D2, "IMG_0004.JPG"))       # 半套
size5 = os.path.getsize(src("DCIM/100CANON/IMG_0005.JPG"))
with open(os.path.join(D2, "IMG_0005.JPG"), "wb") as f:                                    # 同大小、不同内容
    f.write(os.urandom(size5))
planted = {f: sha(os.path.join(D2, f)) for f in listing(D2)}
r = run(DATA1, D2, "--reimport")
check(r.returncode == 0, "退出码 0")
want = sorted(["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0001_2.CR3", "IMG_0001_2.JPG",
               "IMG_0002.JPG", "IMG_0002_2.CR3", "IMG_0002_2.JPG",
               "IMG_0003.xmp", "IMG_0003_2.CR3", "IMG_0003_2.JPG",
               "IMG_0004.CR3", "IMG_0004.JPG", "IMG_0005.JPG", "IMG_0005_2.JPG", "视频"])
check(listing(D2) == want, f"目标文件 = {listing(D2)}")
check(all(sha(os.path.join(D2, f)) == h for f, h in planted.items()), "预先放的文件一个字节没动")
check(sha(os.path.join(D2, "IMG_0005_2.JPG")) == sha(src("DCIM/100CANON/IMG_0005.JPG")), "同大小不同内容 → 改名导入，没当成已有")
check(sha(os.path.join(D2, "IMG_0004.CR3")) == sha(src("DCIM/100CANON/IMG_0004.CR3")), "半套只补 RAW，名字和已有 JPG 配上")
check("改名 4 张" in r.stdout, "改名 4 张（101 的 0001、0002、0003、0005）")

print("E. 复制到一半取消：.part 清干净，账本只记导完的；再导一次补齐")
DATA3 = os.path.join(WORK, "data3")
D3 = os.path.join(WORK, "dest3")
r = run(DATA3, D3, "--cancel-at-bytes", str(20 << 20))
check("已取消导入" in r.stdout, "取消了")
leftovers = [f for f in os.listdir(D3) if f.startswith(".")] if os.path.isdir(D3) else []
check(leftovers == [], f"没有残留的 .part（{leftovers}）")
check(listing(D3) == [], f"大文件中途取消 → 目标里什么都没有（{listing(D3)}）")
r = run(DATA3, D3, "--cancel-after", "3", "--serial")
check(len(listing(D3)) == 3, f"导 3 个就取消 → 目标里 3 个（{listing(D3)}）")
ledger3 = json.load(open(os.path.join(DATA3, "import_ledger.json")))["entries"]
check(len(ledger3) == 3, f"账本 3 条（实际 {len(ledger3)}）")
r = run(DATA3, D3)
check(listing(D3) == expected, f"再导一次补齐 = {listing(D3)}")
check(all(sha(os.path.join(D3, k)) == sha(src(v)) for k, v in pairs.items()), "补齐后内容一致")

print("F0. 账本到上限：一次扔到 90%，最新导的留着")
DATA4 = os.path.join(WORK, "data4")
D4 = os.path.join(WORK, "dest4")
r = run(DATA4, D4, "--ledger-cap", "5")
check(r.returncode == 0 and listing(D4) == expected, "上限 5 照样全部导完")
ledger4 = json.load(open(os.path.join(DATA4, "import_ledger.json")))["entries"]
check(4 <= len(ledger4) <= 5, f"账本 4–5 条（实际 {len(ledger4)}）")
newest = max(ledger4.values(), key=lambda e: e["at"])["dest"]
check(any(v["dest"].endswith("IMG_0001_2.JPG") for v in ledger4.values()), f"最后导的 IMG_0001_2.JPG 还在账本里（最新：{os.path.basename(newest)}）")
r = run(DATA4, os.path.join(WORK, "dest5"), "--plan-only")
check("要导入：没有" not in r.stdout, "被扔出账本的下次当新照片（换个空文件夹会再导）")

print("F1. 目标选到了卡里面：一个都不写，连文件夹都不建")
inside = os.path.join(CARD, "DCIM", "导入")
r = run(os.path.join(WORK, "data6"), inside)
check("重叠" in r.stdout and r.returncode != 0, "拒绝导入（目标和存储卡重叠）")
check(not os.path.exists(inside), "卡上没多出文件夹")

# ---------- 审查发现的边界情况（每张假卡各用各的目录）----------
ROOT_USER = os.geteuid() == 0   # root 不受权限限制，chmod 000 的用例没意义


def mkcard(name, files):
    root = os.path.join(WORK, name)
    for rel, data in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "wb") as f:
            f.write(data)
        os.utime(p, (OLD, OLD))
    return root


def run_card(card, data, dest, *extra):
    env = dict(os.environ, LABELGUI_DATA_DIR=data)
    r = subprocess.run([BIN, "--ingest", card, "--dest", dest, *extra], env=env,
                       capture_output=True, text=True, timeout=300)
    print("    " + r.stdout.strip().replace("\n", "\n    "))
    if r.stderr.strip():
        print("    [stderr] " + r.stderr.strip()[:400])
    return r


print("H1. 目标里同名同大小、头尾一样但中间坏了：不能当成「已有」")
orig = rand(3 << 20)
c = mkcard("card_h1", {"DCIM/100CANON/IMG_0001.CR3": orig})
d = os.path.join(WORK, "dest_h1")
os.makedirs(d)
bad = bytearray(orig)
bad[1 << 20:(1 << 20) + 4096] = b"\0" * 4096
with open(os.path.join(d, "IMG_0001.CR3"), "wb") as f:
    f.write(bytes(bad))
r = run_card(c, os.path.join(WORK, "data_h1"), d)
card_sha = sha(os.path.join(c, "DCIM/100CANON/IMG_0001.CR3"))
check(any(sha(os.path.join(d, f)) == card_sha for f in listing(d)), f"卡上的原片导进来了（{listing(d)}）")
check(sha(os.path.join(d, "IMG_0001.CR3")) == hashlib.sha256(bytes(bad)).hexdigest(), "坏掉的旧副本没被动")
led_path = os.path.join(WORK, "data_h1", "import_ledger.json")
led = json.load(open(led_path))["entries"] if os.path.exists(led_path) else {}
check(all(not v["dest"].endswith("/IMG_0001.CR3") for v in led.values()), "账本没把坏副本记成「导入过」")

print("H2. 带隐藏标记的照片（FAT 隐藏属性，如尼康「隐藏图像」）也要导")
c = mkcard("card_h2", {"DCIM/100NIKON/DSC_0001.NEF": rand(200_000), "DCIM/100NIKON/DSC_0002.NEF": rand(200_000)})
subprocess.run(["chflags", "hidden", os.path.join(c, "DCIM/100NIKON/DSC_0002.NEF")], check=True)
d = os.path.join(WORK, "dest_h2")
r_h2 = run_card(c, os.path.join(WORK, "data_h2"), d)
check(listing(d) == ["DSC_0001.NEF", "DSC_0002.NEF"], f"两张都导了（{listing(d)}）")
m = re.search(r"elapsed=([0-9.]+)", r_h2.stdout)
check(m is not None and float(m.group(1)) > 0, f"用时算上了（{m.group(0) if m else '没打印 elapsed'}）")

print("H3. 读不出来的文件夹：要说出来，不能装作卡上就这么多")
if ROOT_USER:
    print("  (root 跳过)")
else:
    c = mkcard("card_h3", {"DCIM/100CANON/IMG_0001.JPG": rand(50_000), "DCIM/101CANON/IMG_0101.JPG": rand(50_000)})
    locked = os.path.join(c, "DCIM/101CANON")
    os.chmod(locked, 0)
    try:
        r = run_card(c, os.path.join(WORK, "data_h3"), os.path.join(WORK, "dest_h3"), "--plan-only")
        check("读不出来" in r.stdout and "101CANON" in r.stdout, "计划里列出读不出来的 DCIM/101CANON")
        r = run_card(c, os.path.join(WORK, "data_h3"), os.path.join(WORK, "dest_h3"))
        check(r.returncode != 0 and "读不出来" in r.stdout, "导完也提醒（退出码非 0）")
    finally:
        os.chmod(locked, 0o755)

print("H4. 名单外的照片格式（NRW、3FR、IIQ……）要导；不是照片的文件要数出来")
names = ["DSC_0001.NRW", "DSC_0002.SR2", "B0000003.3FR", "CF000004.IIQ", "GOPR0005.GPR", "IMG_0006.insp",
         "CRW_0007.CRW", "IMG_0008.JPG", "IMG_0008.WAV"]
c = mkcard("card_h4", {f"DCIM/100MISC/{n}": rand(50_000) for n in names})
d = os.path.join(WORK, "dest_h4")
r = run_card(c, os.path.join(WORK, "data_h4"), d)
check(listing(d) == sorted(n for n in names if not n.endswith(".WAV")), f"8 个照片文件都导了（{listing(d)}）")
check("其他文件" in r.stdout and "WAV" in r.stdout, "WAV 录音备注没导，但数出来、说出来了")

print("H5. 计划之后目标里冒出同名文件：整张跳过（RAW+JPG 不拆开），原因说清楚")
c = mkcard("card_h5", {"DCIM/100CANON/IMG_0001.CR3": rand(1 << 20), "DCIM/100CANON/IMG_0001.JPG": rand(300_000),
                       "DCIM/100CANON/IMG_0002.CR3": rand(1 << 20), "DCIM/100CANON/IMG_0002.JPG": rand(300_000)})
d = os.path.join(WORK, "dest_h5")
r = run_card(c, os.path.join(WORK, "data_h5"), d, "--plant-after-plan", "IMG_0002.JPG")
check(listing(d) == ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.JPG"], f"IMG_0002 整张没导，只剩冒出来的那个（{listing(d)}）")
planted = os.path.join(d, "IMG_0002.JPG")
check(os.path.exists(planted) and open(planted, "rb").read() == b"planted by test", "冒出来的那个没被覆盖")
check(r.returncode != 0 and "同名" in r.stdout and "存储卡坏了" not in r.stdout, "退出码非 0，原因写的是同名文件、不是「存储卡坏了」")

print("H6. 读不了的源文件：失败要说出来，走界面那条路也要留着「先别格式化」")
if ROOT_USER:
    print("  (root 跳过)")
else:
    c = mkcard("card_h6", {"DCIM/100CANON/IMG_0001.JPG": rand(300_000), "DCIM/100CANON/IMG_0002.JPG": rand(300_000)})
    badfile = os.path.join(c, "DCIM/100CANON/IMG_0002.JPG")
    os.chmod(badfile, 0)
    try:
        r = run_card(c, os.path.join(WORK, "data_h6"), os.path.join(WORK, "dest_h6"))
        check(r.returncode != 0 and "没导进来" in r.stdout, "摘要里写了有文件没导进来")
        check("IMG_0002.JPG" in r.stdout and "读" in r.stdout and "save" not in r.stdout, "原因是读不出来（不是「没有权限保存」）")
        r = run_card(c, os.path.join(WORK, "data_h6b"), os.path.join(WORK, "dest_h6b"), "--via-store", "--no-analyze")
        check("先别格式化" in r.stdout, "导完切到新文件夹之后，「先别格式化存储卡」的提示还在")
    finally:
        os.chmod(badfile, 0o644)

print("H8. 连着读不出来停下了：没导进来的要按全部没导的算，不是只算试过的")
if ROOT_USER:
    print("  (root 跳过)")
else:
    c = mkcard("card_h8", {f"DCIM/100CANON/IMG_{i:04d}.JPG": rand(60_000) for i in range(1, 13)})
    locked = [os.path.join(c, f"DCIM/100CANON/IMG_{i:04d}.JPG") for i in range(1, 11)]
    for f in locked:
        os.chmod(f, 0)
    try:
        r = run_card(c, os.path.join(WORK, "data_h8"), os.path.join(WORK, "dest_h8"))
        check(r.returncode != 0 and "停下了" in r.stdout, "连续读不出来 → 停下")
        check("12 个文件没导进来" in r.stdout, "说的是 12 个没导进来（试了 8 个、后面 4 个没试）")
    finally:
        for f in locked:
            os.chmod(f, 0o644)

print("H7. 排队：第一张导入中又确认第二张；分析中点「停下分析并导入」")
if os.environ.get("CARD_REGRESSION_SKIP_QUEUE"):
    print("  (跳过)")
else:
    # 真能解码的 BMP（随机字节的「JPG」解不开，分析一眨眼就完，「停下分析并导入」那条路走不到）。
    def bmp(w, h):
        row = (w * 3 + 3) & ~3
        pixels = os.urandom(row * h)
        header = b"BM" + (54 + len(pixels)).to_bytes(4, "little") + b"\0\0\0\0" + (54).to_bytes(4, "little")
        info = (40).to_bytes(4, "little") + w.to_bytes(4, "little") + h.to_bytes(4, "little") + \
            (1).to_bytes(2, "little") + (24).to_bytes(2, "little") + b"\0" * 24
        return header + info + pixels
    c_a = mkcard("card_qa", {f"DCIM/100CANON/IMG_{i:04d}.BMP": bmp(1800, 1200) for i in range(1, 5)})
    c_b = mkcard("card_qb", {f"DCIM/100CANON/IMG_{i:04d}.BMP": bmp(1800, 1200) for i in range(1, 5)})
    r = subprocess.run([BIN, "--card-queue-selftest", c_a, c_b, "--dest", os.path.join(WORK, "dest_q")],
                       env=dict(os.environ, LABELGUI_DATA_DIR=os.path.join(WORK, "data_q")),
                       capture_output=True, text=True, timeout=600)
    print("    " + r.stdout.strip().replace("\n", "\n    "))
    check(r.returncode == 0 and "排队自检通过" in r.stdout, "两种情形都导全了，分析在最后跑完")

def run_card_env(card, data, dest, env_extra, *extra):
    env = dict(os.environ, LABELGUI_DATA_DIR=data, **env_extra)
    r = subprocess.run([BIN, "--ingest", card, *(["--dest", dest] if dest else []), *extra], env=env,
                       capture_output=True, text=True, timeout=300)
    print("    " + r.stdout.strip().replace("\n", "\n    "))
    if r.stderr.strip():
        print("    [stderr] " + r.stderr.strip()[:400])
    return r


def hidden(dest):
    return [f for f in os.listdir(dest) if f.startswith(".")] if os.path.isdir(dest) else []


NO_EXCL = {"LABELGUI_TEST_NO_RENAME_EXCL": "1"}
print("K1. 目标卷不支持 RENAME_EXCL（SMB / NFS / 部分 exFAT 回 ENOTSUP）：退回 lstat + 普通改名，照样全导进来")
k1_files = {"DCIM/100CANON/IMG_0001.CR3": rand(1 << 20), "DCIM/100CANON/IMG_0001.JPG": rand(300_000),
            "DCIM/100CANON/IMG_0002.CR3": rand(1 << 20), "DCIM/100CANON/IMG_0002.JPG": rand(300_000)}
c = mkcard("card_k1", k1_files)
d = os.path.join(WORK, "dest_k1")
r = run_card_env(c, os.path.join(WORK, "data_k1"), d, NO_EXCL)
check(r.returncode == 0 and listing(d) == sorted(os.path.basename(k) for k in k1_files), f"4 个文件都导了（{listing(d)}）")
check(all(sha(os.path.join(d, os.path.basename(k))) == hashlib.sha256(v).hexdigest() for k, v in k1_files.items()),
      "内容和卡上逐字节一致")
check(hidden(d) == [], f"没有残留的 .part（{hidden(d)}）")
PRETEND = "（测试：假装目标卷不支持 RENAME_EXCL）"


def fallbacks(stdout):
    """--ingest 打的「RENAME_EXCL 退路：N 次」（copyOne 真的走了 ENOTSUP 那条退路几次）。"""
    m = re.search(r"RENAME_EXCL 退路：(\d+) 次", stdout)
    return int(m.group(1)) if m else -1


check(PRETEND in r.stdout and fallbacks(r.stdout) == 4, f"开关真的生效：4 个文件都走了退路（{fallbacks(r.stdout)} 次）")

print("K2. 退路下，整张检查之后才冒出来的悬空符号链接：lstat 看得见，没被改名盖掉")
d = os.path.join(WORK, "dest_k2")
r = run_card_env(c, os.path.join(WORK, "data_k2"), d, NO_EXCL, "--plant-symlink-mid", "IMG_0001.JPG")
link = os.path.join(d, "IMG_0001.JPG")
check(os.path.islink(link) and os.readlink(link) == "nowhere-planted-by-test", "符号链接还是原来那个，没被盖掉")
check(r.returncode != 0 and "没覆盖" in r.stdout, "IMG_0001.JPG 报「已经有、没覆盖」，退出码非 0")
check(hidden(d) == [], f"没有残留的 .part（{hidden(d)}）")
check(PRETEND in r.stdout and fallbacks(r.stdout) >= 2, f"撞上链接的那个也是在退路里拦下的（退路 {fallbacks(r.stdout)} 次）")

print("K3. 计划之后冒出悬空的符号链接：整张跳过（RAW 也不导，不拆开），链接没动")
d = os.path.join(WORK, "dest_k3")
r = run_card_env(c, os.path.join(WORK, "data_k3"), d, {}, "--plant-symlink-after-plan", "IMG_0002.JPG")
check(listing(d) == ["IMG_0001.CR3", "IMG_0001.JPG", "IMG_0002.JPG"], f"IMG_0002 整张没导（{listing(d)}）")
check(os.path.islink(os.path.join(d, "IMG_0002.JPG")), "符号链接还在")
check(PRETEND not in r.stdout and fallbacks(r.stdout) == 0, f"对照：不设开关时一次退路都不走（{fallbacks(r.stdout)} 次）")

# ---------- RAW、JPG 分卡存：文件头（拍摄时间、SubSec、型号、机身序列号）认同一帧 ----------
import struct

# 8x8 灰色基线 JPEG（sips 生成、去掉了 APP 段），塞一段 EXIF 进去 ImageIO 就读得出文件头。
TINY_JPEG = bytes.fromhex(
    "ffd8ffc00011080008000803012200021101031101ffc4001f0000010501010101010100000000000000000102030405060708090a0b"
    "ffc400b5100002010303020403050504040000017d01020300041105122131410613516107227114328191a1082342b1c11552d1f024"
    "33627282090a161718191a25262728292a3435363738393a434445464748494a535455565758595a636465666768696a737475767778"
    "797a838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7d8d9"
    "dae1e2e3e4e5e6e7e8e9eaf1f2f3f4f5f6f7f8f9faffc4001f0100030101010101010101010000000000000102030405060708090a0b"
    "ffc400b51100020102040403040705040400010277000102031104052131061241510761711322328108144291a1b1c109233352f015"
    "6272d10a162434e125f11718191a262728292a35363738393a434445464748494a535455565758595a636465666768696a7374757677"
    "78797a82838485868788898a92939495969798999aa2a3a4a5a6a7a8a9aab2b3b4b5b6b7b8b9bac2c3c4c5c6c7c8c9cad2d3d4d5d6d7"
    "d8d9dae2e3e4e5e6e7e8e9eaf2f3f4f5f6f7f8f9faffdb0043000606060606060a06060a0e0a0a0a0e120e0e0e0e1217121212121217"
    "1c1717171717171c1c1c1c1c1c1c1c22222222222227272727272c2c2c2c2c2c2c2c2c2cffdb0043010707070b0a0b130a0a132e1f1a"
    "1f2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2effdd00"
    "040001ffda000c03010002110311003f0028a28a00ffd9")


def exif_tiff(model, when, subsec, serial, pixels=b"", side=0):
    """TIFF 块：IFD0（Make、Model、指向 EXIF）+ EXIF（DateTimeOriginal、SubSecTimeOriginal、BodySerialNumber）。
    给了 pixels（side×side 个字节）就是一张完整合法的基线 TIFF：IFD0 再带上 8 位灰度、不压缩的图像标签，
    StripOffsets 指向块尾的 pixels。"""
    def asc(v):
        return 2, v.encode() + b"\0"

    def num(typ, v):                                          # 3 = SHORT、4 = LONG，一个值、放在条目里
        return typ, struct.pack("<H" if typ == 3 else "<I", v)
    ifd0 = {0x010F: asc("SONY"), 0x0110: asc(model), 0x8769: num(4, 0)}
    if pixels:
        ifd0.update({0x00FE: num(4, 0), 0x0100: num(4, side), 0x0101: num(4, side), 0x0102: num(3, 8),
                     0x0103: num(3, 1), 0x0106: num(3, 1), 0x0111: num(4, 0), 0x0115: num(3, 1),
                     0x0116: num(4, side), 0x0117: num(4, len(pixels))})
    sub = {tag: asc(v) for tag, v in [(0x9003, when), (0x9291, subsec), (0xA431, serial)] if v is not None}
    exif_off = 8 + 2 + 12 * len(ifd0) + 4
    data_off = exif_off + 2 + 12 * len(sub) + 4
    padded = lambda v: len(v) + len(v) % 2
    blob_len = sum(padded(v) for _, v in list(ifd0.values()) + list(sub.values()) if len(v) > 4)
    ifd0[0x8769] = num(4, exif_off)
    if pixels:
        ifd0[0x0111] = num(4, data_off + blob_len)
    blobs = bytearray()

    def ifd(entries):
        out = struct.pack("<H", len(entries))
        for tag in sorted(entries):
            typ, val = entries[tag]
            count = len(val) if typ == 2 else 1
            if len(val) <= 4:
                out += struct.pack("<HHI", tag, typ, count) + val.ljust(4, b"\0")
            else:
                out += struct.pack("<HHII", tag, typ, count, data_off + len(blobs))
                blobs.extend(val + b"\0" * (len(val) % 2))
        return out + struct.pack("<I", 0)
    head = ifd(ifd0) + ifd(sub)
    return b"II" + struct.pack("<HI", 42, 8) + head + bytes(blobs) + pixels


def fake_arw(model, when, subsec, serial, side=64):
    """伪 RAW：一张完整合法的小 TIFF（64×64 灰度，像素随机 —— 每个文件内容都不一样）+ 上面那段 EXIF，后面不再接随机字节。
    以前是 TIFF 头 + EXIF + 30 万随机字节、没有图像标签：ImageIO 把它认成 Sony RAW（com.sony.arw-raw-image），
    读不读得出文件头要看那个系统的 RAW 插件（本机 macOS 26 读得出，CI 的 macOS 15 没验过）。这样的小 TIFF 本机
    认成 public.tiff、走普通的 TIFF 读取器；换个系统就算认成 RAW，拿到的也是一份结构完整的文件。"""
    return exif_tiff(model, when, subsec, serial, pixels=os.urandom(side * side), side=side)


def fake_jpg(model, when, subsec, serial, size=120_000):
    app1 = b"Exif\0\0" + exif_tiff(model, when, subsec, serial)
    head = TINY_JPEG[:2] + b"\xff\xe1" + struct.pack(">H", len(app1) + 2) + app1 + TINY_JPEG[2:]
    return head + os.urandom(size - len(head))


def describe_count(stdout, label):
    m = re.search(label + r" (\d+) 张", stdout)
    return int(m.group(1)) if m else 0


T1, T2 = "2026:10:01 09:30:00", "2026:10:01 09:31:07"
CAM1, CAM2 = "4012345", "4099999"


def raw_header_readable():
    """这台机器的 ImageIO 读不读得出伪 RAW 的文件头 —— 用 sips 问（也是 ImageIO），跟导卡代码无关。"""
    probe = os.path.join(WORK, "probe_header.ARW")
    with open(probe, "wb") as f:
        f.write(fake_arw("ILCE-7M4", T1, "123", CAM1))
    try:
        out = subprocess.run(["/usr/bin/sips", "-g", "format", "-g", "make", "-g", "model", probe],
                             capture_output=True, text=True, timeout=60).stdout
    except (OSError, subprocess.SubprocessError) as e:
        out = f"sips 跑不了：{e}"
    finally:
        os.remove(probe)
    shown = " · ".join(line.strip() for line in out.splitlines()[1:]) or out.strip()
    return "model: ILCE-7M4" in out, shown


# 读不出 = 这台机器 ImageIO 的事（导卡代码读不出文件头时走「改名、不硬配」那条安全的路）：M1 / M2 / M2t / M3 里
# 要靠 RAW 文件头配对的断言只打 SKIP、不算失败，另打一条 ::warning::（CI 摘要页看得到）。读得出、导卡却没配上 ——
# 那是导卡代码的毛病，照常算失败。
RAW_HEADER_OK, raw_probe = raw_header_readable()
print(f"（ImageIO 读伪 RAW 的文件头：{'读得出' if RAW_HEADER_OK else '读不出'} —— sips：{raw_probe}）")
if not RAW_HEADER_OK:
    print("::warning::存储卡导入回归：这台机器的 ImageIO 读不出伪 RAW 的文件头，M1/M2/M2t/M3 里靠 RAW 文件头配对的断言跳过了")
raw_skipped = []


def check_raw(cond, msg):
    """要从 RAW 文件头读出身份才成立的断言：ImageIO 读不出伪 RAW 时只打 SKIP。"""
    if RAW_HEADER_OK:
        check(cond, msg)
        return
    print(("  ok   " if cond else "  SKIP ") + msg + "（要读 RAW 文件头，这台机器的 ImageIO 读不出）")
    if not cond:
        raw_skipped.append(msg)


def same_bytes(a, b):
    return os.path.isfile(a) and os.path.isfile(b) and sha(a) == sha(b)


print("M1. RAW、JPG 分卡存：卡 A 只有 RAW、卡 B 只有同名 JPG，文件头一致 → 补成一对、不改名；旁边 LR 的 .xmp 不挡")
card_a = mkcard("card_m_a", {"DCIM/100MSDCF/DSC00001.ARW": fake_arw("ILCE-7M4", T1, "123", CAM1),
                             "DCIM/100MSDCF/DSC00002.ARW": fake_arw("ILCE-7M4", T2, "045", CAM1)})
card_b = mkcard("card_m_b", {"DCIM/100MSDCF/DSC00001.JPG": fake_jpg("ILCE-7M4", T1, "123", CAM1),
                             "DCIM/100MSDCF/DSC00002.JPG": fake_jpg("ILCE-7M4", T2, "045", CAM1)})
d = os.path.join(WORK, "dest_m1")
data_m = os.path.join(WORK, "data_m1")
r = run_card(card_a, data_m, d)
check(r.returncode == 0 and listing(d) == ["DSC00001.ARW", "DSC00002.ARW"], f"卡 A 的 RAW 导进来了（{listing(d)}）")
open(os.path.join(d, "DSC00002.xmp"), "w").write("<x:xmpmeta/>")          # Lightroom 给 RAW 写的
r = run_card(card_b, data_m, d, "--plan-only")
check_raw(describe_count(r.stdout, "补成一对") == 2 and "改名 0 张" in r.stdout, "计划：补成一对 2 张、改名 0 张")
r = run_card(card_b, data_m, d)
check_raw(r.returncode == 0 and listing(d) == ["DSC00001.ARW", "DSC00001.JPG", "DSC00002.ARW", "DSC00002.JPG", "DSC00002.xmp"],
          f"JPG 用原名补在 RAW 旁边（{listing(d)}）")
check_raw(same_bytes(os.path.join(d, "DSC00001.JPG"), os.path.join(card_b, "DCIM/100MSDCF/DSC00001.JPG")), "补进来的就是卡 B 的 JPG")
check_raw("改名导入了" not in r.stdout and "导入提醒" not in r.stdout, "导完的摘要、提醒里都没有改名")
r = run_card(card_b, data_m, d, "--reimport")
check_raw("要导入：没有" in r.stdout and "目标里已有 2 张" in r.stdout, "再导一次卡 B（勾重导）：都认出来、不多出 _2")

print("M2. 反例：目标里已经有同名的别的 JPG（同类）→ 照旧改名；序列号读不到 → 照旧改名（认不准，确认框照实说）；摘要、提醒都说改了名")
card_c = mkcard("card_m_c", {"DCIM/100MSDCF/DSC00001.JPG": fake_jpg("ILCE-7M4", "2026:10:02 18:00:00", "123", CAM1)})
r = run_card(card_c, data_m, d)
check_raw(same_bytes(os.path.join(d, "DSC00001_2.JPG"), os.path.join(card_c, "DCIM/100MSDCF/DSC00001.JPG")),
          f"目标里已有同名的别的 JPG → 改名 DSC00001_2.JPG（{listing(d)}）")
check_raw(same_bytes(os.path.join(d, "DSC00001.JPG"), os.path.join(card_b, "DCIM/100MSDCF/DSC00001.JPG")), "原来那对没被动")
check_raw("改名导入了（如 DSC00001_2）" in r.stdout, "导完的摘要里说了改名")
notice = [l for l in r.stdout.splitlines() if l.startswith("导入提醒：")]
check(len(notice) == 1 and "改名导入了" in notice[0] and "先别格式化" not in notice[0], f"提醒里说了改名、没叫人先别格式化（{notice}）")
d2 = os.path.join(WORK, "dest_m2")
card_ns_a = mkcard("card_m_nsa", {"DCIM/100MSDCF/DSC00005.ARW": fake_arw("ILCE-7M4", T1, "123", None)})
card_ns_b = mkcard("card_m_nsb", {"DCIM/100MSDCF/DSC00005.JPG": fake_jpg("ILCE-7M4", T1, "123", None)})
run_card(card_ns_a, os.path.join(WORK, "data_m2"), d2)
r = run_card(card_ns_b, os.path.join(WORK, "data_m2"), d2)
check(listing(d2) == ["DSC00005.ARW", "DSC00005_2.JPG"], f"序列号读不到 → 改名、不硬配（{listing(d2)}）")
check(describe_count(r.stdout, "认不准没配") == 1, "计划里数出 1 张认不准没配")

print("M2t. 反例：目标里只有 RAW，同型号、同机身序列号的 JPG 只差拍摄时间 / 只差 SubSec（同号机身转了一圈、格式化后编号重置）→ 不配、改名")
d_t = os.path.join(WORK, "dest_m2t")
data_t = os.path.join(WORK, "data_m2t")
raw_t = mkcard("card_m2t_r", {"DCIM/100MSDCF/DSC00007.ARW": fake_arw("ILCE-7M4", T1, "123", CAM1),
                              "DCIM/100MSDCF/DSC00008.ARW": fake_arw("ILCE-7M4", T1, "123", CAM1)})
jpg_t = mkcard("card_m2t_j", {"DCIM/100MSDCF/DSC00007.JPG": fake_jpg("ILCE-7M4", "2026:10:02 18:00:00", "123", CAM1),
                              "DCIM/100MSDCF/DSC00008.JPG": fake_jpg("ILCE-7M4", T1, "124", CAM1)})
run_card(raw_t, data_t, d_t)
r = run_card(jpg_t, data_t, d_t, "--plan-only")
check_raw(describe_count(r.stdout, "补成一对") == 0 and describe_count(r.stdout, "认不准没配") == 0 and "改名 2 张" in r.stdout,
          "计划：补成一对 0 张（文件头都读得到、只是时间 / SubSec 对不上，不算认不准）、改名 2 张")
r = run_card(jpg_t, data_t, d_t)
check(listing(d_t) == ["DSC00007.ARW", "DSC00007_2.JPG", "DSC00008.ARW", "DSC00008_2.JPG"],
      f"只差时间的、只差 SubSec 的都改名导入，没和 RAW 拼成一张（{listing(d_t)}）")

print("M2b. 只改了名的提醒不挤掉前面「先别格式化」那条：横幅最多 3 条，超了先扔纯信息的")
d_m2b = os.path.join(WORK, "dest_m2b")
os.makedirs(d_m2b)
open(os.path.join(d_m2b, "DSC00001.JPG"), "wb").write(rand(70_000))          # 目标里同名的别的照片 → 改名
card_m2b = mkcard("card_m2b", {"DCIM/100MSDCF/DSC00001.JPG": rand(80_000)})
problem = "存储卡「CARD1」：备份没写全：3 个文件没备份到 T7 › 备份（备份盘满了） —— 先别格式化存储卡"
info_old = "12 张导到了 ~/A/20261103，还没打开、没分析 —— 用文件夹菜单「选择文件夹…」打开它"
info_new = "存储卡「CARD3」：2 张和目标里别的照片重名，改名导入了（如 IMG_0001_2）"
r = run_card(card_m2b, os.path.join(WORK, "data_m2b"), d_m2b, "--via-store", "--no-analyze",
             "--preload-notice", problem, "--preload-notice", info_old, "--preload-notice", info_new)
check("改名导入了（如 DSC00001_2）" in r.stdout and problem in r.stdout,
      "这张卡的改名提醒进来了，前面那条「先别格式化」还在")
check(info_old not in r.stdout and info_new in r.stdout, "挤掉的是最早的纯信息那条")

print("M3. 两台同号机身（防的就是把它们拼成一张）：各自的 JPG 找到各自的 RAW")
d3 = os.path.join(WORK, "dest_m3")
data_m3 = os.path.join(WORK, "data_m3")
cam1_raw = mkcard("card_m3_r1", {"DCIM/100MSDCF/DSC00009.ARW": fake_arw("ILCE-7M4", T1, "500", CAM1)})
cam2_raw = mkcard("card_m3_r2", {"DCIM/100MSDCF/DSC00009.ARW": fake_arw("ILCE-7M4", T1, "500", CAM2)})
cam1_jpg = mkcard("card_m3_j1", {"DCIM/100MSDCF/DSC00009.JPG": fake_jpg("ILCE-7M4", T1, "500", CAM1)})
cam2_jpg = mkcard("card_m3_j2", {"DCIM/100MSDCF/DSC00009.JPG": fake_jpg("ILCE-7M4", T1, "500", CAM2)})
for card in (cam1_raw, cam2_raw, cam2_jpg, cam1_jpg):
    run_card(card, data_m3, d3)
check_raw(listing(d3) == ["DSC00009.ARW", "DSC00009.JPG", "DSC00009_2.ARW", "DSC00009_2.JPG"], f"两对各归各（{listing(d3)}）")
pairs_m3 = {"DSC00009.ARW": cam1_raw, "DSC00009.JPG": cam1_jpg, "DSC00009_2.ARW": cam2_raw, "DSC00009_2.JPG": cam2_jpg}
check_raw(all(same_bytes(os.path.join(d3, k), os.path.join(v, "DCIM/100MSDCF/" + k.replace("_2", ""))) for k, v in pairs_m3.items()),
          "机身 1 的 JPG 配机身 1 的 RAW、机身 2 的配机身 2 的（逐字节核对）")

# ---------- 导到哪：导入根目录可以改（外接盘），盘不在时明说、绝不落回系统盘 ----------
TODAY = time.strftime("%Y%m%d")
rcard = mkcard("card_r", {"DCIM/100CANON/IMG_0001.CR3": rand(400_000), "DCIM/100CANON/IMG_0001.JPG": rand(100_000)})
RFILES = ["IMG_0001.CR3", "IMG_0001.JPG"]


def ingest_to(data, *extra):
    return run_card_env(rcard, data, None, {}, *extra)


print("R1. 记住的导入根目录：照旧在里面按今天建 yyyyMMdd")
root1 = os.path.join(WORK, "root_r1")
os.makedirs(root1)
r = ingest_to(os.path.join(WORK, "data_r1"), "--dest-root", root1)
check(r.returncode == 0 and listing(os.path.join(root1, TODAY)) == RFILES, f"导进了 root_r1/{TODAY}（{listing(os.path.join(root1, TODAY))}）")

print("R2. 外接盘没插上 / 文件夹没了 / 没给目标：不导、明说，不往别处落")
r = ingest_to(os.path.join(WORK, "data_r2"), "--dest-root", "/Volumes/NoSuchDisk_K/照片")
check(r.returncode == 3 and "「NoSuchDisk_K」" in r.stdout and "没插上" in r.stdout, "盘没插上：说出盘名、退出码 3")
check(not os.path.exists("/Volumes/NoSuchDisk_K"), "没在 /Volumes 下建出文件夹")
gone = os.path.join(WORK, "root_gone")
r = ingest_to(os.path.join(WORK, "data_r2"), "--dest-root", gone)
check(r.returncode == 3 and "不在了" in r.stdout and not os.path.exists(gone), "文件夹没了：说「不在了」、没重新建出来")
r = ingest_to(os.path.join(WORK, "data_r2"), "--use-saved-settings")
check(r.returncode == 2, "没记导入位置（= 图片）又没给 --dest：拒绝跑，退出码 2")

print("R3. 记住的位置跟着书签走：根目录改了名照样找得到")
root3 = os.path.join(WORK, "root_r3")
os.makedirs(root3)
data_r3 = os.path.join(WORK, "data_r3")
r = ingest_to(data_r3, "--dest-root", root3, "--save-settings", "--plan-only")
saved = json.load(open(os.path.join(data_r3, "card_import_settings.json")))
check(r.returncode == 0 and saved["root"]["path"].endswith("root_r3") and saved["root"].get("bookmark"), "设置里记了路径和书签")
os.rename(root3, root3 + "_改名")
r = ingest_to(data_r3, "--use-saved-settings")
check(r.returncode == 0 and listing(os.path.join(root3 + "_改名", TODAY)) == RFILES, "导进了改名后的文件夹")
check(not os.path.exists(root3), "没在旧路径上重新建出文件夹")

print("R3b. 记住的导入 / 备份根目录被删掉（挪进废纸篓）：书签会跟进废纸篓 —— 不算还在，说「不在了」、哪儿都不写")
fake_trash = os.path.join(WORK, ".Trash")          # 和 ~/.Trash、/Volumes/X/.Trashes/501 一样认路径里的 .Trash
os.makedirs(fake_trash)
root3t = os.path.join(WORK, "root_r3t")
os.makedirs(root3t)
data_r3t = os.path.join(WORK, "data_r3t")
ingest_to(data_r3t, "--dest-root", root3t, "--save-settings", "--plan-only")
trashed = os.path.join(fake_trash, "root_r3t")
os.rename(root3t, trashed)
r = ingest_to(data_r3t, "--use-saved-settings")
check(r.returncode == 3 and "不在了" in r.stdout, "导入根目录在废纸篓里：退出码 3、说「不在了」")
check(listing(trashed) == [] and not os.path.exists(root3t), f"废纸篓里那个没写东西、旧路径没重建（{listing(trashed)}）")
os.makedirs(root3t)                                  # 用户在原来的地方重新建了一个同名文件夹：导进新建的那个
r = ingest_to(data_r3t, "--use-saved-settings")
check(r.returncode == 0 and listing(os.path.join(root3t, TODAY)) == RFILES and listing(trashed) == [],
      f"原路径上新建的同名文件夹：导进它，不进废纸篓（{listing(os.path.join(root3t, TODAY))}）")
root3u, broot3u = os.path.join(WORK, "root_r3u"), os.path.join(WORK, "backup_r3u")
os.makedirs(root3u)
os.makedirs(broot3u)
data_r3u = os.path.join(WORK, "data_r3u")
ingest_to(data_r3u, "--dest-root", root3u, "--backup", broot3u, "--save-settings", "--plan-only")
trashed_b = os.path.join(fake_trash, "backup_r3u")
os.rename(broot3u, trashed_b)
r = ingest_to(data_r3u, "--use-saved-settings")
check(r.returncode == 3 and "备份位置有问题" in r.stdout and "不在了" in r.stdout, "备份根目录在废纸篓里：退出码 3、说备份位置「不在了」")
check(listing(root3u) == [] and listing(trashed_b) == [], f"导入位置、废纸篓里的备份都没写（{listing(root3u)} / {listing(trashed_b)}）")

print("R4. 路径上有文件夹、但不在记住的那块盘上（/Volumes/T7 没挂时系统盘上同名的空文件夹）：不算，不导")
root4 = os.path.join(WORK, "root_r4")
os.makedirs(root4)
data_r4 = os.path.join(WORK, "data_r4")
ingest_to(data_r4, "--dest-root", root4, "--save-settings", "--plan-only")
settings_path = os.path.join(data_r4, "card_import_settings.json")
saved = json.load(open(settings_path))
saved["root"]["volumeUUID"] = "00000000-0000-0000-0000-00000000C0DE"
saved["root"]["volumeName"] = "T7"
json.dump(saved, open(settings_path, "w"))
r = ingest_to(data_r4, "--use-saved-settings")
check(r.returncode == 3 and "「T7」" in r.stdout and "没插上" in r.stdout, "说「T7」没插上、退出码 3")
check(listing(root4) == [], f"那个文件夹里什么都没写（{listing(root4)}）")

print("R4b. 拿不到卷 UUID 的盘（很多网络共享）：靠挂载点认 —— 共享断了、/Volumes/photo 留下系统盘上的空文件夹（落回了系统盘），不算，不导")
root4b = os.path.join(WORK, "root_r4b")
os.makedirs(root4b)
data_r4b = os.path.join(WORK, "data_r4b")
ingest_to(data_r4b, "--dest-root", root4b, "--save-settings", "--plan-only")
settings_path = os.path.join(data_r4b, "card_import_settings.json")
saved = json.load(open(settings_path))
check(bool(saved["root"].get("volumePath")), f"设置里记了那块盘的挂载点（{saved['root'].get('volumePath')}）")
saved["root"].pop("volumeUUID", None)                    # 像 SMB 共享那样拿不到 UUID，挂载点照实记着
json.dump(saved, open(settings_path, "w"))
r = ingest_to(data_r4b, "--use-saved-settings", "--plan-only")
check(r.returncode == 0 and f"root_r4b/{TODAY}" in r.stdout, "没有 UUID、挂载点对得上：照常出计划")
legacy = dict(saved["root"])
legacy.pop("volumePath", None)                           # 以前的设置没记挂载点、文件夹也不在 /Volumes 下
json.dump(dict(saved, root=legacy), open(settings_path, "w"))
r = ingest_to(data_r4b, "--use-saved-settings", "--plan-only")
check(r.returncode == 0 and f"root_r4b/{TODAY}" in r.stdout, "以前的设置（没记挂载点）、文件夹在系统盘上：照常出计划")
saved["root"]["volumePath"] = "/Volumes/NoSuchDisk_K"   # 记的是那个共享，现在路径上的文件夹在系统盘上
saved["root"]["volumeName"] = "photo"
json.dump(saved, open(settings_path, "w"))
r = ingest_to(data_r4b, "--use-saved-settings")
check(r.returncode == 3 and "「photo」" in r.stdout and "没插上" in r.stdout, "落回了系统盘：说「photo」没插上、退出码 3")
check(listing(root4b) == [], f"那个文件夹里什么都没写（{listing(root4b)}）")

print("R5. 这次导进一个已有的文件夹（追加到已有场次）：不建日期子文件夹；文件夹不在就不导")
exist5 = os.path.join(WORK, "已有场次_r5")
os.makedirs(exist5)
open(os.path.join(exist5, "DSC_0001.JPG"), "wb").write(rand(5000))
r = ingest_to(os.path.join(WORK, "data_r5"), "--into-existing", exist5)
check(r.returncode == 0 and listing(exist5) == sorted(RFILES + ["DSC_0001.JPG"]), f"直接放进已有文件夹（{listing(exist5)}）")
r = ingest_to(os.path.join(WORK, "data_r5b"), "--into-existing", os.path.join(WORK, "没有这个"))
check(r.returncode == 3 and not os.path.exists(os.path.join(WORK, "没有这个")), "不在的文件夹：不导、不建")

print("R6. 确认之后导入根目录被拔掉（挪走）：停下、不在原路径上重建（不会落到系统盘）")
root6 = os.path.join(WORK, "root_r6")
os.makedirs(root6)
r = ingest_to(os.path.join(WORK, "data_r6"), "--dest-root", root6, "--rename-after-plan", root6)
check(r.returncode != 0 and "不见了" in r.stdout, "说导入位置不见了")
check(not os.path.exists(root6) and listing(root6 + ".moved") == [], "原路径没重建，挪走的那个里也没写东西")

print("R6b. 确认之后那块盘换了（排队时拔了、共享断了，原路径上留下系统盘上的空文件夹）：开始导之前再核对卷，不导")
root6b = os.path.join(WORK, "root_r6b")
os.makedirs(root6b)
r = ingest_to(os.path.join(WORK, "data_r6b"), "--dest-root", root6b, "--pretend-volume-changed")
check(r.returncode != 0 and "不在原来那块盘上" in r.stdout and listing(root6b) == [], f"直接导：不导、说不在原来那块盘上（{listing(root6b)}）")
r = ingest_to(os.path.join(WORK, "data_r6b2"), "--dest-root", root6b, "--pretend-volume-changed", "--via-store", "--no-analyze")
check("不在原来那块盘上" in r.stdout and "先别格式化" in r.stdout and listing(root6b) == [],
      "走界面那条（开始时重做计划）：带着确认时的卷身份，照样拦住、提醒先别格式化")
root6c, broot6c = os.path.join(WORK, "root_r6c"), os.path.join(WORK, "backup_r6c")
os.makedirs(root6c)
os.makedirs(broot6c)
r = ingest_to(os.path.join(WORK, "data_r6c"), "--dest-root", root6c, "--backup", broot6c, "--pretend-backup-volume-changed")
check(listing(os.path.join(root6c, TODAY)) == RFILES and listing(broot6c) == [] and r.returncode != 0
      and "不在原来那块盘上" in r.stdout and "先别格式化" in r.stdout, "备份盘换了：主目标照常导完，备份没写、叫人先别格式化")
root6e, broot6e = os.path.join(WORK, "root_r6e"), os.path.join(WORK, "backup_r6e")
os.makedirs(root6e)
os.makedirs(broot6e)
r = ingest_to(os.path.join(WORK, "data_r6e"), "--dest-root", root6e, "--backup", broot6e, "--pretend-backup-volume-changed",
              "--via-store", "--no-analyze")
check(listing(os.path.join(root6e, TODAY)) == RFILES and listing(broot6e) == []
      and "不在原来那块盘上" in r.stdout and "先别格式化" in r.stdout,
      f"备份盘换了、走界面那条：重做的计划也带着备份根目录确认时的卷身份（备份里 {listing(broot6e)}）")
root6d = os.path.join(WORK, "root_r6d")
os.makedirs(root6d)
r = ingest_to(os.path.join(WORK, "data_r6d"), "--dest-root", root6d, "--via-store", "--no-analyze")
check("不在原来那块盘上" not in r.stdout and listing(os.path.join(root6d, TODAY)) == RFILES,
      f"对照：盘没换时走界面那条照常导（{listing(os.path.join(root6d, TODAY))}）")

print("R7. 以前导到的文件夹在一块现在没插上的盘上：说「盘没插上」，不说「文件夹不在了」")
small = rand(50_000)
c7 = mkcard("card_r7", {"DCIM/100CANON/IMG_0700.JPG": small})
fp = hashlib.sha256(small).hexdigest()[:32]
data_r7 = os.path.join(WORK, "data_r7")
os.makedirs(data_r7)
json.dump({"version": 1, "entries": {f"IMG_0700.JPG|{len(small)}|{fp}":
          {"dest": "/Volumes/NoSuchDisk_K/照片/20261001/IMG_0700.JPG", "at": "2026-10-01T09:30:00Z"}}},
          open(os.path.join(data_r7, "import_ledger.json"), "w"))
r = run_card(c7, data_r7, os.path.join(WORK, "dest_r7"), "--plan-only")
check("以前导入过 1 张" in r.stdout and "「NoSuchDisk_K」没插上" in r.stdout and "已经不在了" not in r.stdout,
      "以前导入过 1 张、那块盘没插上")

print("R8. 真的 exFAT 盘（只在 CI 里跑：CARD_REGRESSION_EXFAT=1；别在自己电脑上挂映像）")
if os.environ.get("CARD_REGRESSION_EXFAT") != "1":
    print("  (跳过：没设 CARD_REGRESSION_EXFAT=1)")
else:
    img = os.path.join(WORK, "exfat.sparseimage")
    mnt = os.path.join(WORK, "exfat_mnt")
    os.makedirs(mnt)
    # 映像里不放 DCIM（插卡检测要根目录有 DCIM 才当成存储卡）；-nobrowse 不在访达里出现。
    # 要比 1 GB 余量大（导完那块盘至少还得剩 1 GB：64 MB 的映像永远「空间不够」，这一段从来跑不通 —— 审查发现）；
    # SPARSE 只占实际写进去的那点地方。文件名得带 .sparseimage，不带的话 hdiutil 自己补上，attach 就找不到了。
    subprocess.run(["hdiutil", "create", "-size", "2g", "-type", "SPARSE", "-fs", "ExFAT", "-volname", "KEXFAT", img],
                   check=True, capture_output=True)
    subprocess.run(["hdiutil", "attach", img, "-nobrowse", "-mountpoint", mnt], check=True, capture_output=True)
    try:
        r = ingest_to(os.path.join(WORK, "data_r8"), "--dest-root", mnt, "--plan-only")
        check(r.returncode == 0 and "空间够" in r.stdout, "exFAT 上空间查得出来（不是 0、不是查不到）")
        r = ingest_to(os.path.join(WORK, "data_r8"), "--dest-root", mnt)
        got = os.path.join(mnt, TODAY)
        check(r.returncode == 0 and listing(got) == RFILES, f"exFAT 上照样全导进来（{listing(got)}）")
        check(all(sha(os.path.join(got, f)) == sha(os.path.join(rcard, "DCIM/100CANON", f)) for f in RFILES), "内容逐字节一致")
        check(hidden(got) == [] or all(f.startswith("._") for f in hidden(got)), f"没有残留的 .part（{hidden(got)}）")
    finally:
        subprocess.run(["hdiutil", "detach", mnt, "-force"], capture_output=True)

# ---------- 第二份备份：主目标校验过以后从主目标再写一份到备份盘；备份出问题只停备份、照实报 ----------
bfiles = {"DCIM/100CANON/IMG_0001.CR3": rand(500_000), "DCIM/100CANON/IMG_0001.JPG": rand(120_000),
          "DCIM/100CANON/IMG_0002.CR3": rand(500_000), "DCIM/100CANON/IMG_0002.JPG": rand(120_000)}
bcard = mkcard("card_b", bfiles)
BNAMES = sorted(os.path.basename(k) for k in bfiles)


def same_as_card(folder, names=None):
    return all(sha(os.path.join(folder, n)) == hashlib.sha256(bfiles["DCIM/100CANON/" + n]).hexdigest()
               for n in (names or BNAMES))


def ledger_dests(data):
    path = os.path.join(data, "import_ledger.json")
    return [v["dest"] for v in json.load(open(path))["entries"].values()] if os.path.exists(path) else []


print("B1. 开着备份：两份都逐字节一致，账本照旧只记主目标，哪边都没有残留的 .part")
d, broot = os.path.join(WORK, "dest_b1"), os.path.join(WORK, "backup_b1")
os.makedirs(broot)
data_b1 = os.path.join(WORK, "data_b1")
r = run_card_env(bcard, data_b1, d, {}, "--backup", broot)
bdest = os.path.join(broot, "dest_b1")
check(r.returncode == 0 and listing(d) == BNAMES and listing(bdest) == BNAMES, f"主目标、备份都是 4 个（{listing(d)} / {listing(bdest)}）")
check(same_as_card(d) and same_as_card(bdest), "两份内容都和卡上一样")
check(hidden(d) == [] and hidden(bdest) == [], "没有残留的 .part")
dests = ledger_dests(data_b1)
check(len(dests) == 4 and all(x.startswith(os.path.realpath(d)) or x.startswith(d) for x in dests), f"账本只记主目标（{dests[:1]}…）")
check("另备份 4 个文件" in r.stdout and "导入提醒" not in r.stdout, "摘要说另备份了 4 个，没有提醒")

print("B1b. 走界面那条路（重做计划 → 复制 → 打开）：照样两份")
d, broot = os.path.join(WORK, "dest_b1b"), os.path.join(WORK, "backup_b1b")
os.makedirs(broot)
r = run_card_env(bcard, os.path.join(WORK, "data_b1b"), d, {}, "--backup", broot, "--via-store", "--no-analyze")
check(listing(d) == BNAMES and listing(os.path.join(broot, "dest_b1b")) == BNAMES and same_as_card(os.path.join(broot, "dest_b1b")),
      "主目标、备份都齐了")
check("另备份 4 个文件" in r.stdout and "导入提醒" not in r.stdout, "顶栏摘要说另备份了 4 个，没有提醒")

print("B2. 备份里同名的是别的文件：两边一起换一个都空着的名字，备份里那个不动")
d, broot = os.path.join(WORK, "dest_b2"), os.path.join(WORK, "backup_b2")
os.makedirs(os.path.join(broot, "dest_b2"))
planted_b2 = os.path.join(broot, "dest_b2", "IMG_0001.CR3")
open(planted_b2, "wb").write(rand(7000))
planted_sha = sha(planted_b2)
r = run_card_env(bcard, os.path.join(WORK, "data_b2"), d, {}, "--backup", broot)
want_b2 = ["IMG_0001_2.CR3", "IMG_0001_2.JPG", "IMG_0002.CR3", "IMG_0002.JPG"]
check(r.returncode == 0 and listing(d) == want_b2, f"主目标里 IMG_0001 也改成了 _2，两边名字一样（{listing(d)}）")
check(listing(os.path.join(broot, "dest_b2")) == sorted(want_b2 + ["IMG_0001.CR3"]) and sha(planted_b2) == planted_sha,
      "备份里原来那个没动，新的用 _2")

print("B3. 备份盘中途写满：主目标照样导完，备份停下、照实报，叫人先别格式化")
d, broot = os.path.join(WORK, "dest_b3"), os.path.join(WORK, "backup_b3")
os.makedirs(broot)
data_b3 = os.path.join(WORK, "data_b3")
r = run_card_env(bcard, data_b3, d, {}, "--backup", broot, "--backup-full-at", "2")
check(listing(d) == BNAMES and same_as_card(d), "主目标 4 个都导进来了")
check(len(listing(os.path.join(broot, "dest_b3"))) == 1 and hidden(os.path.join(broot, "dest_b3")) == [], "备份里只有满之前那 1 个，没有 .part")
check(r.returncode != 0 and "备份没写全" in r.stdout and "先别格式化" in r.stdout and "备份盘满了" in r.stdout,
      "退出码非 0，提醒说备份没写全（备份盘满了）、先别格式化")
check("导进同一个文件夹「" in r.stdout and "dest_b3」" in r.stdout, "补备份的指引写出了要导回的那个文件夹")

print("B4. 补备份：再插一次、勾重导 → 主目标里的不重复复制，只从主目标补到备份")
r = run_card_env(bcard, data_b3, d, {}, "--backup", broot, "--reimport")
check(r.returncode == 0 and "目标里已有 2 张" in r.stdout and "补备份 3 个" in r.stdout, "计划：目标里已有 2 张、补备份 3 个")
check(listing(d) == BNAMES and listing(os.path.join(broot, "dest_b3")) == BNAMES and same_as_card(os.path.join(broot, "dest_b3")),
      "主目标没多出 _2，备份补齐、逐字节一致")

print("B5. 备份盘中途被拔：主目标照样导完，不在原路径上重建备份文件夹")
d, broot = os.path.join(WORK, "dest_b5"), os.path.join(WORK, "backup_b5")
os.makedirs(broot)
r = run_card_env(bcard, os.path.join(WORK, "data_b5"), d, {}, "--backup", broot, "--unplug-backup-after", "1")
check(listing(d) == BNAMES and same_as_card(d), "主目标 4 个都导进来了")
check(not os.path.exists(broot) and r.returncode != 0 and "备份盘找不到了" in r.stdout, "说备份盘找不到了，原路径没重建")

print("B6. 备份盘没插上 / 和导入位置是同一个地方：不导（开着备份的人以为有两份）")
d = os.path.join(WORK, "dest_b6")
r = run_card_env(bcard, os.path.join(WORK, "data_b6"), d, {}, "--backup", "/Volumes/NoSuchDisk_K/备份")
check(r.returncode == 3 and "备份位置有问题" in r.stdout and "没插上" in r.stdout and not os.path.exists(d), "备份盘没插上：退出码 3、主目标也没写")
root_b6 = os.path.join(WORK, "root_b6")
os.makedirs(root_b6)
r = run_card_env(bcard, os.path.join(WORK, "data_b6"), None, {}, "--dest-root", root_b6, "--backup", root_b6)
check(r.returncode == 3 and "同一个地方" in r.stdout and listing(root_b6) == [], "备份位置就是导入位置：拒绝")

print("B7. 确认框自己那条路（CardImportCenter.replan，后台找目标 / 备份位置再出计划）：说不通的不出计划")


def card_ui(*extra):
    env = dict(os.environ, LABELGUI_DATA_DIR=os.path.join(WORK, "data_b7"))
    png = os.path.join(WORK, "card_ui_b7.png")
    r = subprocess.run([BIN, "--card-ui", bcard, png, "--via-replan", *extra], env=env,
                       capture_output=True, text=True, timeout=120)
    print("    " + r.stdout.strip().replace("\n", "\n    "))
    return r


root_b7, broot_b7 = os.path.join(WORK, "root_b7"), os.path.join(WORK, "backup_b7")
os.makedirs(root_b7)
os.makedirs(broot_b7)
r = card_ui("--dest-root", root_b7, "--backup", broot_b7)
check(r.returncode == 0 and "要导入：2 张" in r.stdout and f"root_b7/{TODAY}" in r.stdout and "备份：" in r.stdout,
      "导入位置、备份都在：出了计划（2 张，带备份）")
r = card_ui("--dest-root", "/Volumes/NoSuchDisk_K/照片")
check(r.returncode == 0 and "导入位置有问题" in r.stdout and "要导入" not in r.stdout, "导入位置的盘没插上：不出计划，说清楚")
r = card_ui("--dest-root", root_b7, "--backup", "/Volumes/NoSuchDisk_K/备份")
check(r.returncode == 0 and "备份位置有问题" in r.stdout and "要导入" not in r.stdout, "备份盘没插上：不出计划，说清楚")
check(listing(root_b7) == [] and listing(broot_b7) == [], "确认框读卡不往任何地方写")

print("B8. 开着备份、取消落在一张照片最后那个文件的备份上：那个文件不记账本，再插一次（不勾重导）就从主目标补上备份")
d, broot = os.path.join(WORK, "dest_b8"), os.path.join(WORK, "backup_b8")
os.makedirs(broot)
data_b8 = os.path.join(WORK, "data_b8")
bdest = os.path.join(broot, "dest_b8")
# 字节按主目标、备份一起数：IMG_0001.CR3 50 万 + 它的备份 50 万 + IMG_0001.JPG 12 万 = 112 万，再多一个字节就落在 JPG 的备份上。
r = run_card_env(bcard, data_b8, d, {}, "--backup", broot, "--serial", "--cancel-at-bytes", str(1_120_001))
check("已取消导入" in r.stdout and listing(d) == ["IMG_0001.CR3", "IMG_0001.JPG"] and listing(bdest) == ["IMG_0001.CR3"],
      f"取消时 JPG 主目标那份写成了、备份没写成（{listing(d)} / {listing(bdest)}）")
check(hidden(d) == [] and hidden(bdest) == [], "两边都没有残留的 .part")
dests_b8 = ledger_dests(data_b8)
check(len(dests_b8) == 1 and dests_b8[0].endswith("IMG_0001.CR3"), f"账本只记了两份都写成的 IMG_0001.CR3（{[os.path.basename(x) for x in dests_b8]}）")
r = run_card_env(bcard, data_b8, d, {}, "--backup", broot, "--plan-only")
check("补备份 1 个" in r.stdout and "要导入：1 张" in r.stdout, "再插一次：从主目标补备份 1 个（IMG_0001.JPG）、导剩下的 1 张")
# 这次取消落在补备份那一步（IMG_0002 两份 124 万字节之后）：补备份的那个也不该先记进账本。
r = run_card_env(bcard, data_b8, d, {}, "--backup", broot, "--serial", "--cancel-at-bytes", str(1_240_001))
check("已取消导入" in r.stdout and "IMG_0001.JPG" not in listing(bdest) and len(listing(bdest)) == 3,
      f"取消落在补备份上：IMG_0002 两份都齐，IMG_0001.JPG 的备份没写成（{listing(bdest)}）")
check(not any(x.endswith("IMG_0001.JPG") for x in ledger_dests(data_b8)), "补备份没写成的 IMG_0001.JPG 还是没记账本")
r = run_card_env(bcard, data_b8, d, {}, "--backup", broot)
check(r.returncode == 0 and listing(d) == BNAMES and listing(bdest) == BNAMES and same_as_card(bdest),
      f"两份都齐了、逐字节一致（{listing(bdest)}）")

print("B9. 换了一天来补备份：提醒写出原来那个文件夹；勾重导时计划里说「会再复制一份」，「改成导进那个文件夹」只补备份")
root_b9, broot_b9 = os.path.join(WORK, "root_b9"), os.path.join(WORK, "backup_b9")
yday = os.path.join(root_b9, "20261001")              # 「昨天」那场：这次导进一个已有的文件夹
os.makedirs(yday)
os.makedirs(broot_b9)
data_b9 = os.path.join(WORK, "data_b9")
r = run_card_env(bcard, data_b9, None, {}, "--into-existing", yday, "--backup", broot_b9, "--backup-full-at", "2")
notice = [l for l in r.stdout.splitlines() if l.startswith("导入提醒：")]
check(r.returncode != 0 and len(notice) == 1 and "备份没写全" in notice[0] and "root_b9/20261001" in notice[0]
      and "这次导进一个已有的文件夹" in notice[0], f"提醒写出了原来那个文件夹、怎么选回它（{notice}）")
r = run_card_env(bcard, data_b9, None, {}, "--dest-root", root_b9, "--backup", broot_b9, "--reimport", "--plan-only")
warn = [l for l in r.stdout.splitlines() if l.startswith("重导提醒：")]
check(len(warn) == 1 and warn[0].startswith("重导提醒：以前导到 ") and "root_b9/20261001" in warn[0],
      f"今天的文件夹 + 勾重导：计划里提醒以前导到 20261001、会再复制一份（{warn}）")
r = run_card_env(bcard, data_b9, None, {}, "--into-existing", yday, "--backup", broot_b9, "--reimport", "--plan-only")
check("重导提醒" not in r.stdout and "要导入：没有" in r.stdout and "补备份 3 个" in r.stdout, "导回原来那个文件夹：不提醒，只补备份 3 个")
png_b9 = os.path.join(WORK, "card_ui_b9.png")
r = subprocess.run([BIN, "--card-ui", bcard, png_b9, "--via-replan", "--reimport", "--then-into-previous",
                    "--dest-root", root_b9, "--backup", broot_b9],
                   env=dict(os.environ, LABELGUI_DATA_DIR=data_b9), capture_output=True, text=True, timeout=120)
print("    " + r.stdout.strip().replace("\n", "\n    "))
check(r.returncode == 0 and "重导提醒" not in r.stdout and "要导入：没有" in r.stdout and "补备份 3 个" in r.stdout
      and "root_b9/20261001（原有 4 个文件）" in r.stdout, "确认框点「改成导进那个文件夹」：重读出的计划只补备份 3 个")
r = run_card_env(bcard, data_b9, None, {}, "--into-existing", yday, "--backup", broot_b9, "--reimport")
check(r.returncode == 0 and listing(yday) == BNAMES and listing(os.path.join(broot_b9, "20261001")) == BNAMES
      and same_as_card(os.path.join(broot_b9, "20261001")) and not os.path.exists(os.path.join(root_b9, TODAY)),
      f"原来那份备份补齐了，主目标没多出 _2、也没建今天的文件夹（{listing(os.path.join(broot_b9, '20261001'))}）")

# ---------- 日期文件夹的名字被挪走了的那一场占着（审查）：场次按路径的哈希认，改了名 / 挪走的那一场 key 还是原路径的 ----------
def bmp_l(w, h):
    """真能解码的 BMP（随机字节的「JPG」解不开：分析不出照片、不进「最近场次」，就测不到书签那一路）。"""
    row = (w * 3 + 3) & ~3
    pixels = os.urandom(row * h)
    header = b"BM" + (54 + len(pixels)).to_bytes(4, "little") + b"\0\0\0\0" + (54).to_bytes(4, "little")
    info = (40).to_bytes(4, "little") + w.to_bytes(4, "little") + h.to_bytes(4, "little") + \
        (1).to_bytes(2, "little") + (24).to_bytes(2, "little") + b"\0" * 24
    return header + info + pixels


def opened_l(stdout):
    """「现在打开的：<照片文件夹> · N 张 · 状态栏」那一行拆成 (文件夹, 整行)。"""
    line = next((l for l in stdout.splitlines() if l.startswith("现在打开的：")), "")
    return line[len("现在打开的："):].split(" · ")[0], line


def manifests_l(data):
    """数据目录里各场 manifest：key → (photo_dir, 照片路径列表)。"""
    out = {}
    sessions = os.path.join(data, "sessions")
    for key in sorted(os.listdir(sessions)) if os.path.isdir(sessions) else []:
        path = os.path.join(sessions, key, "manifest.json")
        if os.path.exists(path):
            j = json.load(open(path))
            out[key] = (j.get("photo_dir", ""), [p.get("raw_path", "") for p in j.get("photos", [])])
    return out


root_l = os.path.join(WORK, "root_l")
os.makedirs(root_l)
data_l = os.path.join(WORK, "data_l")
p_l = os.path.join(root_l, TODAY)
q_l = os.path.join(root_l, TODAY + " 张三")
p2_l = p_l + "-2"
LNAMES = ["IMG_0001.BMP", "IMG_0002.BMP"]

print("L1. 第一张卡导进 yyyyMMdd、分析完；改了名以后同一天再导一张：导进 yyyyMMdd-2，打开、分析的是新卡")
card_la = mkcard("card_la", {"DCIM/100CANON/" + n: bmp_l(320, 240) for n in LNAMES})
r = run_card_env(card_la, data_l, None, {}, "--dest-root", root_l, "--via-store")
folder, line = opened_l(r.stdout)
check(r.returncode == 0 and listing(p_l) == LNAMES and folder.endswith("/" + TODAY) and " · 2 张" in line,
      f"第一张卡导进 {TODAY}、打开并分析了 2 张（{line}）")
a_sizes = {n: os.path.getsize(os.path.join(p_l, n)) for n in LNAMES}
os.rename(p_l, q_l)                       # 用户在访达里把这一场改名成「yyyyMMdd 张三」
card_lb = mkcard("card_lb", {"DCIM/100CANON/" + n: bmp_l(360, 240) for n in LNAMES})   # 第二机位：同名、不同片
r = run_card_env(card_lb, data_l, None, {}, "--dest-root", root_l, "--via-store")
folder, line = opened_l(r.stdout)
check(f"{TODAY}-2（原有 0 个文件）" in r.stdout, f"计划的目标是 {TODAY}-2（{TODAY} 这个名字被改了名的那一场占着）")
check(r.returncode == 0 and listing(p2_l) == LNAMES and not os.path.exists(p_l),
      f"导进了 {TODAY}-2，没在原路径上重新建出 {TODAY}（{listing(p2_l)}）")
check(folder.endswith("/" + TODAY + "-2") and " · 2 张" in line and "lastError" not in r.stdout,
      f"自动打开、分析的是 {TODAY}-2 这一场（新卡的 2 张），不是改了名的那一场（{line}）")
check(listing(q_l) == LNAMES and all(os.path.getsize(os.path.join(q_l, n)) == a_sizes[n] for n in LNAMES),
      "改了名的那一场的照片没被动")
q_session = [k for k, (d, _) in manifests_l(data_l).items() if d.endswith(" 张三")]
check(len(q_session) == 1, f"改了名的那一场还在（manifest 跟到了新名字，{manifests_l(data_l)}）")

print("L2. 同一天第三张卡：yyyyMMdd-2 是它自己那一场的，照旧导进去（追加），不再往后编号")
card_lc = mkcard("card_lc", {"DCIM/100CANON/IMG_0003.BMP": bmp_l(320, 200)})
r = run_card_env(card_lc, data_l, None, {}, "--dest-root", root_l, "--via-store")
folder, line = opened_l(r.stdout)
check(r.returncode == 0 and listing(p2_l) == LNAMES + ["IMG_0003.BMP"] and not os.path.exists(p_l + "-3"),
      f"导进了 {TODAY}-2（{listing(p2_l)}）")
check(folder.endswith("/" + TODAY + "-2") and " · 3 张" in line, f"打开、分析的是 {TODAY}-2 这一场，3 张（{line}）")

print("L3. 「这次导进一个已有的文件夹…」选了原路径（上面又建了 yyyyMMdd）：自动打开认出的是改了名的那一场 —— 不接着分析，红条和横幅说要先改名")
os.makedirs(p_l)
card_ld = mkcard("card_ld", {"DCIM/100CANON/" + n: bmp_l(400, 240) for n in LNAMES})   # 同名、不同片
q_before = manifests_l(data_l)[q_session[0]] if q_session else None
r = run_card_env(card_ld, data_l, None, {}, "--into-existing", p_l, "--via-store")
folder, line = opened_l(r.stdout)
err = next((l for l in r.stdout.splitlines() if l.startswith("lastError：")), "")
notice = next((l for l in r.stdout.splitlines() if l.startswith("导入提醒：")), "")
check(r.returncode == 0 and listing(p_l) == LNAMES, f"照片导进了选的 {TODAY}（{listing(p_l)}）")
check(folder.endswith("/" + TODAY + " 张三") and " · 2 张" in line, f"按 {TODAY} 认出的是改了名的那一场（{line}）")
check("另一个文件夹" in err and "改个名" in err, f"红条说原路径现在是另一个文件夹、要改名再开，没被接着的分析清掉（{err}）")
check("分析" not in line.split(" · ", 2)[-1], f"没接着分析改了名的那一场（{line}）")
check("2 张导到了" in notice and "改个名" in notice and "选择文件夹" in notice, f"导入横幅说新导的这批没打开、怎么打开（{notice}）")
check(q_session and manifests_l(data_l).get(q_session[0]) == q_before, "改了名的那一场的 manifest 一字没动（新卡的照片没混进去）")

print("L4. 改了名的那一场所在的盘拔了（书签解析不到）、原路径上是另一张卡的同名照片：启动重开、导完自动打开都不把那一场的照片路径改回原路径，也不接着分析")
stash_l = os.path.join(WORK, "unplugged_l")
shutil.copytree(q_l, stash_l)              # 盘上的东西拷一份留着，再删掉（改名不行：书签跟着改名走）
shutil.rmtree(q_l)
card_le = mkcard("card_le", {"DCIM/100CANON/IMG_0009.BMP": bmp_l(300, 200)})
r = run_card_env(card_le, data_l, None, {}, "--into-existing", p_l, "--via-store")
folder, line = opened_l(r.stdout)
err = next((l for l in r.stdout.splitlines() if l.startswith("lastError：")), "")
notice = next((l for l in r.stdout.splitlines() if l.startswith("导入提醒：")), "")
after = manifests_l(data_l)
check(r.returncode == 0 and listing(p_l) == LNAMES + ["IMG_0009.BMP"], f"照片导进了选的 {TODAY}（{listing(p_l)}）")
check(q_session and after.get(q_session[0]) == q_before, "那一场的 manifest 一字没动（照片路径没被改到原路径上那张卡的同名照片上）")
check(not any(d.rstrip("/").endswith("/" + TODAY) for d, _ in after.values()),
      f"没有哪一场的照片文件夹记成原路径（原路径上的新卡没被当成那一场分析，{sorted(d for d, _ in after.values())}）")
check(folder.endswith("/" + TODAY + " 张三") and "已改到" not in r.stdout and "分析" not in line.split(" · ", 2)[-1],
      f"打开的是记在拔掉的盘上的那一场，不说「照片路径已改到现在的位置」，没接着分析（{line}）")
check("不是这一场的照片" in err and "重新定位文件夹" in err, f"红条说原路径上的不是这一场的照片、照片路径没改（{err}）")
check("改个名" in notice, f"导入横幅说新导的这批没打开、要先改名（{notice}）")

# ---------- 视频（2026-12-01）：放进目标里的「视频」子文件夹，照片先导完再导视频 ----------
def vids(dest):
    return listing(os.path.join(dest, "视频"))


def vsha(dest, name):
    return sha(os.path.join(dest, "视频", name))


def data_sha(data):
    return hashlib.sha256(data).hexdigest()


print("V1. 没有视频的卡：不建「视频」文件夹")
d = os.path.join(WORK, "dest_v1")
r = run_card(mkcard("card_v1", {"DCIM/100CANON/IMG_0001.JPG": rand(9000)}), os.path.join(WORK, "data_v1"), d)
check(r.returncode == 0 and listing(d) == ["IMG_0001.JPG"], f"只有照片（{listing(d)}）")

print("V2. 重名：名字只和「视频」里的比，不覆盖、改名 _2 / _3；和同名的照片互不影响")
vf = {"DCIM/100_PANA/P1000001.JPG": rand(9000), "DCIM/100_PANA/P1000001.MOV": rand(300_000),
      "DCIM/101_PANA/P1000001.MOV": rand(300_000), "DCIM/101_PANA/P1000001.MP4": rand(200_000)}
vcard = mkcard("card_v2", vf)
vcard_before = tree(vcard)
d = os.path.join(WORK, "dest_v2")
data_v2 = os.path.join(WORK, "data_v2")
os.makedirs(os.path.join(d, "视频"))
old_clip = os.path.join(d, "视频", "p1000001.mov")      # 大小写不同也算重名
open(old_clip, "wb").write(os.urandom(300_000))         # 同大小、不同内容
old_sha = sha(old_clip)
r = run_card(vcard, data_v2, d)
check(r.returncode == 0 and listing(d) == ["P1000001.JPG", "视频"], f"照片没因为同名的视频改名（{listing(d)}）")
check(vids(d) == ["P1000001.MP4", "P1000001_2.MOV", "P1000001_3.MOV", "p1000001.mov"], f"视频 = {vids(d)}")
check(sha(old_clip) == old_sha, "原来那个视频一个字节没动")
check(vsha(d, "P1000001_2.MOV") == data_sha(vf["DCIM/100_PANA/P1000001.MOV"])
      and vsha(d, "P1000001_3.MOV") == data_sha(vf["DCIM/101_PANA/P1000001.MOV"])
      and vsha(d, "P1000001.MP4") == data_sha(vf["DCIM/101_PANA/P1000001.MP4"]), "三个视频都和卡上逐字节一致")
check("2 个视频和「视频」里别的文件重名" in r.stdout and "导入完成：1 张、3 个视频" in r.stdout, "摘要说导了几个、改了几个名")

print("V3. 再插一次：视频按账本跳过；勾重导导进同一个文件夹：认出一模一样的，不多出 _2")
r = run_card(vcard, data_v2, d)
check("要导入 0 个" in r.stdout and "以前导入过 3 个" in r.stdout, "以前导入过 3 个视频")
r = run_card(vcard, data_v2, d, "--reimport")
check("要导入 0 个" in r.stdout and "已有 3 个" in r.stdout and len(vids(d)) == 4, f"已有 3 个，没多（{vids(d)}）")
check(tree(vcard) == vcard_before, "卡没被动过")

print("V4. 视频导到一半取消：照片都在，视频没有半截、不记账本；再插一次只补视频")
big = {"DCIM/100_PANA/A0000001.MOV": os.urandom(40 << 20), "DCIM/100_PANA/P1000001.JPG": rand(9000),
       "DCIM/100_PANA/P1000002.JPG": rand(9000)}
bigcard = mkcard("card_v4", big)
d, data_v4 = os.path.join(WORK, "dest_v4"), os.path.join(WORK, "data_v4")
r = run_card(bigcard, data_v4, d, "--cancel-at-bytes", str(12 << 20))
check("已取消导入：导进来 2 张" in r.stdout and "照片已经全部导完" in r.stdout, "照片先导完（名字排在视频后面也一样），取消时说照片都在")
left = os.listdir(os.path.join(d, "视频")) if os.path.isdir(os.path.join(d, "视频")) else []
check([n for n in listing(d) if n != "视频"] == ["P1000001.JPG", "P1000002.JPG"] and left == [], f"没有半截视频、没有 .part（{left}）")
check(len(ledger_dests(data_v4)) == 2, "账本只有两张照片")
r = run_card(bigcard, data_v4, d)
check(r.returncode == 0 and "导入完成：1 个视频" in r.stdout and vids(d) == ["A0000001.MOV"]
      and vsha(d, "A0000001.MOV") == data_sha(big["DCIM/100_PANA/A0000001.MOV"]), "再插一次只导那个视频，逐字节一致")

print("V5. 只有视频的卡（走界面那条路）：导进来、说在哪；不打开、不分析一个没有照片的文件夹")
only = mkcard("card_v5", {"DCIM/100_PANA/P1000009.MP4": rand(50_000)})
d = os.path.join(WORK, "dest_v5")
r = run_card(only, os.path.join(WORK, "data_v5"), d, "--via-store")
check(listing(d) == ["视频"] and vids(d) == ["P1000009.MP4"], f"视频导进来了（{vids(d)}）")
check("现在打开的：- ·" in r.stdout and "lastError" not in r.stdout, "没打开、没报「没有照片」")
check("1 个视频导到了" in r.stdout and "dest_v5/视频" in r.stdout, "提醒说导到了哪")

print("V6. 「视频也导入」关着：不导、不建文件夹、照实说；重做计划（走界面那条路）和记住的设置也照它来")
d = os.path.join(WORK, "dest_v6")
r = run_card(vcard, os.path.join(WORK, "data_v6"), d, "--no-videos")
check(r.returncode == 0 and listing(d) == ["P1000001.JPG"], f"只有照片（{listing(d)}）")
check("3 个视频没导（「视频也导入」关着）" in r.stdout, "导完照实说有 3 个视频没导")
d = os.path.join(WORK, "dest_v6b")
r = run_card(vcard, os.path.join(WORK, "data_v6b"), d, "--no-videos", "--via-store", "--no-analyze")
check(listing(d) == ["P1000001.JPG"] and "3 个视频没导" in r.stdout, f"重做的计划没把视频又加回来（{listing(d)}）")
data_v6c = os.path.join(WORK, "data_v6c")
d = os.path.join(WORK, "dest_v6c")
run_card(vcard, data_v6c, d, "--no-videos", "--save-settings", "--plan-only")
r = run_card(vcard, data_v6c, d, "--use-saved-settings", "--plan-only")
check("不导入（关着），没导过的 3 个" in r.stdout, "记住了，下次照它来")

print("V7. 目标里的「视频」是个替身 / 文件：视频不导、也不顺着替身写出去；照片照常，提醒先别格式化")
for kind in ["替身", "文件"]:
    d = os.path.join(WORK, "dest_v7_" + kind)
    elsewhere = os.path.join(WORK, "elsewhere_" + kind)
    os.makedirs(d)
    os.makedirs(elsewhere)
    spot = os.path.join(d, "视频")
    if kind == "替身":
        # 替身指到的地方正好有一份一样的：也不能当成「已经有了」记进账本。
        open(os.path.join(elsewhere, "P1000001.MP4"), "wb").write(vf["DCIM/101_PANA/P1000001.MP4"])
        os.symlink(elsewhere, spot)
    else:
        open(spot, "w").write("x")
    before7 = tree(elsewhere)
    data7 = os.path.join(WORK, "data_v7_" + kind)
    r = run_card(vcard, data7, d)
    check(r.returncode != 0 and os.path.exists(os.path.join(d, "P1000001.JPG")) and tree(elsewhere) == before7,
          f"{kind}：照片导进来了，外面没多出文件")
    check("不是文件夹" in r.stdout and "3 个文件没导进来" in r.stdout and "先别格式化" in r.stdout, f"{kind}：说清楚为什么、先别格式化")
    check(len(ledger_dests(data7)) == 1, f"{kind}：账本只有那张照片")

print("V8. 第二份备份也有「视频」子文件夹；备份里重名的两边一起换名；后来才开备份的补得上")
d, broot = os.path.join(WORK, "dest_v8"), os.path.join(WORK, "backup_v8")
bd = os.path.join(broot, "dest_v8")
os.makedirs(os.path.join(bd, "视频"))
other = os.path.join(bd, "视频", "P1000001.MP4")
open(other, "wb").write(rand(5000))
other_sha = sha(other)
data_v8 = os.path.join(WORK, "data_v8")
r = run_card_env(vcard, data_v8, d, {}, "--backup", broot)
check(r.returncode == 0 and vids(d) == ["P1000001.MOV", "P1000001_2.MOV", "P1000001_2.MP4"], f"主目标 = {vids(d)}")
check(vids(bd) == ["P1000001.MOV", "P1000001.MP4", "P1000001_2.MOV", "P1000001_2.MP4"] and sha(other) == other_sha
      and all(vsha(d, n) == vsha(bd, n) for n in vids(d)), "备份里两边一样，原来那个没动")
check(listing(bd) == ["P1000001.JPG", "视频"] and "另备份 4 个文件" in r.stdout
      and all(x.startswith(d) or x.startswith(os.path.realpath(d)) for x in ledger_dests(data_v8)), "照片也备份了，账本只记主目标")
broot2 = os.path.join(WORK, "backup_v8b")
os.makedirs(broot2)
r = run_card_env(vcard, data_v8, d, {}, "--backup", broot2, "--reimport")
check(r.returncode == 0 and "补备份 4 个" in r.stdout and len(vids(d)) == 3
      and all(vsha(os.path.join(broot2, "dest_v8"), n) == vsha(d, n) for n in vids(d)), "换一块备份盘、勾重导：只从主目标补备份，视频也补上")

print("V9. 换了一天勾重导：「以前导到」说的是那一天的文件夹，不是里面的「视频」")
data_v9 = os.path.join(WORK, "data_v9")
day1 = os.path.join(WORK, "v9_20261001")
broot = os.path.join(WORK, "backup_v9")
os.makedirs(broot)
run_card(only, data_v9, day1)
r = run_card_env(only, data_v9, os.path.join(WORK, "v9_20261002"), {}, "--backup", broot, "--reimport", "--plan-only")
check("重导提醒：以前导到" in r.stdout and "v9_20261001，" in r.stdout and "v9_20261001/视频" not in r.stdout, "写的是 v9_20261001")

print("V10. 导不了的视频：P2、CinemaDNG、不认识的位置 —— 不导，但按段数出来、提醒先别格式化")
outside = mkcard("card_v10", {"DCIM/100MSDCF/DSC00001.JPG": rand(9000),
                              "CONTENTS/VIDEO/0001AB.MXF": rand(9000), "CONTENTS/AUDIO/0001AB00.MXF": rand(900),
                              "CONTENTS/AUDIO/0001AB01.MXF": rand(900),
                              "CINEMA/A001_001/A001_001_20240101_000001.DNG": rand(900),
                              "CINEMA/A001_001/A001_001_20240101_000002.DNG": rand(900),
                              "新相机/CLIP/0001.MP4": rand(9000), "根目录.MP4": rand(900),
                              "新相机/一/二/三/四/太深.MP4": rand(900), "$RECYCLE.BIN/删掉的.MP4": rand(900)})
d = os.path.join(WORK, "dest_v10")
r = run_card(outside, os.path.join(WORK, "data_v10"), d)
notice = next((x for x in r.stdout.splitlines() if x.startswith("导入提醒：")), "")
check(listing(d) == ["DSC00001.JPG"], f"只导了照片，DNG 帧没被当成照片（{listing(d)}）")
check("卡上还有 4 个视频导不了" in notice and "先别格式化" in notice and "整个" in notice
      and all(f"「{x}」" in notice for x in ("CONTENTS", "CINEMA", "新相机", "根目录.MP4"))
      and "再插一次" not in notice, f"提醒：{notice}")

print("V11. 视频放不下、光照片放得下：说得出来（关掉「视频也导入」就能导）")
png = os.path.join(WORK, "v11.png")
r = subprocess.run([BIN, "--card-ui", bigcard, png, "--dest", os.path.join(WORK, "dest_v11"), "--free-bytes", str((1 << 30) + (5 << 20))],
                   env=dict(os.environ, LABELGUI_DATA_DIR=os.path.join(WORK, "data_v11")), capture_output=True, text=True, timeout=120)
check("空间不够" in r.stdout and "光照片放得下，视频放不下" in r.stdout, "连视频一起不够，光照片够")

if not ROOT_USER:
    print("V12. 视频读不出来：照片照常、提醒先别格式化；连着读不出来停下了，照片照样打开")
    files12 = {"DCIM/100_PANA/P1000001.JPG": rand(9000)}
    files12.update({f"DCIM/100_PANA/V{i:07d}.MOV": rand(2000) for i in range(10)})
    bad = mkcard("card_v12", files12)
    for i in range(10):
        os.chmod(os.path.join(bad, f"DCIM/100_PANA/V{i:07d}.MOV"), 0)
    d = os.path.join(WORK, "dest_v12")
    r = run_card(bad, os.path.join(WORK, "data_v12"), d, "--via-store", "--no-analyze")
    check("10 个文件没导进来" in r.stdout and "先别格式化" in r.stdout, "10 个视频都算没导进来（后面没试的也算），先别格式化")
    check("现在打开的：" in r.stdout and "dest_v12 ·" in r.stdout and vids(d) == [], "照片都导完了：照样打开那个文件夹")

print("V13. 各家相机放视频的位置都认，全放进同一个「视频」文件夹；低码率代理和视频缩略图不算；再插一次全跳过")
CAMS = {
    "索尼 SD": "PRIVATE/M4ROOT/CLIP/C0001.MP4", "索尼 CFexpress A": "M4ROOT/CLIP/C0002.MP4",
    "索尼旧款 MP4": "MP_ROOT/100ANV01/MAH00001.MP4", "索尼 MXF": "XDROOT/Clip/A001C001_240101AB.MXF",
    "XDCAM EX": "BPAV/CLPR/709_0001_01/709_0001_01.MP4", "AVCHD": "PRIVATE/AVCHD/BDMV/STREAM/00000.MTS",
    "佳能 R5 II MP4": "XFVC/REEL_0001/A_0001C001H240101_101010AB_CANON.MP4",
    "佳能 R5 II RAW": "CRM/REEL_0001/A_0001C002X240101_101010AB_CANON.CRM",
    "佳能 XF-AVC": "CONTENTS/CLIPS001/A001C003_240101AB_CANON.MXF", "佳能旧款": "DCIM/100CANON/MVI_0001.MP4",
    "尼康 N-RAW": "DCIM/100NCZ_8/DSC_0002.NEV", "尼康 N-RAW 代理": "DCIM/100NCZ_8/DSC_0002.MP4",
    "富士": "DCIM/100_FUJI/DSCF0001.MOV", "松下": "DCIM/100_PANA/P1000001.MOV", "适马 fp": "CINEMA/A001_001_20240101.MOV",
    "GoPro": "DCIM/100GOPRO/GX010001.MP4", "GoPro MAX": "DCIM/100GOPRO/GS010001.360",
    "大疆": "DCIM/DJI_001/DJI_0001.MP4", "大疆 Osmo 360": "DCIM/DJI_001/CAM_0001.OSV",
    "Insta360": "DCIM/Camera01/VID_0001.insv", "标清摄像机": "SD_VIDEO/PRG001/MOV001.MOD",
}
vf = {rel: rand(9000) for rel in CAMS.values()}
want13 = {os.path.basename(rel): data_sha(data) for rel, data in vf.items()}
vf.update({"DCIM/100MSDCF/DSC00001.JPG": rand(9000), "PRIVATE/M4ROOT/SUB/C0001S03.MP4": rand(900),
           "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG": rand(900), "PRIVATE/M4ROOT/CLIP/C0001M01.XML": rand(900),
           "XDROOT/Sub/A001C001_240101ABS03.MP4": rand(900), "DCIM/100GOPRO/GX010001.LRV": rand(900),
           "DCIM/DJI_001/DJI_0001.LRF": rand(900)})
cams = mkcard("card_v13", vf)
cams_before = tree(cams)
d = os.path.join(WORK, "dest_v13")
data_v13 = os.path.join(WORK, "data_v13")
r = run_card(cams, data_v13, d)
for cam, rel in CAMS.items():
    name = os.path.basename(rel)
    check(name in vids(d) and vsha(d, name) == want13[name], f"{cam}：{rel}")
check(vids(d) == sorted(want13), f"「视频」里只有这些（{len(vids(d))} 个），没有代理")
check(listing(d) == ["DSC00001.JPG", "视频"], f"缩略图没被当成照片（{listing(d)}）")
check("导不了" not in r.stdout and tree(cams) == cams_before, "没有说导不了的；卡上一个字节没动")
r = run_card(cams, data_v13, d, "--plan-only")
check(f"以前导入过 {len(CAMS)} 个" in r.stdout and "要导入 0 个" in r.stdout, "再插一次：全都导过了，跳过")

print("V14. 只录视频、没有 DCIM 的卡：视频照导，缩略图不当成照片；几个位置里同名的改名、不覆盖")
vf = {"M4ROOT/CLIP/C0001.MP4": rand(9000), "PRIVATE/M4ROOT/CLIP/C0001.MP4": rand(9000),
      "M4ROOT/THMBNL/C0001T01.JPG": rand(900), "M4ROOT/SUB/C0001S03.MP4": rand(900)}
d = os.path.join(WORK, "dest_v14")
r = run_card(mkcard("card_v14", vf), os.path.join(WORK, "data_v14"), d)
check(vids(d) == ["C0001.MP4", "C0001_2.MP4"] and listing(d) == ["视频"], f"两个都在（{vids(d)}），没有照片（{listing(d)}）")
check({vsha(d, n) for n in vids(d)} == {data_sha(vf["M4ROOT/CLIP/C0001.MP4"]), data_sha(vf["PRIVATE/M4ROOT/CLIP/C0001.MP4"])},
      "两个的内容都对")

print("V15. 根目录有 DCIM 的外置硬盘：用户自己叫 Private / Cinema / CRM / Contents 的文件夹里的片子不搬过来，只提醒")
d = os.path.join(WORK, "dest_v15")
r = run_card(mkcard("card_v15", {"DCIM/100CANON/IMG_0001.JPG": rand(9000), "Private/家里.mp4": rand(900),
                                 "Cinema/电影.mov": rand(900), "Contents/Video课/一.mp4": rand(900),
                                 "CRM/客户.mp4": rand(900)}), os.path.join(WORK, "data_v15"), d)
check(vids(d) == [] and "卡上还有 4 个视频导不了" in r.stdout, f"没搬（{vids(d)}），说了有 4 个没导")

def done_line(r):
    """「导完：……」那条横幅（没出问题才有）。"""
    return next((x for x in r.stdout.splitlines() if x.startswith("导完：")), "")


def manifests(data):
    """导入清单：[(文件名, 行…)]，按时间。"""
    folder = os.path.join(data, "导入清单")
    out = []
    for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        with open(os.path.join(folder, name), encoding="utf-8-sig", newline="") as f:
            out.append((name, list(csv.DictReader(f))))
    return out


SAFE, EJECT = "可以格式化了", "推出：/"
big = {"DCIM/100_PANA/P1000001.JPG": rand(9000), "DCIM/100_PANA/P1000002.JPG": rand(9000)}
big.update({f"DCIM/100_PANA/A000000{i}.MOV": rand(1 << 20) * 250 for i in range(3)})

print("W1. 照片导完就打开、视频在后台接着导；都核对过才说可以格式化、才推出卡；两份清单对得上")
wcard = mkcard("card_w1", big)
d, data_w1 = os.path.join(WORK, "dest_w1"), os.path.join(WORK, "data_w1")
r = run_card(wcard, data_w1, d, "--via-store", "--no-analyze", "--eject")
check("视频还在后台导的时候，照片已经打开了" in r.stdout, "没等视频导完就打开了")
check(vids(d) == [f"A000000{i}.MOV" for i in range(3)] and all(vsha(d, n) == data_sha(big["DCIM/100_PANA/" + n]) for n in vids(d)), "视频逐字节一致")
check("2 张、3 个视频导进来了" in done_line(r) and SAFE in done_line(r) and EJECT in r.stdout and "导入提醒" not in r.stdout, done_line(r))
got = manifests(data_w1)
rows = [row for _, m in got for row in m]
check(sorted(len(m) for _, m in got) == [2, 3], f"照片、视频各一份清单（{[n for n, _ in got]}）")
check(all(sha(row["导到了哪"]) == row["SHA-256"] and os.path.getsize(row["导到了哪"]) == int(row["字节"]) for row in rows)
      and {row["SHA-256"] for row in rows} == {data_sha(v) for v in big.values()}, "清单里的 SHA-256、大小和盘上、卡上的都一样")
r = run_card(wcard, data_w1, d)
check("要导入：没有" in r.stdout and len(ledger_dests(data_w1)) == 5, "照片、视频都记进了同一本账：再插一次没有要导的")

print("W2. 没出问题、但不能说可以格式化的：以前导过的不在了、关着视频、有录音 —— 照实说，也不推出卡")
os.remove(os.path.join(d, "视频", "A0000001.MOV"))
os.remove(os.path.join(d, "P1000001.JPG"))
open(os.path.join(wcard, "DCIM/100_PANA/P1000003.JPG"), "wb").write(rand(9000))
r = run_card(wcard, data_w1, d, "--via-store", "--no-analyze", "--eject")
line = done_line(r)
check("1 张照片、1 个视频以前导过、已经不在原来的位置了" in line and SAFE not in line and EJECT not in r.stdout, line)
small = {"DCIM/100_PANA/P1000001.JPG": rand(9000), "DCIM/100_PANA/A0000001.MOV": rand(9000)}
c = mkcard("card_w2b", small)
r = run_card(c, os.path.join(WORK, "data_w2b"), os.path.join(WORK, "dest_w2b"), "--no-videos", "--via-store", "--no-analyze", "--eject")
line = done_line(r)
check("1 个视频没导" in line and SAFE not in line and EJECT not in r.stdout, line)
c = mkcard("card_w2c", {**small, "DCIM/100_PANA/P1000001.WAV": rand(900)})
r = run_card(c, os.path.join(WORK, "data_w2c"), os.path.join(WORK, "dest_w2c"), "--via-store", "--no-analyze", "--eject")
line = done_line(r)
check("其他文件没导入" in line and SAFE not in line and EJECT not in r.stdout, line)

print("W3. 出了问题的：不说导完、不推出卡，只提醒先别格式化；照片没导全、视频好好的，也不说可以格式化")
c = mkcard("card_w3", {**small, "新相机/CLIP/0001.MP4": rand(9000)})
r = run_card(c, os.path.join(WORK, "data_w3"), os.path.join(WORK, "dest_w3"), "--via-store", "--no-analyze", "--eject")
notice = [x for x in r.stdout.splitlines() if x.startswith("导入提醒：") or "先别格式化" in x]
check(done_line(r) == "" and EJECT not in r.stdout and len(notice) == 1 and "先别格式化" in notice[0], f"导不了的视频只提醒一遍（{notice}）")
if not ROOT_USER:
    c = mkcard("card_w3b", {**small, "DCIM/100_PANA/P1000002.JPG": rand(9000)})
    os.chmod(os.path.join(c, "DCIM/100_PANA/P1000002.JPG"), 0)
    r = run_card(c, os.path.join(WORK, "data_w3b"), os.path.join(WORK, "dest_w3b"), "--via-store", "--no-analyze", "--eject")
    line = done_line(r)
    check("照片那边有没导全的" in line and "1 个视频" in line and SAFE not in line and EJECT not in r.stdout
          and "先别格式化" in r.stdout, line)
    os.chmod(os.path.join(c, "DCIM/100_PANA/P1000002.JPG"), 0o644)

def not_safe(r):
    """这一趟没说「可以格式化了」、也没推出卡。"""
    return SAFE not in r.stdout and EJECT not in r.stdout


def store(card, data, dest, *extra):
    return run_card(card, data, dest, "--via-store", "--no-analyze", "--eject", *extra)


print("W6. 照片导过、电脑上删了，卡上又拍了视频（只有视频要导、没有照片那一段）：说出照片不在了，不推出卡")
c = mkcard("card_w6", {"DCIM/100_PANA/P1000001.JPG": rand(9001), "DCIM/100_PANA/P1000002.JPG": rand(9002)})
d, data = os.path.join(WORK, "dest_w6"), os.path.join(WORK, "data_w6")
r = store(c, data, d)
check(SAFE in done_line(r), "第一次：可以格式化")
for name in ("P1000001.JPG", "P1000002.JPG"):
    os.remove(os.path.join(d, name))
open(os.path.join(c, "DCIM/100_PANA/A0000001.MOV"), "wb").write(rand(9003))
r = run_card(c, data, d, "--plan-only")
check("格式化前注意：2 张以前导过、现在已经不在原来的位置了" in r.stdout, "确认框那份计划就说了")
r = store(c, data, d)
line = done_line(r)
check("1 个视频导到了" in line and "2 张以前导过、现在已经不在原来的位置了" not in line.split("。格式化之前看一眼：")[0]
      and "2 张照片以前导过、已经不在原来的位置了" in line and not_safe(r), line)

print("W7. 备份没写成、没补就再插：一直不说可以格式化；补上了才说")
bfiles = {"DCIM/100_PANA/P1000001.JPG": rand(9011)}
c = mkcard("card_w7", bfiles)
d, data, broot = os.path.join(WORK, "dest_w7"), os.path.join(WORK, "data_w7"), os.path.join(WORK, "backup_w7")
bdest = os.path.join(broot, "dest_w7")
os.makedirs(broot)
run_card(c, data, d, "--backup", broot, "--backup-full-at", "1")      # 第 1 次备份当成盘满
check(listing(d) == ["P1000001.JPG"] and listing(bdest) == [], "主目标有、备份没有")
open(os.path.join(c, "DCIM/100_PANA/P1000002.JPG"), "wb").write(rand(9012))
r = store(c, data, d, "--backup", broot)
line = done_line(r)
check(listing(bdest) == ["P1000002.JPG"] and "1 张上次备份没写成" in line and not_safe(r), line)
open(os.path.join(c, "DCIM/100_PANA/P1000003.JPG"), "wb").write(rand(9013))
r = store(c, data, d)                                                  # 这次不备份：欠的照旧欠着
line = done_line(r)
check("1 张上次备份没写成" in line and not_safe(r), line)
r = run_card(c, data, d, "--backup", broot, "--reimport", "--backup-full-at", "1")     # 来补、又没补成
check("P1000001.JPG" not in listing(bdest), "补备份那一步也失败了")
open(os.path.join(c, "DCIM/100_PANA/P1000004.JPG"), "wb").write(rand(9014))
r = store(c, data, d, "--backup", broot)
check("上次备份没写成" in done_line(r) and not_safe(r), done_line(r))
r = store(c, data, d, "--backup", broot, "--reimport")                 # 补上
check(listing(bdest) == [f"P100000{i}.JPG" for i in range(1, 5)], f"备份补齐（{listing(bdest)}）")
open(os.path.join(c, "DCIM/100_PANA/P1000005.JPG"), "wb").write(rand(9015))
r = store(c, data, d, "--backup", broot)
line = done_line(r)
check("上次备份没写成" not in r.stdout and SAFE in line and EJECT in r.stdout, line)

print("W7b. 视频的备份没写成：一样记着")
c = mkcard("card_w7b", {"DCIM/100_PANA/A0000001.MOV": rand(9021)})
d, data, broot = os.path.join(WORK, "dest_w7b"), os.path.join(WORK, "data_w7b"), os.path.join(WORK, "backup_w7b")
os.makedirs(broot)
run_card(c, data, d, "--backup", broot, "--backup-full-at", "1")
open(os.path.join(c, "DCIM/100_PANA/A0000002.MOV"), "wb").write(rand(9022))
r = store(c, data, d, "--backup", broot)
line = done_line(r)
check("1 个视频上次备份没写成" in line and not_safe(r), line)

print("W7c. 备份里同名的是别的文件（没法备份）：下次插卡还记得")
c = mkcard("card_w7c", {"DCIM/100_PANA/P1000001.JPG": rand(9031)})
d, data, broot = os.path.join(WORK, "dest_w7c"), os.path.join(WORK, "data_w7c"), os.path.join(WORK, "backup_w7c")
os.makedirs(os.path.join(broot, "dest_w7c"))
os.makedirs(d)
shutil.copyfile(os.path.join(c, "DCIM/100_PANA/P1000001.JPG"), os.path.join(d, "P1000001.JPG"))   # 主目标里早就有
open(os.path.join(broot, "dest_w7c", "P1000001.JPG"), "wb").write(rand(500))                     # 备份里同名的是别的
run_card(c, data, d, "--backup", broot)
open(os.path.join(c, "DCIM/100_PANA/P1000002.JPG"), "wb").write(rand(9032))
r = store(c, data, d, "--backup", broot)
line = done_line(r)
check("1 张上次备份没写成" in line and not_safe(r), line)

print("W8. 0 字节的照片、视频（DCIM 里、相机视频文件夹里）：点名，不说可以格式化")
c = mkcard("card_w8", {"DCIM/100_PANA/P1000001.JPG": rand(9041), "DCIM/100_PANA/P1000002.JPG": b"",
                       "DCIM/100_PANA/A0000001.MOV": b"", "PRIVATE/M4ROOT/CLIP/C0001.MP4": b""})
r = run_card(c, os.path.join(WORK, "data_w8p"), os.path.join(WORK, "dest_w8p"), "--plan-only")
check("格式化前注意：3 个文件是 0 字节（如 DCIM/100_PANA/A0000001.MOV）" in r.stdout, "确认框那份计划就说了")
r = store(c, os.path.join(WORK, "data_w8"), os.path.join(WORK, "dest_w8"))
line = done_line(r)
check("3 个文件是 0 字节" in line and not_safe(r), line)

print("W9. DCIM 以外的照片：不导、可点名；相机视频文件夹里的缩略图不算")
thumbs = {"DCIM/100_PANA/P1000001.JPG": rand(9051), "PRIVATE/M4ROOT/CLIP/C0001.MP4": rand(9052),
          "PRIVATE/M4ROOT/THMBNL/C0001T01.JPG": rand(900), "CONTENTS/ICON/0001AB.BMP": rand(900),
          "MISC/THM/100/DJI_0001.JPG": rand(900), "XFVC/REEL_001/A001_0001.JPG": rand(900)}
c = mkcard("card_w9a", thumbs)
r = store(c, os.path.join(WORK, "data_w9a"), os.path.join(WORK, "dest_w9a"))
check("DCIM 以外" not in r.stdout and SAFE in done_line(r), f"只有缩略图：照常说可以格式化（{done_line(r)}）")
c = mkcard("card_w9b", {**thumbs, "IMG_9001.JPG": rand(901), "我的照片/IMG_9002.JPG": rand(902)})
d = os.path.join(WORK, "dest_w9b")
r = run_card(c, os.path.join(WORK, "data_w9p"), d, "--plan-only")
check("格式化前注意：DCIM 以外还有 2 张照片没导" in r.stdout, "确认框那份计划就说了")
r = store(c, os.path.join(WORK, "data_w9b"), d)
line = done_line(r)
check("DCIM 以外还有 2 张照片没导" in line and "IMG_9001.JPG" in line and not_safe(r)
      and listing(d) == ["P1000001.JPG", "视频"], line)

print("W4. 重读校验真的从盘上读：写完、校验之前，文件一页都不在内存里")
c = mkcard("card_w4", {"DCIM/100_PANA/P1000001.JPG": rand(3_000_001), "DCIM/100_PANA/A0000001.MOV": rand(1 << 20) * 30})
r = run_card_env(c, os.path.join(WORK, "data_w4"), os.path.join(WORK, "dest_w4"), {"LABELGUI_TEST_CACHE_PROBE": "1"})
m = re.search(r"校验之前还留在内存里：(\d+)/(\d+) 页（(\d+) 个文件）", r.stdout)
check(m is not None and m.group(1) == "0" and int(m.group(2)) > 0 and m.group(3) == "2", m.group(0) if m else "没打印")

print("W5. 读卡和校验交叠着跑，随便在哪取消：没有半截、账本里的都在盘上而且对；再插一次补齐（主目标、备份都是）")
many = {f"DCIM/100_PANA/P10000{i:02d}.JPG": rand(400_000 + i * 7919) for i in range(24)}
many.update({f"DCIM/100_PANA/A00000{i:02d}.MOV": rand(6_000_000) for i in range(4)})
by_sha = {data_sha(v) for v in many.values()}
mcard = mkcard("card_w5", many)
for with_backup in (False, True):
    whole = sum(map(len, many.values())) * (2 if with_backup else 1)
    for k in range(5):
        tag = f"w5_{int(with_backup)}{k}"
        d, data = os.path.join(WORK, "dest_" + tag), os.path.join(WORK, "data_" + tag)
        broot = os.path.join(WORK, "backup_" + tag)
        extra = []
        if with_backup:
            os.makedirs(broot)
            extra = ["--backup", broot]
        spot = rng.randrange(1, whole)
        env = dict(os.environ, LABELGUI_DATA_DIR=data)
        go = lambda *a: subprocess.run([BIN, "--ingest", mcard, "--dest", d, *extra, *a], env=env, capture_output=True, text=True, timeout=300)
        first = go("--cancel-at-bytes", str(spot))
        homes = [d] + ([os.path.join(broot, os.path.basename(d))] if with_backup else [])
        places = [p for h in homes for p in (h, os.path.join(h, "视频"))]
        whole_files = all(sha(os.path.join(p, n)) in by_sha for p in places for n in listing(p) if n != "视频" and not n.startswith("."))
        no_parts = not any(n.startswith(".") for p in places for n in listing(p))
        ledger_ok = all(os.path.exists(x) and sha(x) in by_sha for x in ledger_dests(data))
        copied = len([n for n in listing(d) if n != "视频"]) + len(vids(d))
        recorded = len(ledger_dests(data))
        again = go()
        full = all(sorted(sha(os.path.join(p, n)) for p in (h, os.path.join(h, "视频")) for n in listing(p) if n != "视频") == sorted(by_sha) for h in homes)
        check("已取消导入" in first.stdout and whole_files and no_parts and ledger_ok and recorded <= copied
              and (with_backup or recorded == copied) and again.returncode == 0 and full,
              f"{'带备份 · ' if with_backup else ''}{spot * 100 // whole}% 处取消：到了 {copied} 个、记账 {recorded} 个，再插一次齐了")

print("F. 存储卡从头到尾没被动过")
check(tree(CARD) == card_before, "卡上每个文件的大小 / 修改时间 / SHA-256 都和开始时一样")

print("G. 没给 --dest / 没设 LABELGUI_DATA_DIR 都拒绝跑")
r = subprocess.run([BIN, "--ingest", CARD], env=dict(os.environ, LABELGUI_DATA_DIR=DATA1), capture_output=True, text=True)
check(r.returncode == 2, "没给 --dest → 退出码 2")
# 家目录指到工作目录：程序在拒绝之前会先碰一下 Application Support，别碰到真的。
env = {k: v for k, v in os.environ.items() if k != "LABELGUI_DATA_DIR"}
env["CFFIXED_USER_HOME"] = os.path.join(WORK, "home")
r = subprocess.run([BIN, "--ingest", CARD, "--dest", D1], env=env, capture_output=True, text=True)
check(r.returncode == 2, "没设 LABELGUI_DATA_DIR → 退出码 2")

print()
if raw_skipped:
    print(f"（跳过 {len(raw_skipped)} 条要读 RAW 文件头的断言：这台机器的 ImageIO 读不出伪 RAW 的文件头）")
print("存储卡导入回归全部通过" if not failures else f"存储卡导入回归 {len(failures)} 项失败")
if CLEANUP and not failures:
    subprocess.run(["chmod", "-R", "u+rwX", WORK])   # chmod 000 的东西不放开 rmtree 删不掉
    shutil.rmtree(WORK, ignore_errors=True)
sys.exit(1 if failures else 0)
