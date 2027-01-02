#!/usr/bin/env python3
"""Open ASR Leaderboard + TinyASR Turkish/English live tracker with snapshot diffing.

Usage:
  ./scripts/track-asr-leaderboard.py              # Show live TR + EN rankings + diff since last snapshot
  ./scripts/track-asr-leaderboard.py --open-only  # Only open-weights models
  ./scripts/track-asr-leaderboard.py --save       # Save current state as baseline snapshot
  ./scripts/track-asr-leaderboard.py --json       # Machine-readable JSON output
"""
import argparse
import json
import re
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

SPACE_BASE = "https://hf-audio-open-asr-leaderboard.hf.space"
TINYASR_MODELS_URL = "https://huggingface.co/TelegramMessenger/TinyASR/raw/main/models.json"
TINYASR_COMMITS_URL = "https://huggingface.co/api/models/TelegramMessenger/TinyASR/commits/main?limit=5"
SNAPSHOT_PATH = Path.home() / ".voice_typing/asr_leaderboard_snapshot.json"


def strip_html(val) -> str:
    return re.sub(r"<[^>]+>", "", str(val or "")).strip()


def to_float(val):
    if val is None:
        return None
    s = strip_html(val).replace("%", "").strip()
    if not s or s.lower() in ("nan", "none", "n/a", "-"):
        return None
    try:
        return float(s)
    except ValueError:
        return None


def call_gradio(endpoint: str, payload: list):
    req = urllib.request.Request(
        f"{SPACE_BASE}/gradio_api/call/{endpoint}",
        data=json.dumps({"data": payload}).encode("utf-8"),
        headers={"Content-Type": "application/json", "User-Agent": "VoiceType-ASR-Tracker/1.0"},
    )
    with urllib.request.urlopen(req, timeout=25) as resp:
        event_id = json.loads(resp.read().decode("utf-8"))["event_id"]

    with urllib.request.urlopen(f"{SPACE_BASE}/gradio_api/call/{endpoint}/{event_id}", timeout=35) as resp:
        sse = resp.read().decode("utf-8", "ignore")

    for line in sse.splitlines():
        if line.startswith("data: "):
            try:
                return json.loads(line[6:])
            except json.JSONDecodeError:
                continue
    raise RuntimeError(f"Gradio SSE returned no data for {endpoint}")


def fetch_leaderboard_snapshot() -> dict:
    # 1. Version & EN leaderboard from /config
    with urllib.request.urlopen(f"{SPACE_BASE}/config", timeout=25) as resp:
        cfg = json.loads(resp.read().decode("utf-8"))

    lb_version = "unknown"
    latest_changelog = ""
    en_rows = []
    for comp in cfg.get("components", []):
        props = comp.get("props", {})
        if comp.get("id") == 5 and props.get("choices"):
            lb_version = props["choices"][0][0]
            if len(props["choices"]) > 1:
                latest_changelog = props["choices"][1][0]
        if props.get("elem_id") == "leaderboard-table":
            val = props.get("value", {})
            headers = val.get("headers", [])
            for row in val.get("data", []):
                row_map = dict(zip(headers, row))
                model_name = strip_html(row_map.get("model"))
                en_rows.append({
                    "rank": row_map.get("Rank"),
                    "model": model_name,
                    "open": "🤗" in str(row_map.get("model", "")),
                    "wer": to_float(row_map.get("Average WER ⬇️")),
                    "entity_match": to_float(row_map.get("Average Entity Match ⬆️")),
                    "rtfx": to_float(row_map.get("RTFx ⬆️️")),
                })

    # 2. Turkish leaderboard (FLEURS + David AI Conversational, including single-language TR models!)
    tr_res = call_gradio(
        "_render_multilingual_combined",
        [
            "latest",
            None,
            [
                "Show proprietary (API) models",
                "Show (known) ensemble models",
                "Show dictation models without public API or open weights",
                "Show single language models",
            ],
            ["🇹🇷 Turkish", "RTFx ⬆️️", "Size (B)"],
            "🇹🇷 Turkish",
            ["FLEURS", "David AI Conversational"],
        ],
    )
    tr_rows = []
    for item in tr_res or []:
        val = item.get("value", item) if isinstance(item, dict) else None
        if isinstance(val, dict) and "headers" in val:
            headers = val["headers"]
            for row in val.get("data", []):
                row_map = dict(zip(headers, row))
                raw_model = str(row_map.get("Model", ""))
                clean_model = strip_html(raw_model).replace("🤗", "").replace("NEW", "").strip()
                tr_rows.append({
                    "rank": strip_html(row_map.get("Rank")),
                    "model": clean_model,
                    "open": "🤗" in raw_model,
                    "is_new": "NEW" in raw_model,
                    "tr_avg_wer": to_float(row_map.get("🇹🇷 Turkish Avg")),
                    "fleurs_wer": to_float(row_map.get("FLEURS")),
                    "conversational_wer": to_float(row_map.get("David AI Conversational")),
                    "rtfx": to_float(row_map.get("RTFx ⬆️️")),
                    "size_b": to_float(row_map.get("Size (B)")),
                })
            break

    # 3. TinyASR upstream status (TR & EN versions + latest commit)
    tinyasr_status = {"tr_pack": None, "en_pack": None, "latest_commit": None}
    try:
        with urllib.request.urlopen(TINYASR_MODELS_URL, timeout=15) as resp:
            models = json.loads(resp.read().decode("utf-8"))
        for entry in models:
            langs = entry.get("languages", [])
            if "tr" in langs:
                tinyasr_status["tr_pack"] = entry
            if entry.get("model", "").endswith("/en.tzf.gz"):
                tinyasr_status["en_pack"] = entry
        with urllib.request.urlopen(TINYASR_COMMITS_URL, timeout=15) as resp:
            commits = json.loads(resp.read().decode("utf-8"))
        if commits:
            tinyasr_status["latest_commit"] = {
                "date": commits[0].get("date"),
                "sha": commits[0].get("id", "")[:8],
                "title": commits[0].get("title"),
            }
    except Exception as exc:
        tinyasr_status["error"] = str(exc)

    return {
        "fetched_at": datetime.now(timezone.utc).isoformat(),
        "leaderboard_version": lb_version,
        "latest_changelog": latest_changelog,
        "turkish": tr_rows,
        "english_top20": en_rows[:20],
        "english_notable": [
            r for r in en_rows
            if any(k in r["model"].lower() for k in ("peel", "tinyasr", "voxnexus", "corvo", "whisper-large-v3", "thewhisper", "rumble"))
        ],
        "tinyasr": tinyasr_status,
    }


