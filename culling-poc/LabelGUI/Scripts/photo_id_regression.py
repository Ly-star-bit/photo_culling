#!/usr/bin/env python3
"""照片 id 稳定回归：后加 / 移走同名文件以后，没动过的照片 id 不变，人工改判还对得上。

用法: python3 -I Scripts/photo_id_regression.py <LabelGUI 可执行文件> [工作目录的上级]
      KEEP=1 ...   # 跑完留着工作目录（排查用）
工作目录默认建在 culling-poc/LabelGUI/.build 底下（已被 .gitignore 忽略）：系统临时目录在 /var → /private/var
的符号链接底下，带路径的 id 在那里会多带上拍摄文件夹的名字（见 H 组），前几组要核对的是平常 ~/Pictures、/Volumes 底下的起名。

用 sips 合成几十张小 JPEG / PNG 放进临时目录，跑 `--analyze` 两三遍，中间加 / 删 / 换文件，
读 sessions/<key>/manifest.json 核对「文件 → id」，写 overrides.json 再用 `--verdicts --per-photo` 核对改判还在。
每次调用都带临时的 LABELGUI_DATA_DIR、LABELGUI_NO_GUI=1、LABELGUI_LIVE_SOCK_ROOT，不碰真实数据目录。
改 ImageLoader.listPhotos / PhotoIDMemory.swift / AnalysisEngine.analyzeFolder 的复用部分先跑它。

J–M 组是不规矩的输入（优化分析 2026-11-18 edge 维度，纯函数那一半在 `--session-input-selftest`）：
  J  解不开的、取消分析时没轮到的照片在 `--verdicts` 里有「没进网格 N 张」（EC-01）；manifest / layer1 一行字段类型不对
     只丢那一行，重新分析只重算那几张、补得回来（EC-03）
  K  分析后改名 / 挪子文件夹：按文件大小 + 修改时间认回原来的 id，改判、客户选中跟着回来；复制一份的、
     一模一样的两张都改了名的不认；「人工改判 N」只数现有照片（EC-02）
  L  文件名主干到 251 个字符照常分析；名字像照片的文件夹不算一张（EC-06）
  M  thresholds.json 里 1e19 / 负数：--verdicts 不崩、夹到滑杆两头（EC-04）

N–Q 组是「照片丢了 / 换了 / 漏了」的几种：
  N  RAW+JPG 里 JPG 截断、0 字节：从 RAW 解、不判废，单独说 JPG 坏了；重新拷一张好的就换回 JPG
  O  同一个路径换了另一张同名照片（拍摄时间和大小都不同）：旧改判、客户选中、备注不沿用、另存备份；原地存回过的保住；
     没重新分析就写 XMP 时换掉的那张不写、点名
  P  读不了的子文件夹、链接进来的子文件夹：说清楚没读，不跟链接
  Q  截断的 PNG / HEIC 认作文件损坏，完整的（含后面接了东西的）不误判
  R  掉出「最近 15 场」以后文件夹改名：打开新路径还是原来那一场（全量书签索引）
"""
import hashlib, json, os, random, re, shutil, struct, subprocess, sys, tempfile

BIN = os.path.abspath(sys.argv[1])
PARENT = sys.argv[2] if len(sys.argv) > 2 else \
    os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), ".build")
os.makedirs(PARENT, exist_ok=True)
WORK = tempfile.mkdtemp(prefix="photo-id-", dir=os.path.realpath(PARENT))
# H 组：系统临时目录（/var/folders，/var → /private/var 的符号链接），路径原样不解析。
LINKED_WORK = tempfile.mkdtemp(prefix="photo-id-linked-")
SOCK = tempfile.mkdtemp(prefix="photo-id-sock-")
SRC = os.path.join(WORK, "src")
os.makedirs(SRC)
rng = random.Random(11)
failures = []


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        failures.append(msg)


def env_for(data):
    env = dict(os.environ, LABELGUI_DATA_DIR=data, LABELGUI_NO_GUI="1", LABELGUI_LIVE_SOCK_ROOT=SOCK)
    env.setdefault("LABELGUI_MCP_OUT", os.path.join(WORK, "mcp-out"))
    return env


