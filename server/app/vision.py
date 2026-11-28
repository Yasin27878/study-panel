"""Timetable recognition helpers (Vision LLM + smart text/table parser) for Study Panel."""

from __future__ import annotations

import json
import re
import urllib.error
import urllib.request
from typing import Any

WEEKDAY_KEY_ALIASES: dict[str, str] = {
    "1": "1", "周一": "1", "星期一": "1", "礼拜一": "1", "mon": "1", "monday": "1", "一": "1",
    "2": "2", "周二": "2", "星期二": "2", "礼拜二": "2", "tue": "2", "tuesday": "2", "二": "2",
    "3": "3", "周三": "3", "星期三": "3", "礼拜三": "3", "wed": "3", "wednesday": "3", "三": "3",
    "4": "4", "周四": "4", "星期四": "4", "礼拜四": "4", "thu": "4", "thursday": "4", "四": "4",
    "5": "5", "周五": "5", "星期五": "5", "礼拜五": "5", "fri": "5", "friday": "5", "五": "5",
    "6": "6", "周六": "6", "星期六": "6", "礼拜六": "6", "sat": "6", "saturday": "6", "六": "6",
    "7": "7", "周日": "7", "周天": "7", "星期日": "7", "星期天": "7", "礼拜日": "7", "礼拜天": "7", "sun": "7", "sunday": "7", "日": "7", "天": "7",
}

TIMETABLE_VISION_PROMPT = """你是一位精确识别学校课程表图片的助手。
请仔细查看图片中的课程表（包含横向/纵向排版、合并单元格或手写备注），按星期一到星期日提取全部课程，并只输出合法 JSON（不要附加解释文字），格式严格如下：
{
  "weekdays": {
    "1": [
      {"period_order": 1, "period_label": "第1节", "subject": "语文", "note": ""},
      {"period_order": 2, "period_label": "第2节", "subject": "数学", "note": ""}
    ],
    "2": []
  }
}
规则：
1. key 使用 "1"~"7" 分别代表周一~周日，只包含图片里有课或明确列出的星期。
2. 忽略午休、大课间、眼保健操等非上课占位（除非明确是特色课程如阅读/练字），保留自习/班会/社团等课程。
3. 如果某节课括号或旁边标了需要携带的物品（如"穿运动鞋"、"带水彩笔"、"素描本"），提取到 "note"，并保持 "subject" 简洁干净。
4. 如果原本有节次名称（如"上午1"、"第3节"、"08:30"），填入 "period_label"；没有则填 "第1节"、"第2节" 等。
"""


class VisionError(RuntimeError):
    """Domain error raised for invalid vision input, config, or upstream responses."""


def _map_weekday_key(raw: Any) -> str | None:
    s = str(raw or "").strip().lower()
    if s in WEEKDAY_KEY_ALIASES:
        return WEEKDAY_KEY_ALIASES[s]
    for alias, day in WEEKDAY_KEY_ALIASES.items():
        if len(alias) >= 2 and alias in s:
            return day
    return None


def _split_subject_and_note(text: str) -> tuple[str, str]:
    clean = re.sub(r"\s+", " ", (text or "").strip())
    if not clean or clean in {"-", "—", "/", "无", "空", "休息", "午休"}:
        return "", ""
    note = ""
    m = re.search(r"[（(\[]([^()\[\]（）]{1,40})[）)\]]\s*$", clean)
    if m:
        candidate_note = m.group(1).strip()
        if candidate_note and any(k in candidate_note for k in ("带", "穿", "准备", "需", "用具", "器材", "本", "笔", "鞋", "服", "琴", "球")):
            note = candidate_note
            clean = clean[:m.start()].strip()
    return clean[:40], note[:60]


