"""E-Ink lockscreen PNG renderer tailored for Kindle Paperwhite 3 (1072x1448)."""

from __future__ import annotations

from functools import lru_cache
from io import BytesIO
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

SCREEN_W = 1072
SCREEN_H = 1448

FONT_CANDIDATES = [
    Path("/app/fonts/NotoSansCJKsc-Regular.otf"),
    Path(__file__).resolve().parent.parent / "fonts" / "NotoSansCJKsc-Regular.otf",
    Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
    Path("/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc"),
    Path("/System/Library/Fonts/STHeiti Medium.ttc"),
    Path("/System/Library/Fonts/PingFang.ttc"),
]


@lru_cache(maxsize=16)
def _load_font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    for candidate in FONT_CANDIDATES:
        if candidate.is_file():
            try:
                return ImageFont.truetype(str(candidate), size=size)
            except OSError:
                continue
    return ImageFont.load_default()


def _text_width(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.ImageFont) -> float:
    return draw.textlength(text, font=font)


def _wrap_text(
    draw: ImageDraw.ImageDraw,
    text: str,
    font: ImageFont.ImageFont,
    max_width: float,
    max_lines: int | None = None,
) -> list[str]:
    """Wrap CJK/mixed text to fit max_width pixels cleanly."""
    lines: list[str] = []
    paragraphs = (text or "").replace("\r\n", "\n").split("\n")
    for para in paragraphs:
        if not para:
            lines.append("")
            continue
        current = ""
        for ch in para:
            candidate = current + ch
            if _text_width(draw, candidate, font) <= max_width or not current:
                current = candidate
            else:
                lines.append(current)
                current = ch
        if current:
            lines.append(current)

    if max_lines and len(lines) > max_lines:
        lines = lines[:max_lines]
        last = lines[-1]
        while last and _text_width(draw, last + "…", font) > max_width:
            last = last[:-1]
        lines[-1] = last + "…"
    return lines or [""]


def _truncate_text(draw: ImageDraw.ImageDraw, text: str, font: ImageFont.ImageFont, max_width: float) -> str:
    if _text_width(draw, text, font) <= max_width:
        return text
    cur = text
    while cur and _text_width(draw, cur + "…", font) > max_width:
        cur = cur[:-1]
    return cur + "…"


def _draw_checkbox(draw: ImageDraw.ImageDraw, x: int, y: int, size: int, checked: bool) -> None:
    if checked:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=6, fill=20, outline=20, width=2)
        p1 = (x + int(size * 0.22), y + int(size * 0.52))
        p2 = (x + int(size * 0.44), y + int(size * 0.74))
        p3 = (x + int(size * 0.80), y + int(size * 0.28))
        draw.line([p1, p2, p3], fill=255, width=4)
    else:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=6, fill=255, outline=20, width=3)


