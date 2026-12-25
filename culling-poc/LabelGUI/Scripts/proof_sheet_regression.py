#!/usr/bin/env python3
"""选片确认表端到端回归（无头，不要真照片）：套餐张数、每张备注、精修要求.csv、可选水印。

用 Fixtures/photot-session 的分析结果（21 张、精选 5 张）灌进临时数据目录，照片路径改到一个临时照片文件夹；
预览和原片是现造的图（Python 写 BMP，sips 转 JPEG），所以 CI 上也能跑。

    python3 Scripts/proof_sheet_regression.py <LabelGUI 可执行文件>

查的东西：
1. --proof-sheet：不设张数 / --quota 3 两张表；同一张预览两次导出的图逐字节一样；proof_sheets.json 新表带 lists、
   老字段不变；页面里有套餐张数、写备注的按钮。
2. --client-import：确认表复制格式「文件名 备注：…」、微信写法「7208 黑白」都读回备注，「修 3 处」不把第 3 张认进来；
   预览说带备注、超出套餐；--apply 存 client_notes.json，--undo 选中和备注一起回去；--clear 连备注一起清、能撤销。
3. --copy-originals：目标里写「精修要求.csv」（BOM、表头、转义）；再复制一次一模一样不再写；备注改了另存
   「精修要求-2.csv」，原来那份不动；CSV 按实际复制结果写（同名不同内容另存 -2 的写 -2 的名字，没复制成的不写）。
3b. 脸部特写（GP-03）：每格有「放大」，5 张精选每张一张从原片裁的特写（正方形、≤360）、两次导出逐字节一样、脚本还是 ES5；
   原片挪开的那张不加特写、照常导出，状态栏说「1 张原片读不到」。
4. --proof-sheet --with-watermark --signature：每张图都变了（脸部特写也画了角标）、张数和顺序不变、预览文件一个字节没动；
   没签名也没文字时不导（不悄悄导出不带水印的）；打印每张平均体积（bytesPerPhoto 的依据）。
5. 水印页只开了 EXIF 参数文字（默认模板）：原片没有 EXIF、外接盘没插时一张都画不上 → 不导、不记表、不报「带水印」；
   写一句自定义文字照样导。
6. 文件名首尾带空格 / 句点（另一场：fixture 里三张改名成「 前空格」「后空格 」「点结尾.」，EC-05）：--proof-sheet --ids 导出，
   照页面复制的格式（data-name 原样一行一个，带备注的「名字 备注：…」）拼回复，--client-import 三张都认、备注都在、
   没认出是空的；认不出的行（「谢谢」）在带表号的回复里列进没认出，不悄悄丢。
7. 微信里手打的回复：列表序号、「总共 2 张」「周六 3 点」、「(1)」不当表上编号；打错 / 不在这一场的第二个文件名进「没认出」，
   不变成前一张的备注；按编号认的逐个列出来；发过两张不一样的表时说清按哪一张认、--sheet 能换。

只写临时目录，跑完删掉。
"""
import base64
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FIX = os.path.join(ROOT, "Fixtures", "photot-session")

failures = []


def check(ok, name, detail=""):
    if ok:
        print("PASS " + name)
    else:
        failures.append(name)
        print("FAIL " + name + ((" → " + detail) if detail else ""))