def bmp(w, h, seed):
    # 渐变 + 色块 + 噪点：每张不一样（pHash 不同，不被当成连拍重复），解得开、分析得动。
    r = random.Random(seed)
    row = (w * 3 + 3) & ~3
    base = [r.randrange(256) for _ in range(3)]
    bx, by = r.randrange(w // 2), r.randrange(h // 2)
    out = bytearray()
    for y in range(h):
        line = bytearray()
        for x in range(w):
            inside = bx <= x < bx + w // 3 and by <= y < by + h // 3
            for c in range(3):
                v = (base[c] + x * (c + 1) // 2 + y * (3 - c) // 2) % 256
                if inside:
                    v = 255 - v
                line.append((v + r.randrange(24)) % 256)
        line += b"\0" * (row - w * 3)
        out += line
    header = b"BM" + (54 + len(out)).to_bytes(4, "little") + b"\0\0\0\0" + (54).to_bytes(4, "little")
    info = (40).to_bytes(4, "little") + w.to_bytes(4, "little") + h.to_bytes(4, "little") + \
        (1).to_bytes(2, "little") + (24).to_bytes(2, "little") + b"\0" * 24
    return header + info + bytes(out)


_pool = {}


def image(fmt, n):
    """第 n 张合成图（jpeg / png），做一次、之后拷贝。"""
    key = (fmt, n)
    if key not in _pool:
        src = os.path.join(SRC, f"{n}.bmp")
        with open(src, "wb") as f:
            f.write(bmp(240, 160, 1000 + n))
        dst = os.path.join(SRC, f"{n}.{fmt}")
        r = subprocess.run(["sips", "-s", "format", fmt, src, "--out", dst], capture_output=True, text=True)
        if r.returncode != 0 or not os.path.exists(dst):
            sys.exit(f"sips 转 {fmt} 失败: {r.stderr.strip()}")
        _pool[key] = dst
    return _pool[key]


def dng(path, when, seed, w=600, h=400):
    """手写一张最小的 CFA DNG（ImageIO 解得开），带 EXIF 拍摄时间；seed 不同画面不同。"""
    r = random.Random(seed)
    pixels = bytearray()
    for y in range(h):
        for x in range(w):
            pixels += struct.pack("<H", 8000 + ((x // 8 + y // 8) % 2) * 22000 + r.randrange(2000))
    stamp = when.encode() + b"\0"
    unit = [(1, 1), (0, 1), (0, 1), (0, 1), (1, 1), (0, 1), (0, 1), (0, 1), (1, 1)]
    entries = [(254, 4, [0]), (256, 4, [w]), (257, 4, [h]), (258, 3, [16]), (259, 3, [1]), (262, 3, [32803]),
               (271, 2, b"Synth\0"), (272, 2, b"SynthRaw\0"), (273, 4, "strip"), (274, 3, [1]), (277, 3, [1]),
               (278, 4, [h]), (279, 4, [len(pixels)]), (284, 3, [1]), (306, 2, stamp), (33421, 3, [2, 2]),
               (33422, 1, bytes([0, 1, 1, 2])), (34665, 4, "exif"), (50706, 1, bytes([1, 4, 0, 0])),
               (50707, 1, bytes([1, 1, 0, 0])), (50708, 2, b"Synth Raw\0"), (50714, 3, [0]), (50717, 4, [65535]),
               (50721, 10, unit), (50728, 5, [(1, 1)] * 3), (50778, 3, [21])]
    data_at = 8 + 2 + 12 * len(entries) + 4
    blobs = bytearray()
    records = []
    for tag, kind, value in entries:
        if isinstance(value, str):
            records.append((tag, kind, 1, value))
            continue
        if isinstance(value, bytes):
            raw, count = value, len(value)
        elif kind in (5, 10):
            raw = b"".join(struct.pack("<II" if kind == 5 else "<ii", *v) for v in value)
            count = len(value)
        else:
            raw, count = struct.pack("<%d%s" % (len(value), "H" if kind == 3 else "I"), *value), len(value)
        if len(raw) <= 4:
            records.append((tag, kind, count, raw.ljust(4, b"\0")))
        else:
            records.append((tag, kind, count, struct.pack("<I", data_at + len(blobs))))
            blobs += raw + b"\0" * (len(raw) % 2)
    exif_at = data_at + len(blobs)
    value_at = exif_at + 2 + 12 + 4
    blobs += struct.pack("<HHHII", 1, 36867, 2, len(stamp), value_at) + struct.pack("<I", 0) + stamp
    blobs += b"\0" * (len(blobs) % 2)
    strip_at = data_at + len(blobs)
    out = bytearray(b"II" + struct.pack("<HI", 42, 8) + struct.pack("<H", len(records)))
    for tag, kind, count, value in records:
        if value == "exif":
            value = struct.pack("<I", exif_at)
        elif value == "strip":
            value = struct.pack("<I", strip_at)
        out += struct.pack("<HHI", tag, kind, count) + value
    out += struct.pack("<I", 0) + blobs + pixels
    with open(path, "wb") as f:
        f.write(out)


def convert(src, dst, fmt):
    r = subprocess.run(["sips", "-s", "format", fmt, src, "--out", dst], capture_output=True, text=True)
    return r.returncode == 0 and os.path.exists(dst) and os.path.getsize(dst) > 0


def shot(shoot, rel, minute, seed, fmt="jpeg"):
    """一张带拍摄时间（2026-03-21 10:<minute>）的照片：从手写 DNG 用 sips 转出来（拍摄时间跟着带过去）。"""
    path = os.path.join(shoot.root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    raw = os.path.join(SRC, f"shot-{seed}.dng")
    dng(raw, f"2026:03:21 10:{minute:02d}:00", seed)
    if not convert(raw, path, fmt):
        sys.exit(f"sips 从 DNG 转 {fmt} 失败")
    return path


def cut(path, keep):
    """只留前 keep 成。"""
    with open(path, "rb") as f:
        data = f.read()
    with open(path, "wb") as f:
        f.write(data[:int(len(data) * keep)])


def append(path, data):
    with open(path, "ab") as f:
        f.write(data)


_serial = [0]


def put(shoot, rel, fmt="jpeg"):
    _serial[0] += 1
    path = os.path.join(shoot, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    shutil.copyfile(image(fmt, _serial[0]), path)
    return path


def put_junk(shoot, rel):
    path = os.path.join(shoot, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(bytes(rng.getrandbits(8) for _ in range(4096)))
    return path


class Shoot:
    def __init__(self, name, base=None):
        self.root = os.path.join(base or WORK, name)
        self.data = os.path.join(WORK, name + "-data")
        os.makedirs(self.root)
        os.makedirs(self.data)
        r = subprocess.run([BIN, "--session-key", self.root], env=env_for(self.data),
                           capture_output=True, text=True, timeout=60)
        self.session = os.path.join(self.data, "sessions", r.stdout.strip())

    def put(self, rel, fmt="jpeg"):
        return put(self.root, rel, fmt)

    def rm(self, rel):
        os.remove(os.path.join(self.root, rel))

    def analyze(self):
        r = subprocess.run([BIN, "--analyze", self.root], env=env_for(self.data),
                           capture_output=True, text=True, timeout=600)
        done = re.search(r"Done: (\d+) analyzed, (\d+) reused", r.stdout)
        failed = re.search(r"Failed \(\d+\): (.*)", r.stdout)
        refound = re.search(r"Refound by fingerprint \(\d+\): (.*)", r.stdout)
        def names(label):
            m = re.search(r"^" + label + r" \(\d+\): (.*)$", r.stdout, re.M)
            return m.group(1).split(", ") if m else []
        backup = re.search(r"^Old records saved: (.*)$", r.stdout, re.M)
        if r.returncode != 0 or not done:
            print("    [stdout] " + r.stdout.strip()[-600:])
            print("    [stderr] " + r.stderr.strip()[-600:])
        return {
            "ok": r.returncode == 0 and done is not None,
            "analyzed": int(done.group(1)) if done else -1,
            "reused": int(done.group(2)) if done else -1,
            "failed": failed.group(1).split(", ") if failed else [],
            "refound": refound.group(1).split(", ") if refound else [],
            "corrupt": names("Corrupt"),
            "broken_jpg": names("Broken JPG, RAW used"),
            "skipped": names("Skipped folders"),
            "replaced": names("Replaced"),
            "backup": backup.group(1) if backup else None,
        }

    def ids(self):
        """manifest 里「相对路径（XMP 跟着的那个文件）→ id」，外加 decode_path 那一份。"""
        with open(os.path.join(self.session, "manifest.json")) as f:
            m = json.load(f)
        root = os.path.realpath(self.root)
        by_raw, by_decode = {}, {}
        for p in m["photos"]:
            by_raw[os.path.relpath(os.path.realpath(p["raw_path"]), root)] = p["id"]
            by_decode[os.path.relpath(os.path.realpath(p["decode_path"]), root)] = p["id"]
        return by_raw, by_decode

    def write(self, name, obj):
        with open(os.path.join(self.session, name), "w") as f:
            json.dump(obj, f, ensure_ascii=False)

    def edit(self, name, fn):
        path = os.path.join(self.session, name)
        with open(path) as f:
            obj = json.load(f)
        fn(obj)
        with open(path, "w") as f:
            json.dump(obj, f, ensure_ascii=False)

    def preview_sha(self, pid):
        path = os.path.join(self.session, "previews", pid + ".jpg")
        if not os.path.exists(path):
            return None
        with open(path, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()

    def verdicts(self):
        r = subprocess.run([BIN, "--verdicts", self.root, "--per-photo"], env=env_for(self.data),
                           capture_output=True, text=True, timeout=120)
        out, started = {}, False
        for line in r.stdout.splitlines():
            if line.startswith("阈值:"):
                started = True
                continue
            parts = line.split()
            if started and len(parts) >= 2 and line.startswith("  "):
                out[parts[0]] = parts[1]
        return out

    def verdicts_text(self, *extra):
        """--verdicts 的整段输出（退出码不是 0 时带上 rc=N 和 stderr 的最后一截）。"""
        r = subprocess.run([BIN, "--verdicts", self.root] + list(extra), env=env_for(self.data),
                           capture_output=True, text=True, timeout=120)
        return r.stdout if r.returncode == 0 else f"rc={r.returncode}\n{r.stdout}\n{r.stderr[-400:]}"

    def client_import(self, text):
        """--client-import 预览（不带 --apply，不改客户选中）：返回 {"认出": ..., "没认出": ..., "客户选中": ...} 各一行原文。"""
        reply = os.path.join(WORK, f"reply-{_serial[0]}.txt")
        _serial[0] += 1
        with open(reply, "w") as f:
            f.write(text)
        r = subprocess.run([BIN, "--client-import", self.root, "--text", reply], env=env_for(self.data),
                           capture_output=True, text=True, timeout=120)
        out = {}
        for line in r.stdout.splitlines():
            for key in ("认出", "没认出", "客户选中"):
                if line.strip().startswith(key + ": ") and key not in out:
                    out[key] = line.strip()[len(key) + 2:]
        if r.returncode != 0:
            print("    [stdout] " + r.stdout.strip()[-600:])
        return out


def expect_ids(shoot, want, label):
    by_raw, _ = shoot.ids()
    for rel, pid in want.items():
        got = by_raw.get(rel)
        check(got == pid, f"{label}: {rel} → {pid}" + ("" if got == pid else f"（实际 {got}）"))
    extra = sorted(set(by_raw) - set(want))
    check(not extra, f"{label}: manifest 里没有多出来的照片" + ("" if not extra else f"（多了 {extra}）"))


def expect_run(res, analyzed, reused, label):
    check(res["ok"] and res["analyzed"] == analyzed and res["reused"] == reused,
          f"{label}: 分析 {analyzed} 张、复用 {reused} 张（实际 {res['analyzed']} / {res['reused']}）")


def run_all():
    print("A. 两个子文件夹里各有一张 DSC_0001，改判过留下的那张，另一张移走以后重新分析")
    a = Shoot("shoot_a")
    a.put("仪式/DSC_0001.JPG"); a.put("晚宴/DSC_0001.JPG"); a.put("仪式/DSC_0002.JPG")
    expect_run(a.analyze(), 3, 0, "第一次")
    expect_ids(a, {"仪式/DSC_0001.JPG": "仪式_DSC_0001", "晚宴/DSC_0001.JPG": "晚宴_DSC_0001",
                   "仪式/DSC_0002.JPG": "DSC_0002"}, "第一次（新场次照老规矩起名）")
    a.write("overrides.json", {"仪式_DSC_0001": "精选", "DSC_0002": "废片"})
    a.write("client_picks.json", ["仪式_DSC_0001"])
    a.rm("晚宴/DSC_0001.JPG")
    expect_run(a.analyze(), 0, 2, "移走以后")
    expect_ids(a, {"仪式/DSC_0001.JPG": "仪式_DSC_0001", "仪式/DSC_0002.JPG": "DSC_0002"},
               "移走以后（不变回 DSC_0001）")
    v = a.verdicts()
    check(v.get("仪式_DSC_0001") == "精选" and v.get("DSC_0002") == "废片",
          f"改判还对得上：仪式_DSC_0001 精选、DSC_0002 废片（实际 {v}）")

    print("A2. 同上，但旧结果是别的分析版本写的（整场重分析）：id 照样沿用")
    a2 = Shoot("shoot_a2")
    a2.put("仪式/DSC_0001.JPG"); a2.put("晚宴/DSC_0001.JPG"); a2.put("仪式/DSC_0002.JPG")
    expect_run(a2.analyze(), 3, 0, "第一次")
    a2.write("overrides.json", {"仪式_DSC_0001": "精选"})
    a2.edit("layer1_results.json", lambda j: j.update(analysis_version=1))
    a2.rm("晚宴/DSC_0001.JPG")
    expect_run(a2.analyze(), 2, 0, "版本对不上 → 整场重分析")
    expect_ids(a2, {"仪式/DSC_0001.JPG": "仪式_DSC_0001", "仪式/DSC_0002.JPG": "DSC_0002"}, "重分析以后 id 不变")
    check(a2.verdicts().get("仪式_DSC_0001") == "精选", "改判还对得上")

    print("A3. 整场重分析时那张解不开（掉出 manifest 的 photos 一次），换回好的再分析：id 还是 仪式_DSC_0001")
    a3 = Shoot("shoot_a3")
    a3.put("仪式/DSC_0001.JPG"); a3.put("晚宴/DSC_0001.JPG"); a3.put("仪式/DSC_0002.JPG")
    expect_run(a3.analyze(), 3, 0, "第一次")
    a3.write("overrides.json", {"仪式_DSC_0001": "精选"})
    a3.edit("layer1_results.json", lambda j: j.update(analysis_version=1))
    a3.rm("晚宴/DSC_0001.JPG")
    put_junk(a3.root, "仪式/DSC_0001.JPG")
    res = a3.analyze()
    check(res["failed"] == ["仪式_DSC_0001"], f"整场重分析，解不开的那张报 仪式_DSC_0001（实际 {res['failed']}）")
    a3.put("仪式/DSC_0001.JPG")
    expect_run(a3.analyze(), 1, 1, "换回解得开的")
    expect_ids(a3, {"仪式/DSC_0001.JPG": "仪式_DSC_0001", "仪式/DSC_0002.JPG": "DSC_0002"},
               "掉出过一次还叫 仪式_DSC_0001（不变回 DSC_0001）")
    check(a3.verdicts().get("仪式_DSC_0001") == "精选", "改判还对得上")

    print("B. 主机位在子文件夹里、改判过，后来放进号码重叠的副机位子文件夹")
    b = Shoot("shoot_b")
    b.put("主机位/DSCF0001.JPG"); b.put("主机位/DSCF0002.JPG")
    expect_run(b.analyze(), 2, 0, "第一次")
    expect_ids(b, {"主机位/DSCF0001.JPG": "DSCF0001", "主机位/DSCF0002.JPG": "DSCF0002"}, "第一次")
    b.write("overrides.json", {"DSCF0001": "精选", "DSCF0002": "废片"})
    b.write("client_picks.json", ["DSCF0002"])
    b.put("副机位/DSCF0001.JPG"); b.put("副机位/DSCF0003.JPG")
    expect_run(b.analyze(), 2, 2, "加了副机位")
    expect_ids(b, {"主机位/DSCF0001.JPG": "DSCF0001", "主机位/DSCF0002.JPG": "DSCF0002",
                   "副机位/DSCF0001.JPG": "副机位_DSCF0001", "副机位/DSCF0003.JPG": "DSCF0003"},
               "加了副机位（主机位不改名，只有新来的带路径）")
    v = b.verdicts()
    check(v.get("DSCF0001") == "精选" and v.get("DSCF0002") == "废片",
          f"改判还对得上：DSCF0001 精选、DSCF0002 废片（实际 DSCF0001={v.get('DSCF0001')} DSCF0002={v.get('DSCF0002')}）")
    print("B2. 接着在主机位 JPG 旁边补拷 RAF（主文件换成 RAF）：按 decode_path 认")
    put_junk(b.root, "主机位/DSCF0001.RAF")   # 解码走 JPG，RAF 只是 XMP 跟着的主文件，内容随便
    expect_run(b.analyze(), 0, 4, "补了 RAF")
    by_raw, by_decode = b.ids()
    check(by_raw.get("主机位/DSCF0001.RAF") == "DSCF0001" and by_decode.get("主机位/DSCF0001.JPG") == "DSCF0001",
          f"主机位 RAF+JPG 一张照片、还叫 DSCF0001（实际 raw→{by_raw.get('主机位/DSCF0001.RAF')}）")
    print("B3. 再把 JPG 删掉只剩 RAF：按 raw_path 认（RAF 是随机字节解不开，报失败的那张还叫 DSCF0001）")
    b.rm("主机位/DSCF0001.JPG")
    res = b.analyze()
    check(res["failed"] == ["DSCF0001"], f"失败的是 DSCF0001，不是 主机位_DSCF0001（实际 {res['failed']}）")
    print("B4. 再跑一次：上一次失败的那张没进 manifest 的 photos，id 也记着（副机位/DSCF0001 还在，不变成 主机位_DSCF0001）")
    with open(os.path.join(b.session, "manifest.json")) as f:
        idonly = {os.path.relpath(os.path.realpath(p["raw_path"]), os.path.realpath(b.root)): p["id"]
                  for p in json.load(f).get("photos_without_results", [])}
    check(idonly == {"主机位/DSCF0001.RAF": "DSCF0001"}, f"manifest 的 photos_without_results 记着失败的那张（实际 {idonly}）")
    res = b.analyze()
    check(res["failed"] == ["DSCF0001"], f"第二次失败的还叫 DSCF0001（实际 {res['failed']}）")

    print("C. 子文件夹里的 DSCF0001 改判过，根目录后来放进一张同名的")
    c = Shoot("shoot_c")
    c.put("主机位/DSCF0001.JPG"); c.put("主机位/DSCF0002.JPG")
    expect_run(c.analyze(), 2, 0, "第一次")
    c.write("overrides.json", {"DSCF0001": "精选"})
    sha_before = c.preview_sha("DSCF0001")
    c.put("DSCF0001.JPG")
    expect_run(c.analyze(), 1, 2, "根目录加了同名的")
    expect_ids(c, {"主机位/DSCF0001.JPG": "DSCF0001", "主机位/DSCF0002.JPG": "DSCF0002", "DSCF0001.JPG": "DSCF0001_2"},
               "根目录新来的拿 DSCF0001_2，不顶替原来那张")
    check(sha_before is not None and c.preview_sha("DSCF0001") == sha_before, "previews/DSCF0001.jpg 没被新来的那张盖掉")
    check(c.preview_sha("DSCF0001_2") is not None, "新来的那张有自己的预览图")
    check(c.verdicts().get("DSCF0001") == "精选", "改判还在原来那张上")
    # DSCF0001_2 末尾的 2 是起名加的后缀，不是文件号（文件是 DSCF0001.JPG）：客户回「0002」只认 DSCF0002。
    r = c.client_import("0002")
    check(r.get("认出") == "DSCF0002" and r.get("没认出") == "-",
          f"客户回 0002 认成 DSCF0002，DSCF0001_2 不算 2 号（实际 认出 {r.get('认出')} / 没认出 {r.get('没认出')}）")
    r = c.client_import("0001")
    check(r.get("认出") == "-" and "好几张" in (r.get("没认出") or ""),
          f"客户回 0001：两张都是 1 号，报好几张（实际 认出 {r.get('认出')} / 没认出 {r.get('没认出')}）")

    print("D. 对照：根目录 DSCF0001 + 后来加 B/DSCF0001（以前就不改名）")
    d = Shoot("shoot_d")
    d.put("DSCF0001.JPG"); d.put("DSCF0002.JPG")
    expect_run(d.analyze(), 2, 0, "第一次")
    d.put("B/DSCF0001.JPG")
    expect_run(d.analyze(), 1, 2, "加了 B")
    expect_ids(d, {"DSCF0001.JPG": "DSCF0001", "DSCF0002.JPG": "DSCF0002", "B/DSCF0001.JPG": "B_DSCF0001"}, "id 不变")

    print("E. 老场次：manifest 里的 id 不是现在这套规矩起的（老版本只带一级文件夹、Python 管线没写 photo_dir），原样留着")
    e = Shoot("shoot_e")
    e.put("仪式/JPG/DSC_0005.JPG"); e.put("DSC_0006.JPG")
    expect_run(e.analyze(), 2, 0, "第一次")


    def legacy_manifest(j):
        j.pop("photo_dir", None)
        for p in j["photos"]:
            if p["id"] == "DSC_0005":
                p["id"], p["preview_path"] = "JPG_DSC_0005", "previews/JPG_DSC_0005.jpg"


    def legacy_layer1(j):
        for r in j["results"]:
            if r["id"] == "DSC_0005":
                r["id"] = "JPG_DSC_0005"


    e.edit("manifest.json", legacy_manifest)
    e.edit("layer1_results.json", legacy_layer1)
    os.rename(os.path.join(e.session, "previews", "DSC_0005.jpg"), os.path.join(e.session, "previews", "JPG_DSC_0005.jpg"))
    e.write("overrides.json", {"JPG_DSC_0005": "精选"})
    expect_run(e.analyze(), 0, 2, "老场次再跑一次（全部复用）")
    expect_ids(e, {"仪式/JPG/DSC_0005.JPG": "JPG_DSC_0005", "DSC_0006.JPG": "DSC_0006"}, "老 id 原样留着")
    check(e.verdicts().get("JPG_DSC_0005") == "精选", "老 id 上的改判还在")

    print("F. 同一个文件夹里 IMG_0001.JPG + IMG_0001.PNG（不是一对，PNG 单算 IMG_0001_png），之后撞名、删掉 JPG")
    f_ = Shoot("shoot_f")
    f_.put("仪式/IMG_0001.JPG"); f_.put("仪式/IMG_0001.PNG", "png")
    expect_run(f_.analyze(), 2, 0, "第一次")
    expect_ids(f_, {"仪式/IMG_0001.JPG": "IMG_0001", "仪式/IMG_0001.PNG": "IMG_0001_png"}, "第一次")
    f_.write("overrides.json", {"IMG_0001": "精选", "IMG_0001_png": "废片"})
    f_.put("晚宴/IMG_0001.JPG")
    expect_run(f_.analyze(), 1, 2, "加了 晚宴/IMG_0001")
    expect_ids(f_, {"仪式/IMG_0001.JPG": "IMG_0001", "仪式/IMG_0001.PNG": "IMG_0001_png", "晚宴/IMG_0001.JPG": "晚宴_IMG_0001"},
               "仪式两张都不改名")
    f_.rm("仪式/IMG_0001.JPG")
    expect_run(f_.analyze(), 0, 2, "删掉 仪式/IMG_0001.JPG")
    expect_ids(f_, {"仪式/IMG_0001.PNG": "IMG_0001_png", "晚宴/IMG_0001.JPG": "晚宴_IMG_0001"},
               "PNG 成了这个位置唯一的一张，还叫 IMG_0001_png（同一个文件 id 不变）")
    check(f_.verdicts().get("IMG_0001_png") == "废片", "PNG 的改判还在")

    print("G. 换了格式（晚宴/DSC_0009.JPG 换成 .PNG），同时另一张同名的被移走：按去掉扩展名的位置认")
    g = Shoot("shoot_g")
    g.put("仪式/DSC_0009.JPG"); g.put("晚宴/DSC_0009.JPG")
    expect_run(g.analyze(), 2, 0, "第一次")
    g.write("overrides.json", {"晚宴_DSC_0009": "精选"})
    g.rm("晚宴/DSC_0009.JPG"); g.put("晚宴/DSC_0009.PNG", "png"); g.rm("仪式/DSC_0009.JPG")
    expect_run(g.analyze(), 1, 0, "换了格式（内容变了，重分析）")
    expect_ids(g, {"晚宴/DSC_0009.PNG": "晚宴_DSC_0009"}, "还叫 晚宴_DSC_0009，不变成 DSC_0009")
    check(g.verdicts().get("晚宴_DSC_0009") == "精选", "改判还在")

    print("H. 拍摄文件夹在符号链接底下（/var → /private/var），后加同名子文件夹：id 照样不变")
    h = Shoot("shoot_h", base=LINKED_WORK)
    check(h.root != os.path.realpath(h.root), f"H 组的路径没解析过符号链接（{h.root}）")
    h.put("A/DSCF0001.JPG"); h.put("A/DSCF0002.JPG")
    expect_run(h.analyze(), 2, 0, "第一次")
    first, _ = h.ids()
    h.write("overrides.json", {first.get("A/DSCF0001.JPG", "?"): "精选"})
    h.put("B/DSCF0001.JPG")
    expect_run(h.analyze(), 1, 2, "加了 B")
    second, _ = h.ids()
    check(all(second.get(rel) == pid for rel, pid in first.items()), f"A 的两张 id 不变（{first} → {second}）")
    check(len(set(second.values())) == 3, "三张 id 各不相同")
    check(h.verdicts().get(first.get("A/DSCF0001.JPG")) == "精选", "改判还对得上")

    print("I. 老版本已经改过名的场次（同名那张移走以后留下的变回 DSC_0001，改判还挂在 仪式_DSC_0001 上）：打开场次时按路径对回来")
    s = Shoot("shoot_i")
    s.put("仪式/DSC_0001.JPG"); s.put("晚宴/DSC_0001.JPG"); s.put("仪式/DSC_0002.JPG")
    s.put("仪式/DSC_0007.JPG"); s.put("晚宴/DSC_0007.JPG")
    s.put("a/b/DSC_0003.JPG"); s.put("a_b/DSC_0003.JPG")
    expect_run(s.analyze(), 7, 0, "第一次")
    by_raw, _ = s.ids()
    check(by_raw.get("仪式/DSC_0001.JPG") == "仪式_DSC_0001" and by_raw.get("仪式/DSC_0007.JPG") == "仪式_DSC_0007",
          f"第一次照老规矩起名（实际 {by_raw}）")
    ab = [rel for rel in ("a/b/DSC_0003.JPG", "a_b/DSC_0003.JPG") if by_raw.get(rel) == "a_b_DSC_0003"]
    check(len(ab) == 1, f"a/b 和 a_b 两张拼出来都是 a_b_DSC_0003，一张拿 _2（实际 {by_raw}）")
    # 照老版本的样子改坏：晚宴那两张移走（purge 掉它们的行），仪式/DSC_0001 改名成 DSC_0001；
    # a_b_DSC_0003 那张也改个名，让 a_b_DSC_0003 这个键对上两张照片的路径（不猜）。
    s.rm("晚宴/DSC_0001.JPG"); s.rm("晚宴/DSC_0007.JPG")
    renames = {"仪式_DSC_0001": "DSC_0001", "a_b_DSC_0003": "DSC_0003"}
    gone = {"晚宴_DSC_0001", "晚宴_DSC_0007"}

    def damage(rows, preview):
        out = []
        for p in rows:
            if p["id"] in gone:
                continue
            if p["id"] in renames:
                p["id"] = renames[p["id"]]
                if preview:
                    p["preview_path"] = os.path.join(s.session, "previews", p["id"] + ".jpg")
            out.append(p)
        return out


    s.edit("manifest.json", lambda j: j.update(photos=damage(j["photos"], True)))
    s.edit("layer1_results.json", lambda j: j.update(results=damage(j["results"], False)))
    for old, new in renames.items():
        os.rename(os.path.join(s.session, "previews", old + ".jpg"), os.path.join(s.session, "previews", new + ".jpg"))
    overrides = {"仪式_DSC_0001": "精选",       # 带路径、唯一对上 仪式/DSC_0001 → 挪
                 "DSC_0007": "废片",            # 裸文件名（比如访达里删掉的根目录 DSC_0007）→ 不认
                 "仪式_DSC_0002": "可用", "DSC_0002": "废片",   # 目标自己有改判 → 不动
                 "a_b_DSC_0003": "精选"}        # 对上两张 → 不动
    s.write("overrides.json", overrides)
    s.write("accepted.json", ["仪式_DSC_0001"])
    s.write("client_picks.json", ["DSC_0007", "仪式_DSC_0001"])
    s.write("client_notes.json", {"仪式_DSC_0001": "去路人"})
    s.write("xmp_state.json", {"marks": {"仪式_DSC_0001": {"v": "精选", "s": 4, "c": True}}, "foreign": [],
                               "foreignRechecked": True})

    def read(name):
        with open(os.path.join(s.session, name)) as f:
            return json.load(f)


    v = s.verdicts()
    check(v.get("DSC_0001") == "精选" and v.get("DSC_0002") == "废片",
          f"打开以后改判对回来：DSC_0001 精选、DSC_0002 还是废片（实际 DSC_0001={v.get('DSC_0001')} DSC_0002={v.get('DSC_0002')}）")
    want = {"DSC_0001": "精选", "DSC_0007": "废片", "仪式_DSC_0002": "可用", "DSC_0002": "废片", "a_b_DSC_0003": "精选"}
    check(read("overrides.json") == want, f"overrides.json 只挪了 仪式_DSC_0001（实际 {read('overrides.json')}）")
    check(read("accepted.json") == ["DSC_0001"], f"accepted.json 跟着挪（实际 {read('accepted.json')}）")
    check(sorted(read("client_picks.json")) == ["DSC_0001", "DSC_0007"],
          f"client_picks.json：仪式_DSC_0001 挪成 DSC_0001，裸文件名的 DSC_0007 不动（实际 {read('client_picks.json')}）")
    check(read("client_notes.json") == {"DSC_0001": "去路人"}, f"客户备注跟着挪（实际 {read('client_notes.json')}）")
    xmp = read("xmp_state.json")
    check(sorted(xmp.get("marks", {})) == ["DSC_0001"] and xmp.get("foreignRechecked") is True,
          f"xmp_state.json 的记录挪到 DSC_0001（实际 {xmp}）")
    with open(os.path.join(s.session, "overrides.json"), "rb") as f:
        before = f.read()
    r = s.client_import("谢谢")
    check(r.get("客户选中") == "DSC_0001", f"再打开一次：客户选中是 DSC_0001（实际 {r.get('客户选中')}）")
    with open(os.path.join(s.session, "overrides.json"), "rb") as f:
        check(f.read() == before, "再打开一次什么也不改（overrides.json 一个字节没动）")

    print("I2. 这一次解不开的那张（只在 photos_without_results 里）不算孤儿：它的改判不挪给同一个位置上的 PNG")
    s2 = Shoot("shoot_i2")
    s2.put("仪式/IMG_0009.JPG"); s2.put("晚宴/IMG_0009.JPG"); s2.put("仪式/IMG_0009.PNG", "png")
    expect_run(s2.analyze(), 3, 0, "第一次")
    expect_ids(s2, {"仪式/IMG_0009.JPG": "仪式_IMG_0009", "晚宴/IMG_0009.JPG": "晚宴_IMG_0009",
                    "仪式/IMG_0009.PNG": "IMG_0009_png"}, "第一次")
    s2.write("overrides.json", {"仪式_IMG_0009": "精选"})
    put_junk(s2.root, "仪式/IMG_0009.JPG")
    res = s2.analyze()
    check(res["failed"] == ["仪式_IMG_0009"], f"解不开的是 仪式_IMG_0009（实际 {res['failed']}）")
    s2.verdicts()
    with open(os.path.join(s2.session, "overrides.json")) as f:
        got = json.load(f)
    check(got == {"仪式_IMG_0009": "精选"}, f"改判还挂在 仪式_IMG_0009 上，没挪给 IMG_0009_png（实际 {got}）")

    run_edge_groups()


def unparsed(text):
    """--verdicts 里「没进网格 N 张: a, b」那行 → (N, {a, b})；没有这行 = (0, set())。"""
    m = re.search(r"^没进网格 (\d+) 张: (.*)$", text, re.M)
    return (int(m.group(1)), set(m.group(2).split(", "))) if m else (0, set())


def photo_count(text):
    m = re.search(r"^照片 (\d+) ", text, re.M)
    return int(m.group(1)) if m else -1


def run_edge_groups():
    """不规矩的输入（优化分析 2026-11-18 edge 维度）：EC-01 / EC-03 / EC-02 / EC-06 / EC-04。纯函数那一半在 --session-input-selftest。"""
    print("J. 解不开的、取消时没轮到的照片有痕迹（EC-01）；manifest / layer1 一行字段类型不对只丢那一行，重新分析补得回（EC-03）")
    j = Shoot("shoot_j")
    for n in range(5):
        j.put(f"J_{n}.JPG")
    put_junk(j.root, "J_bad.JPG")
    res = j.analyze()
    check(res["failed"] == ["J_bad"], f"解不开的是 J_bad（实际 {res['failed']}）")
    out = j.verdicts_text()
    check(photo_count(out) == 5 and unparsed(out) == (1, {"J_bad"}),
          f"之后打开也看得到：照片 5、没进网格 1 张 J_bad（实际 照片 {photo_count(out)}、{unparsed(out)}）")

    def cancel_like(m):
        # 取消分析时引擎写的样子：没轮到的那张不在 photos 里，只在 photos_without_results 里记 id 和路径
        row = next(p for p in m["photos"] if p["id"] == "J_4")
        m["photos"] = [p for p in m["photos"] if p["id"] != "J_4"]
        m.setdefault("photos_without_results", []).append(
            {k: row[k] for k in ("id", "raw_path", "decode_path")})

    j.edit("manifest.json", cancel_like)
    j.edit("layer1_results.json", lambda f: f.update(results=[r for r in f["results"] if r["id"] != "J_4"]))
    out = j.verdicts_text()
    check(photo_count(out) == 4 and unparsed(out) == (2, {"J_4", "J_bad"}),
          f"取消时没轮到的也算：照片 4、没进网格 2 张 J_4 J_bad（实际 照片 {photo_count(out)}、{unparsed(out)}）")

    def bad_iso(m):
        next(p for p in m["photos"] if p["id"] == "J_1")["exif"]["iso"] = "四百"

    def bad_sharpness(f):
        next(r for r in f["results"] if r["id"] == "J_2")["sharpness"] = "高"

    j.edit("manifest.json", bad_iso)
    j.edit("layer1_results.json", bad_sharpness)
    out = j.verdicts_text()
    check(photo_count(out) == 2 and unparsed(out) == (4, {"J_1", "J_2", "J_4", "J_bad"}),
          f"manifest 一行 iso 是字符串、layer1 一行锐度是字符串：只丢这两张，不是整场空（实际 照片 {photo_count(out)}、{unparsed(out)}）")
    res = j.analyze()
    expect_run(res, 3, 2, "重新分析：坏的两行和没轮到的那张重算，其余复用")
    out = j.verdicts_text()
    check(photo_count(out) == 5 and unparsed(out) == (1, {"J_bad"}),
          f"补回来了：照片 5、没进网格只剩 J_bad（实际 照片 {photo_count(out)}、{unparsed(out)}）")
    with open(os.path.join(j.session, "manifest.json")) as f:
        iso = next(p for p in json.load(f)["photos"] if p["id"] == "J_1")["exif"].get("iso")
    check(iso != "四百", f"重写的 manifest 里 J_1 的 iso 不再是坏的那个（实际 {iso!r}）")

    print("K. 分析后在访达里改名 / 挪子文件夹（EC-02）：按文件大小 + 修改时间认回原来的 id，改判、客户选中跟着回来")
    k = Shoot("shoot_k")
    t0 = 1_700_000_000
    for n in range(7):
        p = k.put(f"K_{n}.JPG")
        os.utime(p, (t0 + 10 * n, t0 + 10 * n))   # 修改时间各差 10 秒：随机图碰巧一样大也不会被当成同一张
    # 一对内容、大小、修改时间都一样的（同一秒连拍的无损 RAW 就是这样）：都改名以后认不出是谁，不猜
    twin = k.put("K_twin_a.JPG")
    shutil.copyfile(twin, os.path.join(k.root, "K_twin_b.JPG"))
    for name in ("K_twin_a.JPG", "K_twin_b.JPG"):
        os.utime(os.path.join(k.root, name), (t0 + 500, t0 + 500))
    expect_run(k.analyze(), 9, 0, "第一次")
    k.write("overrides.json", {"K_1": "精选", "K_2": "废片", "K_3": "精选", "K_5": "废片", "K_6": "精选",
                               "K_twin_a": "精选"})
    k.write("client_picks.json", ["K_2", "K_4"])
    os.rename(os.path.join(k.root, "K_1.JPG"), os.path.join(k.root, "新名_1.JPG"))
    os.makedirs(os.path.join(k.root, "客户"))
    os.rename(os.path.join(k.root, "K_2.JPG"), os.path.join(k.root, "客户", "renamed_2.JPG"))
    os.rename(os.path.join(k.root, "K_6.JPG"), os.path.join(k.root, "K_6 改.jpg"))
    shutil.copy2(os.path.join(k.root, "K_3.JPG"), os.path.join(k.root, "K_3 副本.JPG"))   # 原件还在：副本不认
    k.rm("K_5.JPG")
    os.rename(os.path.join(k.root, "K_twin_a.JPG"), os.path.join(k.root, "双_a.JPG"))
    os.rename(os.path.join(k.root, "K_twin_b.JPG"), os.path.join(k.root, "双_b.JPG"))
    res = k.analyze()
    check(res["ok"] and res["analyzed"] == 3 and res["reused"] == 6,
          f"改了名的三张原样复用，副本和认不出的两张重算：分析 3、复用 6（实际 {res['analyzed']} / {res['reused']}）")
    check(sorted(res["refound"]) == ["K_1", "K_2", "K_6"], f"认回 K_1 K_2 K_6（实际 {res['refound']}）")
    expect_ids(k, {"K_0.JPG": "K_0", "新名_1.JPG": "K_1", "客户/renamed_2.JPG": "K_2", "K_3.JPG": "K_3",
                   "K_3 副本.JPG": "K_3 副本", "K_4.JPG": "K_4", "K_6 改.jpg": "K_6",
                   "双_a.JPG": "双_a", "双_b.JPG": "双_b"}, "改名以后")
    v = k.verdicts()
    check(v.get("K_1") == "精选" and v.get("K_2") == "废片" and v.get("K_6") == "精选",
          f"改判跟着回来：K_1 精选、K_2 废片、K_6 精选（实际 {v.get('K_1')} / {v.get('K_2')} / {v.get('K_6')}）")
    r = k.client_import("谢谢")
    check(set((r.get("客户选中") or "").split()) == {"K_2", "K_4"}, f"客户选中还是 K_2 K_4（实际 {r.get('客户选中')}）")
    out = k.verdicts_text("--accept-all")
    m = re.search(r"人工改判 (\d+) 条", out)
    check(m is not None and int(m.group(1)) == 4,
          "「人工改判」只数现有照片：K_1 K_2 K_3 K_6 四条，删掉的 K_5、认不出的 K_twin_a 不算"
          f"（实际 {m.group(1) if m else out[-300:]}）")

    print("L. 文件名很长（到文件系统上限 255 个字符）照常分析；名字像照片的文件夹不算一张、里面的照常分析（EC-06）")
    l_ = Shoot("shoot_l")
    names = ["A" * 240, "B" * 251, "汉" * 235, "ok"]
    for name in names:
        l_.put(name + ".JPG")
    l_.put("客户挑的.jpg/inner.JPG")
    res = l_.analyze()
    check(res["ok"] and res["failed"] == [] and res["analyzed"] == 5,
          "5 张都分析成（以前主干 ≥ 232 的报失败、文件夹报一张失败）"
          f"（实际 分析 {res['analyzed']}、失败 {[n if len(n) < 20 else n[0] + '×' + str(len(n)) for n in res['failed']]}）")
    def short(n):
        return n if len(n) < 20 else f"{n[0]}×{len(n)}"

    by_raw, _ = l_.ids()
    want = {**{n + ".JPG": n for n in names}, "客户挑的.jpg/inner.JPG": "inner"}
    wrong = [short(rel) for rel, pid in want.items() if by_raw.get(rel) != pid]
    check(not wrong and len(by_raw) == len(want),
          f"id 就是文件名主干（A×240、B×251、汉×235、ok），文件夹里的叫 inner（不对的 {wrong}，共 {len(by_raw)} 张）")
    missing = [short(n) for n in names if l_.preview_sha(n) is None]
    check(not missing, f"长名字的预览图都写出来了（没写出来的 {missing}）")
    leftovers = [f for f in os.listdir(os.path.join(l_.session, "previews")) if f.endswith(".tmp")]
    check(not leftovers, f"previews 里没有留下临时文件（实际 {leftovers}）")

    print("M. thresholds.json 手改出离谱值（EC-04）：--verdicts 不崩，按滑杆两头判")
    j.write("thresholds.json", {"sharpness": 45, "faceQuality": 0.3, "exposure": 0.15, "takeGap": 1e19})
    out = j.verdicts_text()
    check(not out.startswith("rc=") and "场 (间隔≤60s)" in out, f"同一场最大间隔 1e19 → 60 秒，不崩（实际 {out[:200]!r}）")
    j.write("thresholds.json", {"sharpness": -1e30, "focus": 1e19, "faceQuality": 99, "exposure": -5})
    out = j.verdicts_text("--per-photo")
    check(not out.startswith("rc=") and "阈值: 对焦 150.0 · 曝光裁切 0.005 · 人脸质量 1.0" in out,
          f"对焦 1e19、曝光 -5、人脸质量 99 → 夹到 150 / 0.005 / 1（实际 {out[-300:]!r}）")

def read_json(shoot, name, default=None):
    try:
        with open(os.path.join(shoot.session, name)) as f:
            return json.load(f)
    except FileNotFoundError:
        return default


def run_loss_groups():
    print("N. RAW+JPG 里 JPG 截断 / 0 字节：从 RAW 解、按画面判，单独说 JPG 坏了")
    n = Shoot("shoot_n")
    for i, name in enumerate(["ok", "trunc", "zero"]):
        dng(os.path.join(n.root, name + ".dng"), f"2026:03:21 11:0{i}:00", 500 + i)
        convert(os.path.join(n.root, name + ".dng"), os.path.join(n.root, name + ".jpg"), "jpeg")
    good = os.path.join(WORK, "n-trunc-good.jpg")
    shutil.copy2(os.path.join(n.root, "trunc.jpg"), good)
    cut(os.path.join(n.root, "trunc.jpg"), 0.5)
    cut(os.path.join(n.root, "zero.jpg"), 0.0)
    res = n.analyze()
    check(res["ok"] and res["analyzed"] == 3 and res["failed"] == [] and res["corrupt"] == [],
          f"三张都进网格、没有判文件损坏的（实际 分析 {res['analyzed']}、失败 {res['failed']}、损坏 {res['corrupt']}）")
    check(sorted(res["broken_jpg"]) == ["trunc", "zero"], f"单独点名 JPG 坏了的两张（实际 {res['broken_jpg']}）")
    by_raw, by_decode = n.ids()
    check(by_decode.get("trunc.dng") == "trunc" and by_decode.get("zero.dng") == "zero" and by_decode.get("ok.jpg") == "ok",
          f"坏的两张从 RAW 解，好的照旧用 JPG（实际 {sorted(by_decode)}）")
    out = n.verdicts_text("--per-photo")
    check("理由 文件损坏" not in out and "JPG 坏了（RAW 可用）2 张" in out,
          f"打开这一场：没有「文件损坏」的废片，写着 JPG 坏了 2 张（实际 {out[-500:]!r}）")
    expect_run(n.analyze(), 0, 3, "再跑一次（坏的那两张原样复用）")
    shutil.copy2(good, os.path.join(n.root, "trunc.jpg"))
    res = n.analyze()
    check(res["analyzed"] == 1 and res["broken_jpg"] == ["zero"] and n.ids()[1].get("trunc.jpg") == "trunc",
          f"重新拷了一张好的：只重算这张、换回从 JPG 解（实际 分析 {res['analyzed']}、坏 JPG {res['broken_jpg']}）")
    # 老版本分析的样子：按坏 JPG 解、判了文件损坏。重新分析改从 RAW 看。
    jpg = os.path.join(n.root, "zero.jpg")
    with open(good, "rb") as f:
        head = f.read()
    with open(jpg, "wb") as f:
        f.write(head[:len(head) // 2])
    stamp = os.stat(jpg)

    def old_manifest(j):
        for p in j["photos"]:
            if p["id"] == "zero":
                p["decode_path"] = jpg
                p.pop("broken_jpg_path", None)

    def old_layer1(j):
        for row in j["results"]:
            if row["id"] == "zero":
                row.update(src_size=stamp.st_size, src_mtime=stamp.st_mtime, file_corrupt=True)
                for key in ("broken_jpg_size", "broken_jpg_mtime", "raw_size", "raw_mtime"):
                    row.pop(key, None)

    n.edit("manifest.json", old_manifest)
    n.edit("layer1_results.json", old_layer1)
    res = n.analyze()
    check(res["analyzed"] == 1 and res["broken_jpg"] == ["zero"] and res["corrupt"] == []
          and n.ids()[1].get("zero.dng") == "zero",
          f"老结果里按坏 JPG 判的那张重算、改从 RAW 解（实际 分析 {res['analyzed']}、损坏 {res['corrupt']}）")

    print("O. 同一个路径换了另一张同名照片：旧记录不沿用、另存备份；原地存回过的保住")
    o = Shoot("shoot_o")
    for i, name in enumerate(["A", "B", "C", "D"]):
        shot(o, name + ".JPG", i, 600 + i)
    expect_run(o.analyze(), 4, 0, "第一次")
    o.write("overrides.json", {"A": "精选", "B": "废片", "C": "精选", "D": "废片"})
    o.write("client_picks.json", ["A", "C"])
    o.write("client_notes.json", {"A": "去路人", "C": "瘦脸"})
    shot(o, "A.JPG", 30, 900)                          # 另一张：拍摄时间、大小都不同
    append(os.path.join(o.root, "B.JPG"), b"\0" * 512)  # 原地存回：大小变、拍摄时间不变
    r = subprocess.run([BIN, "--export-xmp", o.root], env=env_for(o.data), capture_output=True, text=True, timeout=300)
    check(not os.path.exists(os.path.join(o.root, "A.xmp")),
          "没重新分析就写 XMP：换掉的 A 旁边不写")
    check(os.path.exists(os.path.join(o.root, "B.xmp")) and os.path.exists(os.path.join(o.root, "C.xmp")),
          "原地存回过的 B、没动过的 C 照写")
    check("和分析时不是同一个文件" in r.stdout and re.search(r"没写 XMP: A\b", r.stdout) is not None,
          f"点名说 A 没写（实际 {r.stdout[-500:]!r}）")
    res = o.analyze()
    check(res["replaced"] == ["A"], f"认出换过的只有 A（实际 {res['replaced']}）")
    check(read_json(o, "overrides.json") == {"B": "废片", "C": "精选", "D": "废片"},
          f"A 的旧改判拿掉，B（原地存回）C D 的还在（实际 {read_json(o, 'overrides.json')}）")
    check(read_json(o, "client_picks.json") == ["C"] and read_json(o, "client_notes.json") == {"C": "瘦脸"},
          f"A 的客户选中、备注也拿掉（实际 {read_json(o, 'client_picks.json')} {read_json(o, 'client_notes.json')}）")
    backup = res["backup"]
    saved = None
    if backup and os.path.exists(os.path.join(backup, "overrides.json")):
        with open(os.path.join(backup, "overrides.json")) as f:
            saved = json.load(f)
    check(saved is not None and saved.get("A") == "精选", f"旧记录另存了一份（{backup}）")
    check(o.verdicts().get("A") != "精选" and o.verdicts().get("B") == "废片", "打开这一场：A 按新照片自动判，B 还是废片")
    # 隔了一批才轮到同一个编号：D 先移走（分析一次），以后来一张同名的别的照片，旧改判照样不套上去。
    o.rm("D.JPG")
    o.analyze()
    shot(o, "D.JPG", 45, 950)
    res = o.analyze()
    check(res["replaced"] == ["D"] and "D" not in (read_json(o, "overrides.json") or {}),
          f"移走以后隔一次又来一张同名的：也认得出换过（实际 {res['replaced']} {read_json(o, 'overrides.json')}）")

    print("P. 读不了的子文件夹、链接进来的子文件夹：说清楚没读")
    p = Shoot("shoot_p")
    p.put("A.JPG"); p.put("锁住的/B.JPG")
    outside = os.path.join(WORK, "p-outside")
    put(outside, "C.JPG")
    os.symlink(outside, os.path.join(p.root, "链进来的"))
    locked = os.path.join(p.root, "锁住的")
    os.chmod(locked, 0)
    try:
        res = p.analyze()
        check(res["analyzed"] == 1, f"只分析得到 A（实际 {res['analyzed']}）")
        check(sorted(res["skipped"]) == ["链进来的 [link]", "锁住的 [unreadable]"],
              f"没读的两个子文件夹点名（实际 {res['skipped']}）")
        out = p.verdicts_text()
        check("2 个子文件夹没读" in out, f"打开这一场也说得出来（实际 {out[:600]!r}）")
    finally:
        os.chmod(locked, 0o755)

    print("Q. 截断的 PNG / HEIC 认作文件损坏，完整的不误判")
    q = Shoot("shoot_q")
    names = ["pngok", "pngtail", "pngcut"]
    for i, name in enumerate(names):
        shot(q, name + ".png", 10 + i, 700 + i, "png")
    append(os.path.join(q.root, "pngtail.png"), b"\x11" * 100000)
    cut(os.path.join(q.root, "pngcut.png"), 0.6)
    raw = os.path.join(SRC, "shot-800.dng")
    dng(raw, "2026:03:21 10:20:00", 800)
    heic = convert(raw, os.path.join(q.root, "heicok.heic"), "heic")
    if heic:
        shutil.copyfile(os.path.join(q.root, "heicok.heic"), os.path.join(q.root, "heiccut.heic"))
        cut(os.path.join(q.root, "heiccut.heic"), 0.9)
    else:
        print("  skip 这台机器编不出 HEIC（虚拟机），HEIF 的盒子判断在 --delivery-selftest 里测")
    res = q.analyze()
    want = sorted(["pngcut"] + (["heiccut"] if heic else []))
    check(sorted(res["corrupt"]) == want, f"文件损坏的只有截断的 {want}（实际 {res['corrupt']}、解不开 {res['failed']}）")

    print("R. 掉出「最近 15 场」以后文件夹改名：打开新路径还是原来那一场")
    base = Shoot("shoot_r")
    base.put("R_1.JPG"); base.put("R_2.JPG")
    expect_run(base.analyze(), 2, 0, "第一次")
    base.write("overrides.json", {"R_1": "精选"})

    def run(folder):
        return subprocess.run([BIN, "--analyze", folder], env=env_for(base.data),
                              capture_output=True, text=True, timeout=300)

    for i in range(16):
        other = os.path.join(WORK, f"shoot_r_other_{i}")
        put(other, "X.JPG")
        run(other)
    with open(os.path.join(base.data, "sessions.json")) as f:
        listed = [e["path"] for e in json.load(f)]
    check(len(listed) == 15 and base.root not in listed, f"第 17 场以后最早那场掉出了菜单（菜单里 {len(listed)} 场）")
    renamed = base.root + "_已交付"
    os.rename(base.root, renamed)
    base.root = renamed
    out = base.verdicts_text("--per-photo")
    check("照片 2 ·" in out and re.search(r"^  R_1 精选", out, re.M) is not None,
          f"打开改名以后的文件夹：两张照片、改判都在，不是空场次（实际 {out[:400]!r}）")


# 中途抛异常（比如分析失败、manifest 没写出来）也要删工作目录：它在 .build 底下，CI 会把 .build 整个缓存起来。
try:
    run_all()
    run_loss_groups()
finally:
    if os.environ.get("KEEP") == "1":
        print(f"工作目录留着: {WORK} {LINKED_WORK}")
    else:
        shutil.rmtree(WORK, ignore_errors=True)
        shutil.rmtree(LINKED_WORK, ignore_errors=True)
    shutil.rmtree(SOCK, ignore_errors=True)

print()
print("照片 id 稳定回归全部通过" if not failures else f"照片 id 稳定回归 {len(failures)} 项失败")
sys.exit(1 if failures else 0)
