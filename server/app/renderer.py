"""Adaptive E-Ink lockscreen PNG renderer for Kindle & other grayscale readers.

Defaults to 1072x1448 (Kindle Paperwhite 3/4, Voyage, Kindle 11) and scales
cleanly to any common E-Ink resolution (e.g. 600x800, 758x1024, 1236x1648,
1264x1680, 1860x2480) without bitmap blur.
"""

from __future__ import annotations

from functools import lru_cache
from io import BytesIO
from pathlib import Path
from typing import Any

from PIL import Image, ImageDraw, ImageFont

SCREEN_W = 1072
SCREEN_H = 1448

MIN_SCREEN_W = 480
MAX_SCREEN_W = 2400
MIN_SCREEN_H = 600
MAX_SCREEN_H = 3200

KINDLE_PRESETS: list[dict[str, Any]] = [
    {"id": "basic", "label": "Kindle 基础版 7/8/10 (600×800)", "w": 600, "h": 800},
    {"id": "pw12", "label": "Kindle PW1 / PW2 (758×1024)", "w": 758, "h": 1024},
    {"id": "pw34", "label": "Kindle PW3 / PW4 / Voyage / 11 (1072×1448)", "w": 1072, "h": 1448},
    {"id": "pw5", "label": "Kindle PW5 / SE 6.8\" (1236×1648)", "w": 1236, "h": 1648},
    {"id": "oasis", "label": "Kindle Oasis 2/3 / PW6 7\" (1264×1680)", "w": 1264, "h": 1680},
    {"id": "scribe", "label": "Kindle Scribe 10.2\" (1860×2480)", "w": 1860, "h": 2480},
]

FONT_CANDIDATES = [
    Path("/app/fonts/NotoSansCJKsc-Regular.otf"),
    Path(__file__).resolve().parent.parent / "fonts" / "NotoSansCJKsc-Regular.otf",
    Path("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
    Path("/usr/share/fonts/truetype/wqy/wqy-zenhei.ttc"),
    Path("/System/Library/Fonts/STHeiti Medium.ttc"),
    Path("/System/Library/Fonts/PingFang.ttc"),
]


def normalize_dimensions(width: int | None = None, height: int | None = None) -> tuple[int, int]:
    """Clamp requested lockscreen dimensions to safe bounds, defaulting to PW3."""
    if not width or not height or width <= 0 or height <= 0:
        return SCREEN_W, SCREEN_H
    w = max(MIN_SCREEN_W, min(MAX_SCREEN_W, int(width)))
    h = max(MIN_SCREEN_H, min(MAX_SCREEN_H, int(height)))
    return w, h


@lru_cache(maxsize=64)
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


def _draw_checkbox(
    draw: ImageDraw.ImageDraw,
    x: int,
    y: int,
    size: int,
    checked: bool,
    radius: int = 6,
    stroke_w: int = 2,
) -> None:
    if checked:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=radius, fill=20, outline=20, width=stroke_w)
        p1 = (x + int(size * 0.22), y + int(size * 0.52))
        p2 = (x + int(size * 0.44), y + int(size * 0.74))
        p3 = (x + int(size * 0.80), y + int(size * 0.28))
        draw.line([p1, p2, p3], fill=255, width=max(2, stroke_w * 2))
    else:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=radius, fill=255, outline=20, width=max(2, stroke_w))