def bmp(path, w, h, seed):
    """24 位 BMP：渐变 + 几块色块（每张不一样），sips 转成 JPEG。"""
    row_pad = (4 - (w * 3) % 4) % 4
    rows = []
    for y in range(h):
        row = bytearray()
        for x in range(w):
            r = (x * 255 // w + seed * 37) % 256
            g = (y * 255 // h + seed * 11) % 256
            b = ((x // 64 + y // 64 + seed) % 2) * 160 + 40
            row += bytes((b, g, r))
        row += b"\0" * row_pad
        rows.append(bytes(row))
    pixels = b"".join(reversed(rows))
    header = b"BM" + struct.pack("<IHHI", 54 + len(pixels), 0, 0, 54)
    info = struct.pack("<IiiHHIIiiII", 40, w, h, 1, 24, 0, len(pixels), 2835, 2835, 0, 0)
    with open(path, "wb") as f:
        f.write(header + info + pixels)


def jpeg(src_bmp, out, size=None):
    cmd = ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "85"]
    if size:
        cmd += ["-z", str(size[1]), str(size[0])]
    subprocess.run(cmd + [src_bmp, "--out", out], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def png_signature(path, w=360, h=120):
    """白字底透明的签名图（一块带边的白色横条）。"""
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        for x in range(w):
            inside = 10 <= x < w - 10 and 30 <= y < h - 30
            raw += bytes((255, 255, 255, 255 if inside else 0))
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def cells(html):
    """[(id, base64)]，按页面上的顺序。"""
    return re.findall(r'<div class="cell" data-name="([^"]*)" data-n="[0-9]+"><img src="data:image/jpeg;base64,([^"]+)"', html)


def sha(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    binary = os.path.abspath(sys.argv[1])
    work = tempfile.mkdtemp(prefix="proof-regression-")
    try:
        return run(binary, work)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def run(binary, work):
    data = os.path.join(work, "data")
    photos = os.path.join(work, "photos")
    dest = os.path.join(work, "精修")
    out = os.path.join(work, "out")
    for d in (data, photos, out):
        os.makedirs(d)
    env = dict(os.environ)
    env.update({
        "LABELGUI_DATA_DIR": data,
        "LABELGUI_NO_GUI": "1",
        "LABELGUI_LIVE_SOCK_ROOT": os.path.join(work, "sock"),
        "LABELGUI_MCP_OUT": os.path.join(work, "mcp-out"),
    })
    os.makedirs(env["LABELGUI_LIVE_SOCK_ROOT"])

    def lg(*args, ok=True):
        p = subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)
        if ok and p.returncode != 0:
            print(p.stdout + p.stderr)
        return p

    key = lg("--session-key", photos).stdout.strip()
    session = os.path.join(data, "sessions", key)
    os.makedirs(os.path.join(session, "previews"))
    with open(os.path.join(FIX, "manifest.json"), encoding="utf-8") as f:
        manifest = json.load(f)
    manifest["photo_dir"] = photos
    for p in manifest["photos"]:
        for field in ("raw_path", "decode_path"):
            p[field] = p[field].replace("/tmp/labelgui-fixture-photot", photos)
    with open(os.path.join(session, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False)
    shutil.copy(os.path.join(FIX, "layer1_results.json"), session)
    ids = [p["id"] for p in manifest["photos"]]
    # 预览 1024×683（和分析出来的一样大），原片 3000×2000（水印边距按原片换算）。
    for i, pid in enumerate(ids):
        src = os.path.join(work, pid + ".bmp")
        bmp(src, 1024, 683, i)
        jpeg(src, os.path.join(session, "previews", pid + ".jpg"))
        jpeg(src, os.path.join(photos, pid + ".JPG"), size=(3000, 2000))
        os.remove(src)
    preview_hash = {pid: sha(os.path.join(session, "previews", pid + ".jpg")) for pid in ids}

    # 1. 确认表：不设张数 / 套餐 3 张。
    a_html = os.path.join(out, "a.html")
    a = lg("--proof-sheet", photos, "--out", a_html)
    check(a.returncode == 0, "导出确认表（不设张数）", a.stdout + a.stderr)
    m = re.search(r"表号 (\S+) · 仅精选 · (\d+) 张: (.*)", a.stdout)
    check(m is not None and int(m.group(2)) == 5, "精选 5 张进了确认表", a.stdout)
    picks = m.group(3).split() if m else []
    sheet_a = m.group(1) if m else ""
    with open(a_html, encoding="utf-8") as f:
        page_a = f.read()
    check([c[0] for c in cells(page_a)] == picks, "页面上的照片和顺序跟记下的表一样")
    check("套餐含" not in page_a and "var QUOTA = 0;" in page_a, "不设张数：页面上不提套餐")
    check('id="nb1"' in page_a and "写备注" in page_a, "每格有「写备注」")

    b_html = os.path.join(out, "b.html")
    time.sleep(1.1)  # 表号是导出时间到秒：同一秒导两张会是同一个表号
    b = lg("--proof-sheet", photos, "--out", b_html, "--quota", "3")
    m = re.search(r"表号 (\S+) · 仅精选 · 5 张 · 套餐 3 张: ", b.stdout)
    check(b.returncode == 0 and m is not None, "导出确认表（--quota 3）", b.stdout + b.stderr)
    sheet_b = m.group(1) if m else ""
    with open(b_html, encoding="utf-8") as f:
        page_b = f.read()
    check("套餐含 3 张" in page_b and "var QUOTA = 3;" in page_b and "已选 0 / 3 张" in page_b, "页面上有套餐 3 张")
    check(cells(page_a) == cells(page_b), "同样的预览两次导出，图逐字节一样")
    with open(os.path.join(session, "proof_sheets.json"), encoding="utf-8") as f:
        sheets = json.load(f)
    check(len(sheets) >= 2 and "lists" not in sheets[-2] and sheets[-1].get("lists") == [{"name": "", "quota": 3}],
          "proof_sheets.json：设了张数的表带 lists，没设的不写", json.dumps(sheets[-2:], ensure_ascii=False)[:300])
    check(sheets[-1]["ids"] == picks, "表上记的照片顺序不变")

    # 2. 导入客户选择：确认表复制格式 + 微信写法。
    n2 = picks[1]
    reply = os.path.join(work, "reply.txt")
    # 「修 3 处」：表上第 3 张不能被认进来。
    lines = ["选片工具确认表 " + sheet_b,
             picks[0] + " 备注：去路人，瘦脸（背景虚一点）",
             n2 + " 修 3 处",
             picks[3],
             re.sub(r"^\D*", "", picks[4]) + " 黑白"]
    with open(reply, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    r = lg("--client-import", photos, "--text", reply, "--apply", "--undo")
    want_ids = [picks[0], n2, picks[3], picks[4]]
    check(("认出: " + " ".join(want_ids)) in r.stdout, "认出四张（「修 3 处」不认第 3 张）", r.stdout)
    want_notes = "备注: {}=去路人，瘦脸（背景虚一点） | {}=修 3 处 | {}=黑白".format(picks[0], n2, picks[4])
    check(want_notes in r.stdout, "读回三条备注（全角标点原样）", r.stdout)
    check("预览: 带备注 3 张：" in r.stdout, "预览说几张带备注")
    check("预览: 套餐含 3 张：这次认出 4 张，超出 1 张（加片）" in r.stdout, "预览说超出套餐")
    check("编号表: {} · 套餐 3 张".format(sheet_b) in r.stdout, "认出表号和套餐", r.stdout)
    after = r.stdout.split("导入后")[1].split("撤销后")[0] if "导入后" in r.stdout and "撤销后" in r.stdout else ""
    check("客户备注: " + want_notes[len("备注: "):] in after, "--apply 以后客户备注存上", after)
    check("· 备注 3 张 · ⌘Z 撤销" in r.stdout, "状态栏说带了几条备注")
    undone = r.stdout.split("撤销后")[1] if "撤销后" in r.stdout else ""
    check("客户选中 0 张" in undone and "客户备注: -" in undone, "⌘Z 一步：选中和备注一起回去", undone)
    check(not os.path.exists(os.path.join(session, "client_notes.json")), "撤销后 client_notes.json 也删掉")

    r = lg("--client-import", photos, "--text", reply, "--apply")
    notes_path = os.path.join(session, "client_notes.json")
    saved = json.load(open(notes_path, encoding="utf-8")) if os.path.exists(notes_path) else {}
    check(saved == {picks[0]: "去路人，瘦脸（背景虚一点）", n2: "修 3 处", picks[4]: "黑白"}, "client_notes.json 内容", str(saved))

    # 3. 复制原片：精修要求.csv。
    c = lg("--copy-originals", photos, "--dest", dest, "--scope", "client")
    check(c.returncode == 0 and "写了 精修要求.csv（3 张的客户备注）" in c.stdout, "复制原片时写精修要求.csv", c.stdout + c.stderr)
    csv_path = os.path.join(dest, "精修要求.csv")
    raw = open(csv_path, "rb").read() if os.path.exists(csv_path) else b""
    text = raw.decode("utf-8", "replace")
    check(raw.startswith(b"\xef\xbb\xbf") and text.lstrip("﻿").startswith("文件名,备注\r\n"), "UTF-8 BOM + 表头")
    check(picks[0] + ".JPG,去路人，瘦脸（背景虚一点）\r\n" in text and picks[4] + ".JPG,黑白\r\n" in text, "一张一行（原片文件名、备注）", text)
    first_csv = raw
    c = lg("--copy-originals", photos, "--dest", dest, "--scope", "client")
    check("精修要求.csv 已经有了" in c.stdout and not os.path.exists(os.path.join(dest, "精修要求-2.csv")),
          "再复制一次：一模一样就不再写", c.stdout)
    with open(reply, "w", encoding="utf-8") as f:
        f.write(picks[0] + " 备注：换成调亮一点\n")
    lg("--client-import", photos, "--text", reply, "--apply")
    c = lg("--copy-originals", photos, "--dest", dest, "--scope", "client")
    check("写了 精修要求-2.csv" in c.stdout and "没覆盖" in c.stdout, "备注改了：另存精修要求-2.csv", c.stdout)
    check(open(csv_path, "rb").read() == first_csv, "原来那份精修要求.csv 一个字节没动")
    retouch_landed(lg, work, photos, picks, n2)

    # 清除客户选中：备注一起清，⌘Z 一起回来。
    r = lg("--client-import", photos, "--clear", "--apply", "--undo")
    mid = r.stdout.split("导入后")[1].split("撤销后")[0] if "撤销后" in r.stdout else ""
    check("客户备注: -" in mid and "已清除客户选中 4 张、备注 3 条" in r.stdout, "清除客户选中连备注一起清", r.stdout)
    check("客户备注: " + picks[0] + "=换成调亮一点" in r.stdout.split("撤销后")[-1], "清除也能 ⌘Z 回来")

    face_crops(lg, work, photos, picks, page_a, page_b)
    watermark(lg, work, photos, session, ids, picks, preview_hash, page_a)
    blank_watermark(lg, work, data, photos, session)
    typed_replies(lg, work, photos, picks)
    edge_names(binary, work)

    print("确认表回归: " + ("全部通过" if not failures else "{} 条没过: {}".format(len(failures), "；".join(failures))))
    return 0 if not failures else 1


def typed_replies(lg, work, photos, picks):
    """微信里手打的几种回复（不带表号行）。表上第 1、2 张故意不在回复里：被当编号认进来就看得出。"""
    def sheet(name, ids):
        time.sleep(1.1)  # 表号到秒
        p = lg("--proof-sheet", photos, "--out", os.path.join(work, "out", name), "--ids", ",".join(ids))
        m = re.search(r"表号 (\S+) · ", p.stdout)
        check(p.returncode == 0 and m is not None, "导出确认表 " + name, p.stdout + p.stderr)
        return m.group(1) if m else ""

    def ask(text, *extra):
        path = os.path.join(work, "typed-reply.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write(text + "\n")
        r = lg("--client-import", photos, "--text", path, *extra)
        def line(head):
            v = next((l[len(head):] for l in r.stdout.splitlines() if l.startswith(head)), "-")
            return "" if v == "-" else v
        return line("认出: ").split(), line("没认出: "), line("备注: "), r.stdout

    first = sheet("typed.html", picks)
    a, b, c, d, e = picks
    num = re.sub(r"^\D*", "", d)
    for label, text, want in [
        ("列表序号「1、」「2、」", "1、{}\n2、{}".format(c, d), [c, d]),
        ("「总共 2 张」", "{}\n{}\n总共 2 张".format(c, d), [c, d]),
        ("「周六 3 点」「12月24日」", "{} 周六 3 点来拿\n12月24日前要".format(c), [c]),
        ("文件名后面的 (1) （1）", "{} (1)\n{}（1）".format(c, d), [c, d]),
    ]:
        got, miss, note, out = ask(text)
        check(got == want, "手打回复：" + label + " 不当编号", "认出 {} · {}".format(got, out[-400:]))
    for label, text, want, unknown in [
        ("不在这一场的第二个文件名", "{}、DSCF9999".format(c), [c], "DSCF9999"),
        ("带扩展名、打错的", "{}.jpg、DSCF99.jpg".format(c), [c], "DSCF99.jpg"),
    ]:
        got, miss, note, out = ask(text)
        check(got == want and unknown in miss and unknown not in note, "手打回复：" + label + "进没认出、不变备注",
              "认出 {} · 没认出 {} · 备注 {}".format(got, miss, note))
    got, miss, note, out = ask("{}.jpg、{}.jpg".format(c, num))
    check(got == [c, d] and not note, "手打回复：第二个只写了文件号 + .jpg 也认出、不变备注",
          "认出 {} · 备注 {}".format(got, note))
    got, miss, note, out = ask("{}，还有 2".format(c))
    check(got == [c, b] and "预览: 按表上编号认的 1 张：2 → " + b in out, "手打回复：按编号认的逐个列出来", out[-500:])

    sheet("typed-2.html", [c, d, e])       # 表上按网格顺序排：第 1 张是 c
    got, miss, note, out = ask("1")
    check(got == [c] and re.search(r"预览: 这一场发过 \d+ 张不一样的确认表", out) is not None,
          "发过两张表：按最近那张认，并说清楚", out[-500:])
    got, miss, note, out = ask("1", "--sheet", first)
    check(got == [a], "发过两张表：--sheet 换成前一张认", "认出 {} · {}".format(got, out[-400:]))


def face_strips(html):
    """{照片 id: [特写 base64, …]}（没有特写的格子不在里面）。"""
    out = {}
    for chunk in html.split('<div class="cell" data-name="')[1:]:
        name = chunk.split('"', 1)[0]
        m = re.search(r'<div class="fc" id="fc[0-9]+" data-count="([0-9]+)">(.*?)</div>', chunk)
        if m:
            out[name] = re.findall(r'<img src="data:image/jpeg;base64,([^"]+)"', m.group(2))
            if int(m.group(1)) != len(out[name]):
                out[name] = ["data-count 对不上"]
    return out


def jpeg_size(b64):
    """JPEG 的宽高（读 SOF）。"""
    d = base64.b64decode(b64)
    i = 2
    while i + 9 < len(d):
        if d[i] != 0xFF:
            i += 1
            continue
        marker = d[i + 1]
        if marker in (0xC0, 0xC1, 0xC2):
            h, w = struct.unpack(">HH", d[i + 5:i + 9])
            return w, h
        i += 2 + struct.unpack(">H", d[i + 2:i + 4])[0]
    return 0, 0


def face_crops(lg, work, photos, picks, page_a, page_b):
    """GP-03：确认表里每张加「放大」层，带从原片裁的脸部特写。fixture 的 5 张精选每张一张小脸（小样里 78–155px），
    原片是造的 3000×2000：每格都有一张特写、正方形、不超过 360；两次导出逐字节一样；原片读不到的那张不加、照常导出。"""
    strips = face_strips(page_a)
    check(sorted(strips) == sorted(picks) and all(len(v) == 1 for v in strips.values()),
          "特写：5 张精选每张一张脸部特写", repr({k: len(v) for k, v in strips.items()}))
    sizes = [jpeg_size(b) for v in strips.values() for b in v]
    check(sizes and all(w == h and 100 <= w <= 360 for w, h in sizes), "特写：正方形、边长不超过 360", repr(sizes))
    check(face_strips(page_b) == strips, "特写：同样的原片两次导出逐字节一样")
    check(page_a.count('class="zb"') == len(picks) and 'id="zoom"' in page_a and "看不清脸就点照片下面的「放大」" in page_a,
          "每格有「放大」，页面里有放大层，提示里说了")
    code = page_a.split("<script>", 1)[-1].split("</script>", 1)[0]
    es6 = [t for t in ("=>", "`", "let ", "const ") if t in code]
    check(not es6, "页面脚本还是 ES5", repr(es6))
    per = [len(b) for v in strips.values() for b in v]
    print("体积: 特写每张平均 base64 {} 字节（造的图，真实照片的数见 ProofSheetPage.faceBytesPerPhoto）".format(sum(per) // max(1, len(per))))

    # 原片读不到（外接盘没插、挪走了）：这张不加特写、照常导出，状态栏说一声。
    original = os.path.join(photos, picks[0] + ".JPG")
    aside = os.path.join(work, picks[0] + ".face-aside")
    os.rename(original, aside)
    try:
        time.sleep(1.1)
        h_html = os.path.join(work, "out", "h.html")
        p = lg("--proof-sheet", photos, "--out", h_html, "--ids", ",".join(picks[:2]))
    finally:
        os.rename(aside, original)
    page_h = open(h_html, encoding="utf-8").read() if os.path.exists(h_html) else ""
    got = face_strips(page_h)
    check(p.returncode == 0 and [c[0] for c in cells(page_h)] == picks[:2] and list(got) == [picks[1]],
          "特写：原片读不到的那张不加、另一张照加，两张都导出", p.stdout[-300:] + repr(list(got)))
    check("脸部特写 1 张（1 张原片读不到，没加特写）" in p.stdout, "特写：状态栏说几张原片读不到", p.stdout[-300:])


def watermark(lg, work, photos, session, ids, picks, preview_hash, page_a):
    """M06：确认表可选水印（用水印页的签名）。像素位置、淡不淡在 --proof-selftest 里查，这里查整条路。"""
    out = os.path.join(work, "out")
    sig = os.path.join(work, "sig.png")
    png_signature(sig)
    sheets_path = os.path.join(session, "proof_sheets.json")

    # 没签名也没文字：不导（不悄悄导出一张不带水印的），也不记表。
    before = open(sheets_path, encoding="utf-8").read()
    p = lg("--proof-sheet", photos, "--out", os.path.join(out, "none.html"), "--with-watermark", ok=False)
    check(p.returncode != 0 and "水印页没有签名也没开文字" in p.stdout, "带水印却没东西可画：不导", p.stdout + p.stderr)
    check(not os.path.exists(os.path.join(out, "none.html")) and open(sheets_path, encoding="utf-8").read() == before,
          "没导的不写 HTML、不记表")

    time.sleep(1.1)
    c_html = os.path.join(out, "c.html")
    p = lg("--proof-sheet", photos, "--out", c_html, "--with-watermark", "--signature", sig)
    check(p.returncode == 0 and "水印: 签名 360×120 · 没有文字 · 左下 · 不透明度 0.5" in p.stdout, "带水印导出（签名）", p.stdout + p.stderr)
    check("选片确认表已导出（带水印）: 5 张" in p.stdout, "状态栏说带水印")
    with open(c_html, encoding="utf-8") as f:
        page_c = f.read()
    plain, marked = cells(page_a), cells(page_c)
    check([c[0] for c in marked] == picks, "带水印：照片和顺序不变")
    check(len(marked) == len(plain) and all(a[1] != b[1] for a, b in zip(plain, marked)), "带水印：每张图都变了")
    plain_faces, marked_faces = face_strips(page_a), face_strips(page_c)
    check(plain_faces and sorted(marked_faces) == sorted(plain_faces)
          and all(marked_faces[k] != plain_faces[k] for k in plain_faces),
          "带水印：脸部特写上也画了角标（张数不变、每张都变了）")
    sheets = json.load(open(sheets_path, encoding="utf-8"))
    check(sheets[-1]["ids"] == picks and "lists" not in sheets[-1], "带水印：表上记的照片顺序一样（水印不进 proof_sheets.json）")
    now = {pid: sha(os.path.join(session, "previews", pid + ".jpg")) for pid in ids}
    check(now == preview_hash, "预览文件一个字节没动")

    time.sleep(1.1)
    d_html = os.path.join(out, "d.html")
    p = lg("--proof-sheet", photos, "--out", d_html, "--with-watermark", "--watermark-text", "样片 · 小何摄影")
    check(p.returncode == 0 and "水印: 没有签名 · 文字" in p.stdout, "只有文字也能导", p.stdout + p.stderr)
    with open(d_html, encoding="utf-8") as f:
        page_d = f.read()
    check(all(a[1] != b[1] for a, b in zip(plain, cells(page_d))), "文字水印：每张图都变了")

    # 体积：bytesPerPhoto / watermarkedBytesPerPhoto 的依据（这里是造的图，真实照片的数在提交说明里）。
    def avg(cs):
        return sum(len(c[1]) for c in cs) // max(1, len(cs))
    print("体积: 每张平均 base64 {} 字节（不带水印）· {}（签名角标）· {}（文字角标）".format(
        avg(plain), avg(marked), avg(cells(page_d))))


def retouch_landed(lg, work, photos, picks, n2):
    """精修要求.csv 跟着实际复制结果写：精修文件夹几单共用、里面已经有上一单同名不同内容的照片 → 这张另存 -2，CSV 写 -2 的名字
    （以前写原名，指着上一单那张）；原片没复制成的那张不写进去，状态栏说一声。客户备注这时是 picks[0]=换成调亮一点、
    n2=修 3 处、picks[4]=黑白。"""
    shared = os.path.join(work, "待精修")
    os.makedirs(shared)
    theirs = os.path.join(shared, picks[0] + ".JPG")
    with open(theirs, "wb") as f:
        f.write(b"last order's DSCF photo")
    original = os.path.join(photos, picks[4] + ".JPG")
    aside = os.path.join(work, picks[4] + ".aside")
    os.rename(original, aside)  # 这一张复制不成（原片读不到）
    try:
        c = lg("--copy-originals", photos, "--dest", shared, "--scope", "client", ok=False)
    finally:
        os.rename(aside, original)
    path = os.path.join(shared, "精修要求.csv")
    text = open(path, "rb").read().decode("utf-8", "replace") if os.path.exists(path) else ""
    check(picks[0] + "-2.JPG,换成调亮一点\r\n" in text and "\n" + picks[0] + ".JPG," not in text,
          "另存成 -2 的照片：精修要求.csv 写 -2 的名字（不指着上一单那张）", text + c.stdout)
    check(os.path.exists(os.path.join(shared, picks[0] + "-2.JPG")) and open(theirs, "rb").read() == b"last order's DSCF photo",
          "上一单的同名照片一个字节没动，这一单的另存 -2")
    check(n2 + ".JPG,修 3 处\r\n" in text, "正常复制的照常写原名", text)
    check(picks[4] not in text and "带备注的 1 张没复制成，没写进精修要求.csv" in c.stdout,
          "原片没复制成的不写进 CSV，状态栏说一声", text + c.stdout)


def blank_watermark(lg, work, data, photos, session):
    """水印页只开了 EXIF 参数文字（默认模板、没签名、没自定义文字），原片没有 EXIF / 外接盘没插：一张都画不上，
    不导出一份干净的确认表还报「带水印」。"""
    out = os.path.join(work, "out")
    state_dir = os.path.join(data, "watermark")
    os.makedirs(state_dir, exist_ok=True)
    state = os.path.join(state_dir, "state.json")
    with open(state, "w", encoding="utf-8") as f:
        json.dump({"config": {"signatureEnabled": False, "exifText": {"enabled": True, "customText": ""}}}, f)
    sheets_path = os.path.join(session, "proof_sheets.json")
    before = open(sheets_path, encoding="utf-8").read()
    try:
        # 原片在，可是没有 EXIF（sips 转出来的 JPEG 不带机身型号）。
        time.sleep(1.1)
        e_html = os.path.join(out, "e.html")
        p = lg("--proof-sheet", photos, "--out", e_html, "--with-watermark", ok=False)
        check("水印: 没有签名 · 文字" in p.stdout, "只开 EXIF 模板文字：照样做得出角标", p.stdout + p.stderr)
        check(p.returncode != 0 and "选片确认表没导出：5 张都没画上水印" in p.stdout and "原片" in p.stdout,
              "原片没有 EXIF：一张都画不上就不导、说清楚要读原片", p.stdout + p.stderr)
        check("选片确认表已导出（带水印）" not in p.stdout, "不报「带水印」")
        check(not os.path.exists(e_html) and open(sheets_path, encoding="utf-8").read() == before, "没导的不写 HTML、不记表")

        # 外接盘没插：拍摄文件夹整个不在（预览在数据目录，场次照样打开）。
        offline = photos + ".offline"
        os.rename(photos, offline)
        try:
            time.sleep(1.1)
            f_html = os.path.join(out, "f.html")
            p = lg("--proof-sheet", photos, "--out", f_html, "--with-watermark", ok=False)
            check(p.returncode != 0 and "都没画上水印" in p.stdout and not os.path.exists(f_html),
                  "原片读不到（外接盘没插）：不导、不报带水印", p.stdout + p.stderr)
            check(open(sheets_path, encoding="utf-8").read() == before, "外接盘没插：不记表")
        finally:
            os.rename(offline, photos)

        # 同样的设置写一句自定义文字：照样导（不靠原片）。
        time.sleep(1.1)
        g_html = os.path.join(out, "g.html")
        p = lg("--proof-sheet", photos, "--out", g_html, "--with-watermark", "--watermark-text", "样片")
        check(p.returncode == 0 and "选片确认表已导出（带水印）: 5 张" in p.stdout, "写了自定义文字：照样导 5 张", p.stdout + p.stderr)
    finally:
        os.remove(state)


def edge_names(binary, work):
    """EC-05：照片 id 首尾带空格 / 句点（摄影师自己改的名）。确认表页面复制出来是 data-name 原样，以前导回时整行先 trim、
    对不上，又被当成聊天的字丢掉，「没认出」还是空 —— 客户选了 3 张、导进来 0 张看不出来。另起一场，不碰上面那一场的判决。"""
    data = os.path.join(work, "edge-data")
    photos = os.path.join(work, "edge-photos")
    os.makedirs(photos)
    env = dict(os.environ)
    env.update({"LABELGUI_DATA_DIR": data, "LABELGUI_NO_GUI": "1",
                "LABELGUI_LIVE_SOCK_ROOT": os.path.join(work, "edge-sock"), "LABELGUI_MCP_OUT": os.path.join(work, "mcp-out")})
    os.makedirs(env["LABELGUI_LIVE_SOCK_ROOT"])

    def lg(*args):
        return subprocess.run([binary, *args], env=env, capture_output=True, text=True, timeout=300, stdin=subprocess.DEVNULL)

    session = os.path.join(data, "sessions", lg("--session-key", photos).stdout.strip())
    os.makedirs(os.path.join(session, "previews"))
    with open(os.path.join(FIX, "manifest.json"), encoding="utf-8") as f:
        manifest = json.load(f)
    with open(os.path.join(FIX, "layer1_results.json"), encoding="utf-8") as f:
        layer1 = json.load(f)
    odd = [" 前空格", "后空格 ", "点结尾."]
    rename = dict(zip([p["id"] for p in manifest["photos"][-3:]], odd))
    manifest["photo_dir"] = photos
    for p in manifest["photos"]:
        pid = rename.get(p["id"], p["id"])
        p.update(id=pid, raw_path=os.path.join(photos, pid + ".JPG"), decode_path=os.path.join(photos, pid + ".JPG"),
                 preview_path="previews/" + pid + ".jpg")
    for r in layer1["results"]:
        r["id"] = rename.get(r["id"], r["id"])
    with open(os.path.join(session, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False)
    with open(os.path.join(session, "layer1_results.json"), "w", encoding="utf-8") as f:
        json.dump(layer1, f, ensure_ascii=False)
    for i, p in enumerate(manifest["photos"]):
        src = os.path.join(work, "edge-%d.bmp" % i)
        bmp(src, 320, 213, i)
        jpeg(src, os.path.join(session, "previews", p["id"] + ".jpg"))
        jpeg(src, os.path.join(photos, p["id"] + ".JPG"))
        os.remove(src)

    html = os.path.join(work, "out", "edge.html")
    p = lg("--proof-sheet", photos, "--out", html, "--ids", ",".join(odd))
    m = re.search(r"表号 (\S+) · ", p.stdout)
    with open(html, encoding="utf-8") if os.path.exists(html) else open(os.devnull) as f:
        names = [c[0] for c in cells(f.read())]
    check(p.returncode == 0 and m is not None and names == odd, "EC-05：名字首尾带空格 / 句点的三张导出确认表，data-name 原样",
          repr(names) + p.stdout[-200:] + p.stderr[-200:])
    head = "选片工具确认表 " + (m.group(1) if m else "")
    reply = os.path.join(work, "edge-reply.txt")

    # 照页面「复制我的选择」的格式：一行一个 data-name，写了备注的是「名字 备注：…」（中间正好一个空格）。
    with open(reply, "w", encoding="utf-8") as f:
        f.write("\n".join([head, odd[0], odd[1] + " 备注：调亮一点", odd[2]]) + "\n")
    r = lg("--client-import", photos, "--text", reply)
    check("预览: 认出 3 张" in r.stdout and "没认出: -" in r.stdout, "EC-05：三张都认出，没认出是空的", r.stdout[-500:])
    check("备注: " + odd[1] + "=调亮一点" in r.stdout, "EC-05：「后空格  备注：调亮一点」的备注记在「后空格 」上", r.stdout[-300:])

    # 带表号的回复里认不出的行（客户顺手写的「谢谢」、这一场没有的名字）：整行列进没认出。
    with open(reply, "w", encoding="utf-8") as f:
        f.write("\n".join([head, odd[0], "汉服-正面", "谢谢"]) + "\n")
    r = lg("--client-import", photos, "--text", reply)
    check("预览: 认出 1 张" in r.stdout and "没认出: 汉服-正面 | 谢谢" in r.stdout,
          "EC-05：带表号的回复里认不出的行整行列进没认出（以前当聊天的字丢掉）", r.stdout[-500:])


if __name__ == "__main__":
    sys.exit(main())