def compute_diff(prev: dict, curr: dict) -> dict:
    prev_tr = {r["model"]: r for r in prev.get("turkish", [])}
    curr_tr = {r["model"]: r for r in curr.get("turkish", [])}

    new_tr = [curr_tr[m] for m in curr_tr if m not in prev_tr]
    improved_tr = []
    for m, row in curr_tr.items():
        if m in prev_tr and row["fleurs_wer"] is not None and prev_tr[m]["fleurs_wer"] is not None:
            delta = round(row["fleurs_wer"] - prev_tr[m]["fleurs_wer"], 2)
            if abs(delta) >= 0.05:
                improved_tr.append({"model": m, "old_fleurs": prev_tr[m]["fleurs_wer"], "new_fleurs": row["fleurs_wer"], "delta": delta})

    tiny_changed = (
        prev.get("tinyasr", {}).get("tr_pack") != curr.get("tinyasr", {}).get("tr_pack")
        or prev.get("tinyasr", {}).get("en_pack") != curr.get("tinyasr", {}).get("en_pack")
        or prev.get("tinyasr", {}).get("latest_commit") != curr.get("tinyasr", {}).get("latest_commit")
    )
    return {
        "prev_fetched_at": prev.get("fetched_at"),
        "version_changed": prev.get("leaderboard_version") != curr.get("leaderboard_version"),
        "new_turkish_models": new_tr,
        "score_changes_turkish": improved_tr,
        "tinyasr_updated": tiny_changed,
    }