def render_lockscreen(state: dict[str, Any]) -> bytes:
    """Render state dictionary into an 8-bit grayscale 1072x1448 PNG."""
    img = Image.new("L", (SCREEN_W, SCREEN_H), 255)
    draw = ImageDraw.Draw(img)

    f_date = _load_font(42)
    f_sub = _load_font(24)
    f_card_title = _load_font(26)
    f_quote = _load_font(28)
    f_course = _load_font(25)
    f_note = _load_font(21)
    f_todo = _load_font(28)
    f_meta = _load_font(22)

    pad = 48
    cw = SCREEN_W - pad * 2
    y = 42

    # --- 1. Header Bar ---
    date_str = state.get("date", "")
    weekday_cn = state.get("weekday_cn", "")
    settings = state.get("settings", {})
    child_name = settings.get("child_name", "小宝贝")
    stats = state.get("stats", {})
    done_cnt = stats.get("done", 0)
    total_cnt = stats.get("total", 0)
    percent = stats.get("percent", 0)

    draw.text((pad, y), f"{date_str}  {weekday_cn}", font=f_date, fill=0)
    draw.text((pad, y + 54), f"{child_name} 的每日计划看板", font=f_sub, fill=95)

    badge_text = f"已完成 {done_cnt} / {total_cnt}"
    badge_w = int(_text_width(draw, badge_text, f_card_title)) + 36
    badge_x0 = SCREEN_W - pad - badge_w
    draw.rounded_rectangle([badge_x0, y + 8, SCREEN_W - pad, y + 66], radius=14, fill=240, outline=40, width=2)
    bbox = draw.textbbox((0, 0), badge_text, font=f_card_title)
    badge_ty = y + 8 + ((58 - (bbox[3] - bbox[1])) // 2) - bbox[1]
    draw.text((badge_x0 + 18, badge_ty), badge_text, font=f_card_title, fill=0)

    y += 104
    draw.line([pad, y, SCREEN_W - pad, y], fill=180, width=2)
    y += 22

    # --- 2. Encouragement Card ---
    parent_title = settings.get("parent_title", "爸爸妈妈的话")
    encouragement = settings.get("encouragement", "")
    quote_lines = _wrap_text(draw, encouragement, f_quote, cw - 56, max_lines=4)
    quote_box_h = 56 + len(quote_lines) * 40 + 20
    draw.rounded_rectangle([pad, y, SCREEN_W - pad, y + quote_box_h], radius=18, fill=244, outline=130, width=2)
    draw.text((pad + 26, y + 18), f"★ {parent_title}", font=f_card_title, fill=40)
    qy = y + 60
    for line in quote_lines:
        draw.text((pad + 28, qy), line, font=f_quote, fill=0)
        qy += 40
    y += quote_box_h + 24

    # --- 3. Timetable Card ---
    courses = state.get("active_timetable", [])
    tt_title = state.get("active_timetable_title", "今日课程表")
    notes_list = [f"{c['subject']}({c['note']})" for c in courses if c.get("note")]

    if not courses:
        tt_body_h = 58
    else:
        shown_courses = courses[:10]
        rows_count = (len(shown_courses) + 1) // 2
        tt_body_h = rows_count * 44 + (40 if notes_list else 8)

    tt_box_h = 58 + tt_body_h + 16
    draw.rounded_rectangle([pad, y, SCREEN_W - pad, y + tt_box_h], radius=18, fill=255, outline=80, width=2)
    draw.text((pad + 26, y + 16), f"课程安排 · {tt_title}", font=f_card_title, fill=0)
    count_label = f"共 {len(courses)} 节" if courses else "休息日"
    cw_label = _text_width(draw, count_label, f_meta)
    draw.text((SCREEN_W - pad - 24 - cw_label, y + 20), count_label, font=f_meta, fill=100)
    draw.line([pad + 24, y + 54, SCREEN_W - pad - 24, y + 54], fill=210, width=2)

    cy = y + 68
    if not courses:
        draw.text((pad + 28, cy + 4), "今天没有学校课程，安心安排阅读与兴趣活动~", font=f_course, fill=90)
    else:
        col_w = (cw - 56) // 2
        for idx, course in enumerate(courses[:10]):
            col = idx % 2
            row = idx // 2
            cx = pad + 28 + col * col_w
            ry = cy + row * 44
            label = f"{course.get('period_label', '')}  {course.get('subject', '')}"
            if course.get("note"):
                label += " *"
            draw.text((cx, ry), _truncate_text(draw, label, f_course, col_w - 16), font=f_course, fill=15)

        if notes_list:
            ny = cy + ((len(courses[:10]) + 1) // 2) * 44 + 4
            note_summary = "需带物品：" + "、".join(notes_list)
            draw.text(
                (pad + 28, ny),
                _truncate_text(draw, note_summary, f_note, cw - 56),
                font=f_note,
                fill=60,
            )

    y += tt_box_h + 24

    # --- 4. Todo Checklist Card ---
    footer_top = SCREEN_H - 120
    todo_box_bottom = footer_top - 22
    draw.rounded_rectangle([pad, y, SCREEN_W - pad, todo_box_bottom], radius=18, fill=255, outline=40, width=3)
    draw.text((pad + 26, y + 18), "今日任务清单 (Todo)", font=f_card_title, fill=0)
    tip_text = "KOReader「今日任务」可点选打卡"
    tip_w = _text_width(draw, tip_text, f_meta)
    draw.text((SCREEN_W - pad - 24 - tip_w, y + 22), tip_text, font=f_meta, fill=110)
    draw.line([pad + 24, y + 58, SCREEN_W - pad - 24, y + 58], fill=200, width=2)

    todos = state.get("todos", [])
    ty = y + 74
    row_h = 60
    max_rows = max(1, (todo_box_bottom - ty - 42) // row_h)

    if not todos:
        draw.text((pad + 28, ty + 16), "今天还没有布置任务，可以自由阅读喜欢的好书~", font=f_quote, fill=100)
    else:
        display_todos = todos[:max_rows]
        for idx, todo in enumerate(display_todos):
            is_done = bool(todo.get("done"))
            _draw_checkbox(draw, pad + 28, ty + 10, 28, is_done)

            meta_parts = []
            if todo.get("category"):
                meta_parts.append(f"[{todo['category']}]")
            if todo.get("time_hint"):
                meta_parts.append(todo["time_hint"])
            meta_str = " ".join(meta_parts)
            meta_w = _text_width(draw, meta_str, f_meta) if meta_str else 0

            title_x = pad + 72
            title_max_w = (SCREEN_W - pad - 28) - title_x - (meta_w + 18 if meta_str else 0)
            title_txt = _truncate_text(draw, todo.get("title", ""), f_todo, max(120, title_max_w))
            text_fill = 130 if is_done else 0
            draw.text((title_x, ty + 6), title_txt, font=f_todo, fill=text_fill)

            if is_done:
                tb = draw.textbbox((title_x, ty + 6), title_txt, font=f_todo)
                strike_y = (tb[1] + tb[3]) // 2
                draw.line([title_x, strike_y, tb[2], strike_y], fill=130, width=2)

            if meta_str:
                draw.text((SCREEN_W - pad - 26 - meta_w, ty + 11), meta_str, font=f_meta, fill=100)

            if idx < len(display_todos) - 1:
                draw.line([pad + 28, ty + row_h - 4, SCREEN_W - pad - 28, ty + row_h - 4], fill=232, width=1)
            ty += row_h

        if len(todos) > max_rows:
            rem = len(todos) - max_rows
            draw.text(
                (pad + 28, todo_box_bottom - 36),
                f"还有 {rem} 项任务未展示，请在 KOReader 菜单中查看全部",
                font=f_note,
                fill=95,
            )

    # --- 5. Footer Progress Bar ---
    bar_x0 = pad
    bar_x1 = SCREEN_W - pad - 90
    bar_y0 = footer_top + 6
    bar_y1 = bar_y0 + 28
    draw.rounded_rectangle([bar_x0, bar_y0, bar_x1, bar_y1], radius=12, fill=236, outline=60, width=2)
    if percent > 0:
        fill_w = max(24, int((bar_x1 - bar_x0) * (percent / 100.0)))
        draw.rounded_rectangle([bar_x0, bar_y0, min(bar_x1, bar_x0 + fill_w), bar_y1], radius=12, fill=25)

    pct_txt = f"{percent}%"
    draw.text((bar_x1 + 18, bar_y0 - 2), pct_txt, font=f_card_title, fill=0)

    sync_time = state.get("server_time", "")
    draw.text(
        (pad, footer_top + 48),
        f"最后更新 {sync_time}  ·  一步一个脚印，阅读让世界更大",
        font=f_meta,
        fill=100,
    )

    buf = BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()
