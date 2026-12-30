"""用日版卡圖補齊尚未有繁中官圖的高稀有度卡片，並在圖上壓紅色「SAMPLE」浮水印。

產出的圖檔存於 assets/sample_images/<SET_CODE>/<卡號>.webp，
JSON 裡的 image 指向 GitHub raw 網址：
  https://raw.githubusercontent.com/YukiHime-TW/poke_scan_tw/refs/heads/main/assets/sample_images/<SET_CODE>/<卡號>.webp

因為網址不是 `https://asia.pokemon-card.com/tw/card-img/tw...`，
日後台灣官方訓練家網站補上繁中官圖後，重跑 `build_set.py` 會自動把 image
替換成繁中官圖；屆時再執行 `python fill_sample_images.py --cleanup` 即可清掉已替換的 SAMPLE 圖檔。

用法：
  python fill_sample_images.py --m7                 # 補 M7「波導探求者」36 張高罕卡（079/078～114/078）
  python fill_sample_images.py --plan <plan.json>   # 依精準配對表批次補圖
  python fill_sample_images.py --cleanup            # 清除已不再被任何 JSON 引用的 sample 圖檔
"""

import argparse
import concurrent.futures
import io
import json
import os
import re
import sys
import time
from pathlib import Path

import requests
from bs4 import BeautifulSoup
from PIL import Image, ImageDraw, ImageFont

try:
    sys.stdout.reconfigure(encoding="utf-8")
except Exception:
    pass

ROOT = Path(__file__).resolve().parent.parent
SETS_DIR = ROOT / "assets" / "sets"
SAMPLE_DIR = ROOT / "assets" / "sample_images"
RAW_PREFIX = (
    "https://raw.githubusercontent.com/YukiHime-TW/poke_scan_tw/"
    "refs/heads/main/assets/sample_images"
)
TW_OFFICIAL_PREFIX = "https://asia.pokemon-card.com/tw/card-img/tw"

KEY_ORDER = [
    "name", "rarity", "type", "image", "imageSample", "reg", "elem", "hp", "stage",
    "evolvesFrom", "dex", "category", "abilities", "attacks", "weakness",
    "resistance", "retreat", "effect", "illustrator", "tags", "tagsReviewed",
]

# M7「波導探求者」36 張高罕卡（079/078～114/078）
# (key, rarity, base_set, base_key, reg_override)
M7_HIGH_RARITY = [
    ("079/078", "AR", "M7", "001/078", "J"),   # 喇叭芽
    ("080/078", "AR", "M7", "013/078", "J"),   # 九尾
    ("081/078", "AR", "M7", "016/078", "J"),   # 水箭龜
    ("082/078", "AR", "M7", "019/078", "J"),   # 泳圈鼬
    ("083/078", "AR", "M7", "033/078", "J"),   # 智揮猩
    ("084/078", "AR", "M7", "036/078", "J"),   # 布莉姆溫
    ("085/078", "AR", "M7", "044/078", "J"),   # 利歐路
    ("086/078", "AR", "M7", "046/078", "J"),   # 摔角鷹人
    ("087/078", "AR", "M7", "047/078", "J"),   # 列陣兵
    ("088/078", "AR", "M7", "053/078", "J"),   # 晶光芽
    ("089/078", "AR", "M7", "070/078", "J"),   # 貓老大
    ("090/078", "AR", "M7", "073/078", "J"),   # 雷吉奇卡斯
    ("091/078", "SR", "M7", "008/078", "J"),   # 蜥蜴王ex
    ("092/078", "SR", "M7", "020/078", "J"),   # 浮潛鼬ex
    ("093/078", "SR", "M7", "030/078", "J"),   # 超級阿勃梭魯Zex
    ("094/078", "SR", "M7", "031/078", "J"),   # 象徵鳥ex
    ("095/078", "SR", "M7", "054/078", "J"),   # 超級晶光花ex
    ("096/078", "SR", "M7", "057/078", "J"),   # 超級路卡利歐Zex
    ("097/078", "SR", "M7", "059/078", "J"),   # 托戈德瑪爾ex
    ("098/078", "SR", "M7", "067/078", "J"),   # 超級烈咬陸鯊Zex
    ("099/078", "SR", "SVTL", "014/021", "I"), # 寶可裝置3.0 (卡面標記 I)
    ("100/078", "SR", "M7", "074/078", "J"),   # 牽絆披帶
    ("101/078", "SR", "M7", "075/078", "J"),   # 可爾妮的全力
    ("102/078", "SR", "M7", "076/078", "J"),   # 吉憲的熱血
    ("103/078", "SR", "M7", "077/078", "J"),   # 記者
    ("104/078", "SR", "M7", "078/078", "J"),   # 戰鬥體育場
    ("105/078", "SR", "M3", "079/080", "J"),   # 感應【超】能量
    ("106/078", "SR", "M5", "081/081", "J"),   # 暗影【惡】能量
    ("107/078", "SR", "M4", "083/083", "J"),   # 磁鐵【鋼】能量
    ("108/078", "SAR", "M7", "030/078", "J"),  # 超級阿勃梭魯Zex
    ("109/078", "SAR", "M7", "031/078", "J"),  # 象徵鳥ex
    ("110/078", "SAR", "M7", "057/078", "J"),  # 超級路卡利歐Zex
    ("111/078", "SAR", "M7", "067/078", "J"),  # 超級烈咬陸鯊Zex
    ("112/078", "SAR", "M7", "075/078", "J"),  # 可爾妮的全力
    ("113/078", "SAR", "M7", "076/078", "J"),  # 吉憲的熱血
    ("114/078", "MUR", "M7", "057/078", "J"),  # 超級路卡利歐Zex
]