def normalize_weekdays_map(raw_obj: Any) -> dict[str, list[dict[str, Any]]]:
    """Normalize arbitrary recognized JSON/dict structure into {"1": [...], ...}."""
    if not isinstance(raw_obj, dict):
        raise VisionError("解析结果格式不正确，期望 JSON 对象")
    source = raw_obj.get("weekdays") if isinstance(raw_obj.get("weekdays"), dict) else raw_obj

    result: dict[str, list[dict[str, Any]]] = {}
    for raw_day, items in source.items():
        day_key = _map_weekday_key(raw_day)
        if not day_key or not isinstance(items, list):
            continue
        cleaned_items: list[dict[str, Any]] = []
        for idx, entry in enumerate(items, start=1):
            if isinstance(entry, str):
                subj, note = _split_subject_and_note(entry)
                if not subj:
                    continue
                cleaned_items.append({
                    "period_order": len(cleaned_items) + 1,
                    "period_label": f"第{idx}节",
                    "subject": subj,
                    "note": note,
                })
            elif isinstance(entry, dict):
                raw_subj = str(entry.get("subject") or entry.get("course") or entry.get("name") or "").strip()
                subj, inferred_note = _split_subject_and_note(raw_subj)
                if not subj:
                    continue
                note = str(entry.get("note") or inferred_note or "").strip()[:60]
                label = str(entry.get("period_label") or f"第{idx}节").strip()[:24]
                order = int(entry.get("period_order") or idx)
                cleaned_items.append({
                    "period_order": order,
                    "period_label": label or f"第{idx}节",
                    "subject": subj,
                    "note": note,
                })
        result[day_key] = cleaned_items
    return result


def _extract_json_block(text: str) -> Any:
    raw = (text or "").strip()
    fenced = re.search(r"```(?:json)?\s*([\s\S]*?)\s*```", raw, re.IGNORECASE)
    if fenced:
        raw = fenced.group(1).strip()
    if not raw.startswith("{"):
        start = raw.find("{")
        end = raw.rfind("}")
        if start != -1 and end > start:
            raw = raw[start:end + 1]
    return json.loads(raw)


def _split_row_cells(line: str, sep: str | None = None) -> list[str]:
    if sep == "|":
        parts = [c.strip() for c in line.strip().strip("|").split("|")]
        return parts
    if "\t" in line:
        return [c.strip() for c in line.split("\t")]
    if "|" in line:
        return [c.strip() for c in line.strip().strip("|").split("|")]
    return [c.strip() for c in re.split(r"[,，]+", line)]


def parse_timetable_text(raw_text: str) -> dict[str, list[dict[str, Any]]]:
    """Parse JSON, Markdown/TSV/CSV table, or per-weekday text lines into normalized timetable."""
    text = (raw_text or "").strip()
    if not text:
        raise VisionError("请输入或粘贴课程表内容")

    # 1. JSON format (including output pasted from mobile AI apps)
    if "{" in text and "}" in text:
        try:
            obj = _extract_json_block(text)
            normalized = normalize_weekdays_map(obj)
            if normalized:
                return normalized
        except (ValueError, TypeError, VisionError):
            pass

    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]

    # 2. Tabular format: header row contains weekday names (Monday..Sunday)
    for hdr_idx, line in enumerate(lines[:5]):
        sep = "|" if "|" in line else None
        cells = _split_row_cells(line, sep=sep)
        col_days: dict[int, str] = {}
        for col_idx, cell in enumerate(cells):
            d = _map_weekday_key(cell)
            if d and len(cell) <= 6:
                col_days[col_idx] = d
        if len(col_days) >= 2:
            out: dict[str, list[dict[str, Any]]] = {d: [] for d in col_days.values()}
            period_seq = 0
            for row_line in lines[hdr_idx + 1:]:
                if re.match(r"^[\s|\-:]+$", row_line):
                    continue
                row_cells = _split_row_cells(row_line, sep=sep)
                if not row_cells:
                    continue
                first_col = row_cells[0] if 0 not in col_days else ""
                # Skip rows whose cells look purely empty/divider
                period_seq += 1
                p_label = first_col if first_col and len(first_col) <= 18 else f"第{period_seq}节"
                for col_idx, day_key in col_days.items():
                    if col_idx >= len(row_cells):
                        continue
                    subj, note = _split_subject_and_note(row_cells[col_idx])
                    if subj:
                        out[day_key].append({
                            "period_order": len(out[day_key]) + 1,
                            "period_label": p_label,
                            "subject": subj,
                            "note": note,
                        })
            non_empty = {k: v for k, v in out.items() if v}
            if non_empty:
                return non_empty

    # 3. Line-by-line / weekday-grouped format ("周一：语文、数学..." or "星期一\n语文\n数学")
    grouped: dict[str, list[dict[str, Any]]] = {}
    current_day: str | None = None
    for line in lines:
        m = re.match(r"^(周[一二三四五六日天]|星期[一二三四五六日天]|礼拜[一二三四五六日天])\s*[:：\-]?\s*(.*)$", line)
        if m:
            current_day = _map_weekday_key(m.group(1))
            rest = m.group(2).strip()
            if current_day and current_day not in grouped:
                grouped[current_day] = []
            if current_day and rest:
                for token in re.split(r"[、,，/\s]+", rest):
                    subj, note = _split_subject_and_note(token)
                    if subj:
                        idx = len(grouped[current_day]) + 1
                        grouped[current_day].append({
                            "period_order": idx,
                            "period_label": f"第{idx}节",
                            "subject": subj,
                            "note": note,
                        })
            continue

        if current_day:
            # Optional leading period prefix like "第1节 语文" or "1. 数学"
            pm = re.match(r"^(第?\d+节|上午\d*|下午\d*|\d+[\.、\)])\s*(.+)$", line)
            if pm:
                p_label = pm.group(1).rstrip(".、)")
                if p_label.isdigit():
                    p_label = f"第{p_label}节"
                subj, note = _split_subject_and_note(pm.group(2))
            else:
                idx = len(grouped[current_day]) + 1
                p_label = f"第{idx}节"
                subj, note = _split_subject_and_note(line)
            if subj:
                grouped[current_day].append({
                    "period_order": len(grouped[current_day]) + 1,
                    "period_label": p_label[:24],
                    "subject": subj,
                    "note": note,
                })

    non_empty_grouped = {k: v for k, v in grouped.items() if v}
    if non_empty_grouped:
        return non_empty_grouped

    raise VisionError("未能识别出课程内容，请检查格式或点击「复制识图提示词」生成标准 JSON 后粘贴")