def render_lockscreen(
    state: dict[str, Any],
    width: int | None = None,
    height: int | None = None,
) -> bytes:
    """Render state dictionary into an 8-bit grayscale PNG at the target resolution."""
    screen_w, screen_h = normalize_dimensions(width, height)
    scale = min(screen_w / SCREEN_W, screen_h / SCREEN_H)

    def sc(val: float, minimum: int = 1) -> int:
        return max(minimum, int(round(val * scale)))

    img = Image.new("L", (screen_w, screen_h), 255)
    draw = ImageDraw.Draw(img)

    f_date = _load_font(sc(42, 20))
    f_sub = _load_font(sc(24, 12))
    f_card_title = _load_font(sc(26, 13))
    f_quote = _load_font(sc(28, 14))
    f_course = _load_font(sc(25, 13))
    f_note = _load_font(sc(21, 11))
    f_todo = _load_font(sc(28, 14))
    f_meta = _load_font(sc(22, 11))

    pad = sc(48, 22)
    cw = screen_w - pad * 2
    y = sc(42, 20)
    lw = sc(2, 1)
    lw_bold = sc(3, 2)
    card_radius = sc(18, 10)

    # --- 1. Header Bar ---
    date_str = state.get("date", "")
    weekday_cn = state.get("weekday_cn", "")
    settings = state.get("settings", {})
    child_name = settings.get("child_name", "小宝贝")
    stats = state.get("stats", {})
    done_cnt = stats.get("done", 0)
    total_cnt = stats.get("total", 0)
    percent = stats.get("percent", 0)

    badge_text = f"已完成 {done_cnt} / {total_cnt}"
    badge_pad_x = sc(18, 10)
    badge_w = int(_text_width(draw, badge_text, f_card_title)) + badge_pad_x * 2
    badge_x0 = screen_w - pad - badge_w
    badge_h = sc(58, 32)
    badge_y0 = y + sc(8, 4)

    header_max_w = max(sc(180, 120), badge_x0 - pad - sc(16, 8))
    draw.text((pad, y), _truncate_text(draw, f"{date_str}  {weekday_cn}", f_date, header_max_w), font=f_date, fill=0)
    draw.text(
        (pad, y + sc(54, 28)),
        _truncate_text(draw, f"{child_name} 的每日计划看板", f_sub, header_max_w),
        font=f_sub,
        fill=95,
    )

    draw.rounded_rectangle(
        [badge_x0, badge_y0, screen_w - pad, badge_y0 + badge_h],
        radius=sc(14, 8),
        fill=240,
        outline=40,
        width=lw,
    )
    bbox = draw.textbbox((0, 0), badge_text, font=f_card_title)
    badge_ty = badge_y0 + ((badge_h - (bbox[3] - bbox[1])) // 2) - bbox[1]
    draw.text((badge_x0 + badge_pad_x, badge_ty), badge_text, font=f_card_title, fill=0)

    y += sc(104, 56)
    draw.line([pad, y, screen_w - pad, y], fill=180, width=lw)
    y += sc(22, 12)

    # --- 2. Encouragement Card ---
    parent_title = settings.get("parent_title", "爸爸妈妈的话")
    encouragement = settings.get("encouragement", "")
    inner_pad = sc(28, 14)
    quote_line_h = sc(40, 22)
    quote_lines = _wrap_text(draw, encouragement, f_quote, cw - inner_pad * 2, max_lines=4)
    quote_box_h = sc(56, 32) + len(quote_lines) * quote_line_h + sc(20, 10)
    draw.rounded_rectangle(
        [pad, y, screen_w - pad, y + quote_box_h],
        radius=card_radius,
        fill=244,
        outline=130,
        width=lw,
    )
    draw.text((pad + sc(26, 14), y + sc(18, 10)), f"★ {parent_title}", font=f_card_title, fill=40)
    qy = y + sc(60, 34)
    for line in quote_lines:
        draw.text((pad + inner_pad, qy), line, font=f_quote, fill=0)
        qy += quote_line_h
    y += quote_box_h + sc(24, 12)

    # --- 3. Timetable Card ---
    courses = state.get("active_timetable", [])
    tt_title = state.get("active_timetable_title", "今日课程表")
    notes_list = [f"{c['subject']}({c['note']})" for c in courses if c.get("note")]
    course_row_h = sc(44, 24)

    if not courses:
        tt_body_h = sc(58, 32)
    else:
        shown_courses = courses[:10]
        rows_count = (len(shown_courses) + 1) // 2
        tt_body_h = rows_count * course_row_h + (sc(40, 22) if notes_list else sc(8, 4))

    tt_box_h = sc(58, 32) + tt_body_h + sc(16, 8)
    draw.rounded_rectangle(
        [pad, y, screen_w - pad, y + tt_box_h],
        radius=card_radius,
        fill=255,
        outline=80,
        width=lw,
    )
    draw.text((pad + sc(26, 14), y + sc(16, 9)), f"课程安排 · {tt_title}", font=f_card_title, fill=0)
    count_label = f"共 {len(courses)} 节" if courses else "休息日"
    cw_label = _text_width(draw, count_label, f_meta)
    draw.text((screen_w - pad - sc(24, 12) - cw_label, y + sc(20, 11)), count_label, font=f_meta, fill=100)
    draw.line([pad + sc(24, 12), y + sc(54, 30), screen_w - pad - sc(24, 12), y + sc(54, 30)], fill=210, width=lw)

    cy = y + sc(68, 38)
    if not courses:
        draw.text(
            (pad + inner_pad, cy + sc(4, 2)),
            _truncate_text(draw, "今天没有学校课程，安心安排阅读与兴趣活动~", f_course, cw - inner_pad * 2),
            font=f_course,
            fill=90,
        )
    else:
        col_w = (cw - inner_pad * 2) // 2
        for idx, course in enumerate(courses[:10]):
            col = idx % 2
            row = idx // 2
            cx = pad + inner_pad + col * col_w
            ry = cy + row * course_row_h
            label = f"{course.get('period_label', '')}  {course.get('subject', '')}"
            if course.get("note"):
                label += " *"
            draw.text((cx, ry), _truncate_text(draw, label, f_course, col_w - sc(16, 8)), font=f_course, fill=15)

        if notes_list:
            ny = cy + ((len(courses[:10]) + 1) // 2) * course_row_h + sc(4, 2)
            note_summary = "需带物品：" + "、".join(notes_list)
            draw.text(
                (pad + inner_pad, ny),
                _truncate_text(draw, note_summary, f_note, cw - inner_pad * 2),
                font=f_note,
                fill=60,
            )

    y += tt_box_h + sc(24, 12)

    # --- 4. Todo Checklist Card ---
    footer_top = screen_h - sc(120, 68)
    todo_box_bottom = max(y + sc(120, 76), footer_top - sc(22, 12))
    draw.rounded_rectangle(
        [pad, y, screen_w - pad, todo_box_bottom],
        radius=card_radius,
        fill=255,
        outline=40,
        width=lw_bold,
    )
    draw.text((pad + sc(26, 14), y + sc(18, 10)), "今日任务清单 (Todo)", font=f_card_title, fill=0)
    tip_text = "KOReader「今日任务」可点选打卡"
    tip_w = _text_width(draw, tip_text, f_meta)
    if screen_w >= 700:
        draw.text((screen_w - pad - sc(24, 12) - tip_w, y + sc(22, 12)), tip_text, font=f_meta, fill=110)
    draw.line([pad + sc(24, 12), y + sc(58, 32), screen_w - pad - sc(24, 12), y + sc(58, 32)], fill=200, width=lw)

    todos = state.get("todos", [])
    ty = y + sc(74, 42)
    row_h = sc(60, 34)
    cb_size = sc(28, 16)
    max_rows = max(1, (todo_box_bottom - ty - sc(42, 24)) // row_h)

    if not todos:
        draw.text(
            (pad + inner_pad, ty + sc(16, 8)),
            _truncate_text(draw, "今天还没有布置任务，可以自由阅读喜欢的好书~", f_quote, cw - inner_pad * 2),
            font=f_quote,
            fill=100,
        )
    else:
        display_todos = todos[:max_rows]
        for idx, todo in enumerate(display_todos):
            is_done = bool(todo.get("done"))
            _draw_checkbox(
                draw,
                pad + inner_pad,
                ty + sc(10, 6),
                cb_size,
                is_done,
                radius=sc(6, 3),
                stroke_w=lw,
            )

            meta_parts = []
            if todo.get("category"):
                meta_parts.append(f"[{todo['category']}]")
            if todo.get("time_hint"):
                meta_parts.append(todo["time_hint"])
            meta_str = " ".join(meta_parts)
            meta_w = _text_width(draw, meta_str, f_meta) if meta_str else 0

            title_x = pad + inner_pad + cb_size + sc(16, 10)
            title_max_w = (screen_w - pad - inner_pad) - title_x - (meta_w + sc(18, 10) if meta_str else 0)
            title_txt = _truncate_text(draw, todo.get("title", ""), f_todo, max(sc(120, 80), title_max_w))
            text_fill = 130 if is_done else 0
            draw.text((title_x, ty + sc(6, 3)), title_txt, font=f_todo, fill=text_fill)

            if is_done:
                tb = draw.textbbox((title_x, ty + sc(6, 3)), title_txt, font=f_todo)
                strike_y = (tb[1] + tb[3]) // 2
                draw.line([title_x, strike_y, tb[2], strike_y], fill=130, width=lw)

            if meta_str:
                draw.text((screen_w - pad - sc(26, 14) - meta_w, ty + sc(11, 6)), meta_str, font=f_meta, fill=100)

            if idx < len(display_todos) - 1:
                draw.line(
                    [pad + inner_pad, ty + row_h - sc(4, 2), screen_w - pad - inner_pad, ty + row_h - sc(4, 2)],
                    fill=232,
                    width=1,
                )
            ty += row_h

        if len(todos) > max_rows:
            rem = len(todos) - max_rows
            draw.text(
                (pad + inner_pad, todo_box_bottom - sc(36, 20)),
                _truncate_text(draw, f"还有 {rem} 项任务未展示，请在 KOReader 菜单中查看全部", f_note, cw - inner_pad * 2),
                font=f_note,
                fill=95,
            )

    # --- 5. Footer Progress Bar ---
    bar_x0 = pad
    bar_x1 = screen_w - pad - sc(90, 50)
    bar_y0 = footer_top + sc(6, 4)
    bar_y1 = bar_y0 + sc(28, 16)
    bar_radius = sc(12, 6)
    draw.rounded_rectangle([bar_x0, bar_y0, bar_x1, bar_y1], radius=bar_radius, fill=236, outline=60, width=lw)
    if percent > 0:
        fill_w = max(sc(24, 14), int((bar_x1 - bar_x0) * (percent / 100.0)))
        draw.rounded_rectangle([bar_x0, bar_y0, min(bar_x1, bar_x0 + fill_w), bar_y1], radius=bar_radius, fill=25)

    pct_txt = f"{percent}%"
    draw.text((bar_x1 + sc(18, 10), bar_y0 - sc(2, 1)), pct_txt, font=f_card_title, fill=0)

    sync_time = state.get("server_time", "")
    draw.text(
        (pad, footer_top + sc(48, 28)),
        _truncate_text(draw, f"最后更新 {sync_time}  ·  一步一个脚印，阅读让世界更大", f_meta, cw),
        font=f_meta,
        fill=100,
    )

    buf = BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()