def render_table(curr: dict, open_only: bool, limit: int, diff: dict | None):
    print(f"📊 Open ASR Leaderboard — {curr['leaderboard_version']} ({curr['fetched_at'][:19]}Z)")
    if curr.get("latest_changelog"):
        print(f"   Son güncelleme: {curr['latest_changelog'][:160]}")

    tr_list = [r for r in curr["turkish"] if (r["open"] or not open_only)]
    tr_by_fleurs = sorted(
        [r for r in tr_list if r["fleurs_wer"] is not None],
        key=lambda x: x["fleurs_wer"],
    )

    print(f"\n🇹🇷 TÜRKÇE SIRALAMA ({'Sadece Açık Ağırlıklı' if open_only else 'Tümü: API + Açık Ağırlıklı'} · Avg = FLEURS + David AI Conv):")
    print(f"{'#':>3}  {'Model':46}  {'Tip':5}  {'AvgWER':>7}  {'FLEURS':>7}  {'ConvTR':>7}  {'Boyut':>7}  {'RTFx':>7}")
    print("-" * 102)
    for i, r in enumerate(tr_list[:limit], 1):
        kind = "AÇIK" if r["open"] else "API"
        tag = " ★" if r["is_new"] else ""
        size = f"{r['size_b']:.2f}B" if r["size_b"] is not None else "—"
        if r["size_b"] is not None and r["size_b"] < 0.1:
            size = f"{int(round(r['size_b']*1000))}M"
        rtfx = f"{r['rtfx']:.0f}x" if r["rtfx"] is not None else "—"
        avg = f"{r['tr_avg_wer']:.2f}%" if r["tr_avg_wer"] is not None else "—"
        fl = f"{r['fleurs_wer']:.2f}%" if r["fleurs_wer"] is not None else "—"
        cv = f"{r['conversational_wer']:.2f}%" if r["conversational_wer"] is not None else "—"
        print(f"{i:>3}  {(r['model'] + tag)[:46]:46}  {kind:5}  {avg:>7}  {fl:>7}  {cv:>7}  {size:>7}  {rtfx:>7}")

    # Highlight compact (<1B) open Turkish models specifically for VoiceType!
    compact_tr = [r for r in curr["turkish"] if r["open"] and r["size_b"] is not None and r["size_b"] <= 1.0]
    print("\n⚡ CİHAZDA (≤1B Açık Ağırlıklı) TÜRKÇE ADAYLAR:")
    for r in compact_tr[:8]:
        sz = f"{int(round(r['size_b']*1000))}M" if r["size_b"] < 1.0 else f"{r['size_b']:.1f}B"
        print(f"   • {r['model']:44} | Avg={r['tr_avg_wer']:.2f}% | FLEURS={r['fleurs_wer']:.2f}% | Conv={r['conversational_wer']:.2f}% | {sz}")

    # TinyASR upstream tracker
    ta = curr.get("tinyasr", {})
    tr_v = (ta.get("tr_pack") or {}).get("version", "?")
    en_v = (ta.get("en_pack") or {}).get("version", "?")
    lc = ta.get("latest_commit") or {}
    print(f"\n📦 TinyASR Upstream Durumu: tr-az=v{tr_v}, en=v{en_v} | Son commit: {lc.get('date','')[:10]} {lc.get('sha','')} {lc.get('title','')}")
    if tr_v == 11:
        print("   🚨 DİKKAT: TinyASR tr-az.tzf v11 (TZF8) yayınlandı! Güncelleme zamanı!")

    if diff:
        print(f"\n🔔 Önceki Kayıttan ({diff['prev_fetched_at'][:19]}Z) Bu Yana Değişiklikler:")
        if not (diff["version_changed"] or diff["new_turkish_models"] or diff["score_changes_turkish"] or diff["tinyasr_updated"]):
            print("   Değişiklik yok — sıralama güncel.")
        else:
            if diff["version_changed"]:
                print(f"   • Yeni leaderboard sürümü: {curr['leaderboard_version']}")
            for m in diff["new_turkish_models"]:
                print(f"   • YENİ Türkçe model: {m['model']} (FLEURS {m['fleurs_wer']}%, Avg {m['tr_avg_wer']}%)")
            for c in diff["score_changes_turkish"]:
                print(f"   • Skor değişimi: {c['model']} FLEURS {c['old_fleurs']}% → {c['new_fleurs']}%")
            if diff["tinyasr_updated"]:
                print("   • TinyASR HuggingFace deposunda yeni güncelleme var!")


def main():
    ap = argparse.ArgumentParser(description="Open ASR Leaderboard Turkish/English live tracker")
    ap.add_argument("--open-only", action="store_true", help="Only show open-weights models")
    ap.add_argument("--limit", type=int, default=18, help="Max Turkish rows to show")
    ap.add_argument("--save", action="store_true", help="Save snapshot to ~/.voice_typing/asr_leaderboard_snapshot.json")
    ap.add_argument("--json", action="store_true", help="Output JSON")
    args = ap.parse_args()

    curr = fetch_leaderboard_snapshot()
    diff = None
    if SNAPSHOT_PATH.exists():
        try:
            prev = json.loads(SNAPSHOT_PATH.read_text(encoding="utf-8"))
            diff = compute_diff(prev, curr)
        except Exception:
            diff = None

    if args.save or not SNAPSHOT_PATH.exists():
        SNAPSHOT_PATH.parent.mkdir(parents=True, exist_ok=True)
        SNAPSHOT_PATH.write_text(json.dumps(curr, indent=2, ensure_ascii=False), encoding="utf-8")

    if args.json:
        print(json.dumps({"current": curr, "diff": diff}, indent=2, ensure_ascii=False))
    else:
        render_table(curr, open_only=args.open_only, limit=args.limit, diff=diff)


if __name__ == "__main__":
    main()