def parse_timetable_image(
    image_data_url: str,
    api_base: str,
    api_key: str,
    model: str,
) -> dict[str, list[dict[str, Any]]]:
    """Call an OpenAI-compatible Vision API to extract structured weekday courses from a photo."""
    img = (image_data_url or "").strip()
    if not (img.startswith("data:image/") or img.startswith("http://") or img.startswith("https://")):
        raise VisionError("请上传有效的图片文件")
    if len(img) > 10 * 1024 * 1024:
        raise VisionError("图片体积过大，请缩小后重试")

    base = (api_base or "").strip().rstrip("/")
    mdl = (model or "").strip()
    key = (api_key or "").strip()
    if not base or not mdl:
        raise VisionError("尚未配置 AI 识图接口（可在当前页展开「识图设置」填写，或使用下方的免费文本/AI 粘贴导入）")

    endpoint = base if base.endswith("/chat/completions") else f"{base}/chat/completions"
    payload = {
        "model": mdl,
        "temperature": 0.1,
        "messages": [
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": TIMETABLE_VISION_PROMPT},
                    {"type": "image_url", "image_url": {"url": img}},
                ],
            }
        ],
    }

    headers = {"Content-Type": "application/json"}
    if key:
        headers["Authorization"] = f"Bearer {key}"

    req = urllib.request.Request(
        endpoint,
        data=json.dumps(payload).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=45) as resp:
            resp_data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        detail = ""
        try:
            detail = exc.read().decode("utf-8", errors="ignore")[:240]
        except OSError:
            pass
        raise VisionError(f"识图接口返回错误 HTTP {exc.code}: {detail}") from exc
    except Exception as exc:
        raise VisionError(f"连接识图接口失败: {exc}") from exc

    try:
        content = resp_data["choices"][0]["message"]["content"]
        if isinstance(content, list):
            content = "\n".join(
                str(part.get("text", "")) for part in content if isinstance(part, dict)
            )
        parsed = _extract_json_block(str(content))
    except Exception as exc:
        raise VisionError(f"解析识图返回结果失败: {exc}") from exc

    normalized = normalize_weekdays_map(parsed)
    if not normalized:
        raise VisionError("图片中未识别到有效课程，请尝试换一张更清晰或正向裁剪的图片")
    return normalized