HEADERS = {
    "User-Agent": (
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) "
        "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0 Safari/537.36"
    )
}


def _find_font_path():
    candidates = [
        r"C:\Windows\Fonts\arialbd.ttf",
        r"C:\Windows\Fonts\seguibl.ttf",
        r"C:\Windows\Fonts\impact.ttf",
        r"C:\Windows\Fonts\calibrib.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    ]
    for p in candidates:
        if os.path.exists(p):
            return p
    return None


FONT_PATH = _find_font_path()


def safe_filename(card_key: str) -> str:
    """把卡號鍵轉成安全檔名（例如 '079/078' -> '079', '001/SM-P' -> '001'）。"""
    head = card_key.split("/")[0].strip()
    return re.sub(r"[^A-Za-z0-9_\-.]", "_", head)


def sample_url(set_code: str, fname: str) -> str:
    return f"{RAW_PREFIX}/{set_code}/{fname}.webp"


def stamp_sample_image(raw_bytes: bytes, out_path: Path, width: int = 420, quality: int = 80):
    """將圖片等比縮放並於中央斜向壓上半透明紅字「SAMPLE」（無白框）。"""
    im = Image.open(io.BytesIO(raw_bytes)).convert("RGBA")
    target_h = round(im.height * width / im.width)
    im = im.resize((width, target_h), Image.Resampling.LANCZOS)

    canvas = Image.new("RGBA", (im.width * 2, im.height * 2), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    font_size = max(24, round(width * 0.18))
    font = (
        ImageFont.truetype(FONT_PATH, font_size)
        if FONT_PATH
        else ImageFont.load_default()
    )
    text = "SAMPLE"
    bbox = draw.textbbox((0, 0), text, font=font)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    cx, cy = canvas.width // 2, canvas.height // 2
    draw.text(
        (cx - tw // 2 - bbox[0], cy - th // 2 - bbox[1]),
        text,
        font=font,
        fill=(235, 25, 25, 115),
    )
    rotated = canvas.rotate(28, resample=Image.Resampling.BICUBIC)
    left = (rotated.width - im.width) // 2
    top = (rotated.height - im.height) // 2
    overlay = rotated.crop((left, top, left + im.width, top + im.height))

    out = Image.alpha_composite(im, overlay).convert("RGB")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out.save(out_path, "WEBP", quality=quality)


def download_bytes(session: requests.Session, urls: list[str], tries: int = 3) -> bytes | None:
    for url in urls:
        for i in range(tries):
            try:
                r = session.get(url, timeout=25)
                if r.status_code == 200 and len(r.content) > 2000:
                    return r.content
                if r.status_code == 404:
                    break
            except Exception:
                time.sleep(0.8 * (i + 1))
    return None


def fetch_pokellector_map(session: requests.Session, path: str) -> dict[int, tuple[str, list[str]]]:
    """抓取 jp.pokellector.com 指定擴充包的 {卡號整數: (英文名, [高解析URL, 縮圖URL])}。"""
    url = f"https://jp.pokellector.com{path}"
    r = session.get(url, timeout=25)
    r.raise_for_status()
    soup = BeautifulSoup(r.text, "html.parser")
    out = {}
    for div in soup.select("div.card"):
        pl = div.select_one("div.plaque")
        im = div.select_one("img")
        if not pl or not im:
            continue
        m = re.match(r"#(\d+)\s*-\s*(.+)", pl.get_text(strip=True))
        if not m:
            continue
        num = int(m.group(1))
        name = m.group(2).strip()
        thumb = im.get("data-src") or im.get("src") or ""
        if not thumb:
            continue
        full = thumb.replace(".thumb.png", ".png").replace(".thumb.jpg", ".jpg")
        urls = [full, thumb] if full != thumb else [thumb]
        out[num] = (name, urls)
    return out


def sort_key(k: str):
    p = k.split("/")[0].strip()
    m = re.match(r"([A-Za-z]*)(\d+)", p)
    if m:
        return (len(m.group(1)) > 0, m.group(1).lower(), int(m.group(2)))
    return (True, p, 99999)


def order_card_keys(card: dict) -> dict:
    return {
        k: card[k]
        for k in KEY_ORDER
        if k in card and (card[k] != "" or k in ("reg", "rarity"))
    }


def load_set(code: str) -> dict:
    return json.load(open(SETS_DIR / f"{code}.json", encoding="utf-8"))


def save_set(code: str, obj: dict):
    path = SETS_DIR / f"{code}.json"
    with open(path, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
        f.write("\n")


def process_jobs(
    jobs: list[tuple[str, str, list[str]]],
    force: bool = False,
    workers: int = 8,
    raw_cache_dir: Path | None = None,
) -> set[tuple[str, str]]:
    """平行下載並壓上 SAMPLE 浮水印。回傳成功產出/已存在的 (set_code, fname) 集合。"""
    ok: set[tuple[str, str]] = set()
    to_fetch = []
    for set_code, fname, urls in jobs:
        out_path = SAMPLE_DIR / set_code / f"{fname}.webp"
        if out_path.exists() and not force:
            ok.add((set_code, fname))
        else:
            to_fetch.append((set_code, fname, urls, out_path))

    if not to_fetch:
        return ok

    def worker(item):
        set_code, fname, urls, out_path = item
        raw = None
        cache_file = (raw_cache_dir / set_code / f"{fname}.bin") if raw_cache_dir else None
        if cache_file and cache_file.exists():
            raw = cache_file.read_bytes()
        if not raw:
            sess = requests.Session()
            sess.headers.update(HEADERS)
            raw = download_bytes(sess, urls)
            if raw and cache_file:
                cache_file.parent.mkdir(parents=True, exist_ok=True)
                cache_file.write_bytes(raw)
        if not raw:
            return (set_code, fname, False, urls[0] if urls else "")
        try:
            stamp_sample_image(raw, out_path)
            return (set_code, fname, True, "")
        except Exception as e:
            return (set_code, fname, False, str(e))

    done = 0
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        for set_code, fname, success, info in ex.map(worker, to_fetch):
            done += 1
            if success:
                ok.add((set_code, fname))
            else:
                failed += 1
                print(f"   ⚠️ 失敗 {set_code}/{fname}: {info}")
            if done % 50 == 0 or done == len(to_fetch):
                print(f"   … 進度 {done}/{len(to_fetch)}（失敗 {failed}）")
    return ok


def run_m7(force: bool = False, raw_cache_dir: Path | None = None):
    print("🌟 處理 M7「波導探求者」36 張高罕卡（079/078～114/078）…")
    sess = requests.Session()
    sess.headers.update(HEADERS)
    pl_map = fetch_pokellector_map(sess, "/Aura-Seeker-Expansion/")
    print(f"   Pokellector M7 共 {len(pl_map)} 張")

    # 預先載入基礎卡來源（M7 / M3 / M4 / M5 / SVTL）
    base_cache = {}
    for _, _, bset, _, _ in M7_HIGH_RARITY:
        if bset not in base_cache:
            base_cache[bset] = load_set(bset)[bset]["cards"]

    m7_obj = load_set("M7")
    m7_cards = m7_obj["M7"]["cards"]

    jobs = []
    for key, rar, _, _, _ in M7_HIGH_RARITY:
        prev_img = str(m7_cards.get(key, {}).get("image", ""))
        if prev_img.startswith(TW_OFFICIAL_PREFIX):
            continue
        num = int(key.split("/")[0])
        if num not in pl_map:
            print(f"   ⚠️ Pokellector 找不到 M7 {key}")
            continue
        jobs.append(("M7", safe_filename(key), pl_map[num][1]))

    ok = process_jobs(jobs, force=force, workers=6, raw_cache_dir=raw_cache_dir)

    added = updated = 0
    for key, rar, bset, bkey, reg_ovr in M7_HIGH_RARITY:
        fname = safe_filename(key)
        prev = m7_cards.get(key, {})
        if str(prev.get("image", "")).startswith(TW_OFFICIAL_PREFIX):
            continue
        if ("M7", fname) not in ok:
            continue
        base = base_cache[bset][bkey]
        card = dict(base)
        # 異圖的繪師不同，先移除原版繪師（099/078 寶可裝置3.0 仍為 Toyste Beach）
        if key == "099/078":
            card["illustrator"] = "Toyste Beach"
        else:
            card.pop("illustrator", None)
        card["rarity"] = rar
        card["reg"] = reg_ovr
        card["image"] = sample_url("M7", fname)
        card["imageSample"] = True
        # 保留既有資料中可能已審過的 tags
        if "tags" in prev:
            card["tags"] = prev["tags"]
        if "tagsReviewed" in prev:
            card["tagsReviewed"] = prev["tagsReviewed"]
        if key in m7_cards:
            updated += 1
        else:
            added += 1
        m7_cards[key] = order_card_keys(card)

    m7_cards = {k: m7_cards[k] for k in sorted(m7_cards, key=sort_key)}
    m7_obj["M7"]["cards"] = m7_cards
    regs = sorted({c.get("reg", "") for c in m7_cards.values() if c.get("reg") in "ABCDEFGHIJ"})
    m7_obj["M7"]["match_reg"] = "".join(regs)
    save_set("M7", m7_obj)
    print(f"   ✅ M7 完成：新增 {added} 張、更新 {updated} 張（總計 {len(m7_cards)} 張，match_reg={m7_obj['M7']['match_reg']}）")


def run_cleanup():
    referenced: set[Path] = set()
    for path in SETS_DIR.glob("*.json"):
        data = json.load(open(path, encoding="utf-8"))
        for sd in data.values():
            for c in sd.get("cards", {}).values():
                img = str(c.get("image", ""))
                if img.startswith(RAW_PREFIX + "/"):
                    rel = img[len(RAW_PREFIX) + 1:]
                    referenced.add((SAMPLE_DIR / rel).resolve())
    removed = 0
    if SAMPLE_DIR.exists():
        for f in list(SAMPLE_DIR.rglob("*.webp")):
            if f.resolve() not in referenced:
                f.unlink()
                removed += 1
        # 刪除空資料夾
        for d in sorted(SAMPLE_DIR.rglob("*"), reverse=True):
            if d.is_dir() and not any(d.iterdir()):
                d.rmdir()
    print(f"🧹 已清理 {removed} 個不再引用的 SAMPLE 圖檔（現存引用 {len(referenced)} 個）")


def run_plan(plan_path: str, force: bool = False, workers: int = 12, raw_cache_dir: Path | None = None):
    """依據精準配對表（{ 'SET|KEY': {'urls': [...], ...} }）批次下載、壓紅字 SAMPLE 並寫回 JSON。"""
    plan = json.load(open(plan_path, encoding="utf-8"))
    by_set: dict[str, list[tuple[str, list[str]]]] = {}
    for k, info in plan.items():
        set_code, card_key = k.split("|", 1)
        by_set.setdefault(set_code, []).append((card_key, info["urls"]))

    jobs = []
    meta = []
    for set_code, entries in by_set.items():
        for card_key, urls in entries:
            fname = safe_filename(card_key)
            jobs.append((set_code, fname, urls))
            meta.append((set_code, card_key, fname))

    print(f"🎨 準備處理 {len(jobs)} 張 SAMPLE 卡圖（橫跨 {len(by_set)} 個卡包）…")
    ok = process_jobs(jobs, force=force, workers=workers, raw_cache_dir=raw_cache_dir)

    total_written = 0
    for set_code in sorted(by_set):
        obj = load_set(set_code)
        cards = obj[set_code]["cards"]
        written = 0
        for card_key, _ in by_set[set_code]:
            fname = safe_filename(card_key)
            if (set_code, fname) not in ok:
                continue
            cur_img = str(cards[card_key].get("image", ""))
            if cur_img.startswith(TW_OFFICIAL_PREFIX):
                continue
            cards[card_key]["image"] = sample_url(set_code, fname)
            cards[card_key]["imageSample"] = True
            cards[card_key] = order_card_keys(cards[card_key])
            written += 1
        save_set(set_code, obj)
        total_written += written
        print(f"   ✅ {set_code:6}: 寫入 {written:3}/{len(by_set[set_code]):3} 張")
    print(f"\n🎉 全部完成：共寫入 {total_written}/{len(jobs)} 張 SAMPLE 卡圖")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--m7", action="store_true")
    ap.add_argument("--plan", help="依精準配對表 JSON 批次補圖")
    ap.add_argument("--cleanup", action="store_true")
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--raw-cache", help="暫存原始日版圖的目錄（之後微調浮水印可秒級重壓）")
    ap.add_argument("--workers", type=int, default=12)
    args = ap.parse_args()

    if not any([args.m7, args.plan, args.cleanup]):
        ap.error("請指定 --m7 / --plan / --cleanup")

    raw_cache_dir = Path(args.raw_cache) if args.raw_cache else None
    if args.m7:
        run_m7(force=args.force, raw_cache_dir=raw_cache_dir)
    if args.plan:
        run_plan(args.plan, force=args.force, workers=args.workers, raw_cache_dir=raw_cache_dir)
    if args.cleanup:
        run_cleanup()


if __name__ == "__main__":
    main()
