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

LOCKSCREEN_THEMES: list[dict[str, str]] = [
    {"id": "classic", "name": "经典卡片", "desc": "均衡卡片布局，信息清晰全面"},
    {"id": "newspaper", "name": "极简晨报", "desc": "报刊双栏排版，优雅印刷质感"},
    {"id": "notebook", "name": "手账方格", "desc": "点阵纸面与活页装订，手账笔记风"},
    {"id": "focus", "name": "专注海报", "desc": "大字突出下一步任务与专注成果"},
    {"id": "dark", "name": "夜间反色", "desc": "深黑底高对比，夜间暖光护眼"},
]

LOCKSCREEN_THEME_IDS: tuple[str, ...] = tuple(t["id"] for t in LOCKSCREEN_THEMES)


def normalize_theme(theme: str | None) -> str:
    val = (theme or "").strip().lower()
    return val if val in LOCKSCREEN_THEME_IDS else "classic"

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
    ink: int = 20,
    paper: int = 255,
) -> None:
    if checked:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=radius, fill=ink, outline=ink, width=stroke_w)
        p1 = (x + int(size * 0.22), y + int(size * 0.52))
        p2 = (x + int(size * 0.44), y + int(size * 0.74))
        p3 = (x + int(size * 0.80), y + int(size * 0.28))
        draw.line([p1, p2, p3], fill=paper, width=max(2, stroke_w * 2))
    else:
        draw.rounded_rectangle([x, y, x + size, y + size], radius=radius, fill=paper, outline=ink, width=max(2, stroke_w))


def _pomodoro_label(state: dict[str, Any]) -> str:
    pomo = state.get("pomodoro") or {}
    cnt = int(pomo.get("today_count") or 0)
    mins = int(pomo.get("today_minutes") or 0)
    if cnt > 0:
        return f"专注 {cnt} 番茄 ({mins}分)"
    return ""


def _render_classic_or_dark(
    state: dict[str, Any],
    screen_w: int,
    screen_h: int,
    dark: bool = False,
) -> Image.Image:
    scale = min(screen_w / SCREEN_W, screen_h / SCREEN_H)

    def sc(val: float, minimum: int = 1) -> int:
        return max(minimum, int(round(val * scale)))

    # High-contrast grayscale palette for light vs dark E-Ink modes
    c_bg = 18 if dark else 255
    c_card = 32 if dark else 255
    c_card_alt = 40 if dark else 244
    c_badge_bg = 44 if dark else 240
    c_fg = 248 if dark else 0
    c_fg_body = 235 if dark else 15
    c_sub = 185 if dark else 95
    c_muted = 155 if dark else 110
    c_done = 135 if dark else 130
    c_border = 180 if dark else 80
    c_border_bold = 230 if dark else 40
    c_rule = 75 if dark else 210
    c_row_div = 58 if dark else 232
    c_bar_bg = 46 if dark else 236
    c_bar_fill = 235 if dark else 25
    c_cb_ink = 238 if dark else 20
    c_cb_paper = 28 if dark else 255

    img = Image.new("L", (screen_w, screen_h), c_bg)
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
    draw.text((pad, y), _truncate_text(draw, f"{date_str}  {weekday_cn}", f_date, header_max_w), font=f_date, fill=c_fg)
    pomo_str = _pomodoro_label(state)
    sub_line = f"{child_name} 的每日计划看板" + (f"  ·  {pomo_str}" if pomo_str else "")
    draw.text(
        (pad, y + sc(54, 28)),
        _truncate_text(draw, sub_line, f_sub, header_max_w),
        font=f_sub,
        fill=c_sub,
    )

    draw.rounded_rectangle(
        [badge_x0, badge_y0, screen_w - pad, badge_y0 + badge_h],
        radius=sc(14, 8),
        fill=c_badge_bg,
        outline=c_border_bold,
        width=lw,
    )
    bbox = draw.textbbox((0, 0), badge_text, font=f_card_title)
    badge_ty = badge_y0 + ((badge_h - (bbox[3] - bbox[1])) // 2) - bbox[1]
    draw.text((badge_x0 + badge_pad_x, badge_ty), badge_text, font=f_card_title, fill=c_fg)

    y += sc(104, 56)
    draw.line([pad, y, screen_w - pad, y], fill=c_rule, width=lw)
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
        fill=c_card_alt,
        outline=c_border,
        width=lw,
    )
    draw.text((pad + sc(26, 14), y + sc(18, 10)), f"★ {parent_title}", font=f_card_title, fill=c_sub if dark else 40)
    qy = y + sc(60, 34)
    for line in quote_lines:
        draw.text((pad + inner_pad, qy), line, font=f_quote, fill=c_fg)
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
        fill=c_card,
        outline=c_border,
        width=lw,
    )
    draw.text((pad + sc(26, 14), y + sc(16, 9)), f"课程安排 · {tt_title}", font=f_card_title, fill=c_fg)
    count_label = f"共 {len(courses)} 节" if courses else "休息日"
    cw_label = _text_width(draw, count_label, f_meta)
    draw.text((screen_w - pad - sc(24, 12) - cw_label, y + sc(20, 11)), count_label, font=f_meta, fill=c_muted)
    draw.line([pad + sc(24, 12), y + sc(54, 30), screen_w - pad - sc(24, 12), y + sc(54, 30)], fill=c_rule, width=lw)

    cy = y + sc(68, 38)
    if not courses:
        draw.text(
            (pad + inner_pad, cy + sc(4, 2)),
            _truncate_text(draw, "今天没有学校课程，安心安排阅读与兴趣活动~", f_course, cw - inner_pad * 2),
            font=f_course,
            fill=c_sub,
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
            draw.text((cx, ry), _truncate_text(draw, label, f_course, col_w - sc(16, 8)), font=f_course, fill=c_fg_body)

        if notes_list:
            ny = cy + ((len(courses[:10]) + 1) // 2) * course_row_h + sc(4, 2)
            note_summary = "需带物品：" + "、".join(notes_list)
            draw.text(
                (pad + inner_pad, ny),
                _truncate_text(draw, note_summary, f_note, cw - inner_pad * 2),
                font=f_note,
                fill=c_sub,
            )

    y += tt_box_h + sc(24, 12)

    # --- 4. Todo Checklist Card ---
    footer_top = screen_h - sc(120, 68)
    todo_box_bottom = max(y + sc(120, 76), footer_top - sc(22, 12))
    draw.rounded_rectangle(
        [pad, y, screen_w - pad, todo_box_bottom],
        radius=card_radius,
        fill=c_card,
        outline=c_border_bold,
        width=lw_bold,
    )
    draw.text((pad + sc(26, 14), y + sc(18, 10)), "今日任务清单 (Todo)", font=f_card_title, fill=c_fg)
    tip_text = "KOReader「今日任务」可点选打卡"
    tip_w = _text_width(draw, tip_text, f_meta)
    if screen_w >= 700:
        draw.text((screen_w - pad - sc(24, 12) - tip_w, y + sc(22, 12)), tip_text, font=f_meta, fill=c_muted)
    draw.line([pad + sc(24, 12), y + sc(58, 32), screen_w - pad - sc(24, 12), y + sc(58, 32)], fill=c_rule, width=lw)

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
            fill=c_sub,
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
                ink=c_cb_ink,
                paper=c_cb_paper,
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
            text_fill = c_done if is_done else c_fg
            draw.text((title_x, ty + sc(6, 3)), title_txt, font=f_todo, fill=text_fill)

            if is_done:
                tb = draw.textbbox((title_x, ty + sc(6, 3)), title_txt, font=f_todo)
                strike_y = (tb[1] + tb[3]) // 2
                draw.line([title_x, strike_y, tb[2], strike_y], fill=c_done, width=lw)

            if meta_str:
                draw.text((screen_w - pad - sc(26, 14) - meta_w, ty + sc(11, 6)), meta_str, font=f_meta, fill=c_muted)

            if idx < len(display_todos) - 1:
                draw.line(
                    [pad + inner_pad, ty + row_h - sc(4, 2), screen_w - pad - inner_pad, ty + row_h - sc(4, 2)],
                    fill=c_row_div,
                    width=1,
                )
            ty += row_h

        if len(todos) > max_rows:
            rem = len(todos) - max_rows
            draw.text(
                (pad + inner_pad, todo_box_bottom - sc(36, 20)),
                _truncate_text(draw, f"还有 {rem} 项任务未展示，请在 KOReader 菜单中查看全部", f_note, cw - inner_pad * 2),
                font=f_note,
                fill=c_sub,
            )

    # --- 5. Footer Progress Bar ---
    bar_x0 = pad
    bar_x1 = screen_w - pad - sc(90, 50)
    bar_y0 = footer_top + sc(6, 4)
    bar_y1 = bar_y0 + sc(28, 16)
    bar_radius = sc(12, 6)
    draw.rounded_rectangle([bar_x0, bar_y0, bar_x1, bar_y1], radius=bar_radius, fill=c_bar_bg, outline=c_border, width=lw)
    if percent > 0:
        fill_w = max(sc(24, 14), int((bar_x1 - bar_x0) * (percent / 100.0)))
        draw.rounded_rectangle([bar_x0, bar_y0, min(bar_x1, bar_x0 + fill_w), bar_y1], radius=bar_radius, fill=c_bar_fill)

    pct_txt = f"{percent}%"
    draw.text((bar_x1 + sc(18, 10), bar_y0 - sc(2, 1)), pct_txt, font=f_card_title, fill=c_fg)

    sync_time = state.get("server_time", "")
    footer_note = f"最后更新 {sync_time}  ·  " + (pomo_str if pomo_str else "一步一个脚印，阅读让世界更大")
    draw.text(
        (pad, footer_top + sc(48, 28)),
        _truncate_text(draw, footer_note, f_meta, cw),
        font=f_meta,
        fill=c_muted,
    )
    return img


def _render_newspaper(state: dict[str, Any], screen_w: int, screen_h: int) -> Image.Image:
    """Editorial morning gazette style: double-ruled masthead, centered quote, 2-column body."""
    scale = min(screen_w / SCREEN_W, screen_h / SCREEN_H)

    def sc(val: float, minimum: int = 1) -> int:
        return max(minimum, int(round(val * scale)))

    img = Image.new("L", (screen_w, screen_h), 255)
    draw = ImageDraw.Draw(img)

    f_mast = _load_font(sc(50, 24))
    f_big_pct = _load_font(sc(68, 32))
    f_head = _load_font(sc(26, 13))
    f_quote = _load_font(sc(29, 15))
    f_body = _load_font(sc(26, 13))
    f_meta = _load_font(sc(21, 11))

    pad = sc(48, 22)
    cw = screen_w - pad * 2
    lw = sc(2, 1)
    lw_bold = sc(4, 2)
    y = sc(38, 18)

    settings = state.get("settings", {})
    child_name = settings.get("child_name", "小宝贝")
    date_str = state.get("date", "")
    weekday_cn = state.get("weekday_cn", "")
    stats = state.get("stats", {})
    done_cnt = stats.get("done", 0)
    total_cnt = stats.get("total", 0)
    percent = stats.get("percent", 0)

    # Top double rule + Masthead
    draw.line([pad, y, screen_w - pad, y], fill=0, width=lw_bold)
    y += sc(14, 7)
    mast_title = _truncate_text(draw, f"{child_name} · 每日学习晨报", f_mast, cw)
    mw = _text_width(draw, mast_title, f_mast)
    draw.text((pad + (cw - mw) // 2, y), mast_title, font=f_mast, fill=0)
    y += sc(64, 32)

    draw.line([pad, y, screen_w - pad, y], fill=0, width=lw)
    y += sc(10, 5)
    left_info = f"{date_str}  {weekday_cn}"
    pomo_str = _pomodoro_label(state)
    right_info = f"任务 {done_cnt}/{total_cnt}" + (f" · {pomo_str}" if pomo_str else "")
    draw.text((pad, y), left_info, font=f_meta, fill=40)
    rw = _text_width(draw, right_info, f_meta)
    draw.text((screen_w - pad - rw, y), right_info, font=f_meta, fill=40)
    y += sc(34, 18)
    draw.line([pad, y, screen_w - pad, y], fill=0, width=lw_bold)
    y += sc(26, 14)

    # Centered Editorial Quote
    parent_title = settings.get("parent_title", "爸爸妈妈的话")
    encouragement = settings.get("encouragement", "")
    pt_label = f"—— {parent_title} ——"
    ptw = _text_width(draw, pt_label, f_meta)
    draw.text((pad + (cw - ptw) // 2, y), pt_label, font=f_meta, fill=80)
    y += sc(34, 18)

    quote_lines = _wrap_text(draw, f"「 {encouragement} 」", f_quote, cw - sc(40, 20), max_lines=3)
    for line in quote_lines:
        lw_txt = _text_width(draw, line, f_quote)
        draw.text((pad + (cw - lw_txt) // 2, y), line, font=f_quote, fill=0)
        y += sc(42, 22)
    y += sc(14, 8)
    draw.line([pad, y, screen_w - pad, y], fill=120, width=lw)
    y += sc(24, 12)

    # Two-Column Editorial Body: Left (Todos 60%), Right (Stats + Timetable 40%)
    footer_y = screen_h - sc(74, 40)
    gutter = sc(30, 16)
    left_w = int((cw - gutter) * 0.58)
    right_x = pad + left_w + gutter
    right_w = screen_w - pad - right_x
    div_x = pad + left_w + gutter // 2
    draw.line([div_x, y, div_x, footer_y - sc(18, 10)], fill=170, width=1)

    # Left Column: Today's Checklist
    ly = y
    draw.text((pad, ly), "今日待办清单", font=f_head, fill=0)
    ly += sc(36, 20)
    draw.line([pad, ly, pad + left_w, ly], fill=0, width=lw)
    ly += sc(18, 10)

    todos = state.get("todos", [])
    row_h = sc(62, 34)
    cb_size = sc(24, 14)
    max_rows = max(1, (footer_y - ly - sc(24, 12)) // row_h)
    if not todos:
        draw.text((pad, ly + sc(10, 6)), "今日暂无待办，自由阅读吧~", font=f_body, fill=90)
    else:
        for idx, todo in enumerate(todos[:max_rows]):
            is_done = bool(todo.get("done"))
            _draw_checkbox(draw, pad, ly + sc(8, 4), cb_size, is_done, radius=sc(3, 2), stroke_w=lw)
            tx = pad + cb_size + sc(14, 8)
            avail = left_w - (cb_size + sc(14, 8))
            t_txt = _truncate_text(draw, todo.get("title", ""), f_body, avail)
            draw.text((tx, ly + sc(4, 2)), t_txt, font=f_body, fill=130 if is_done else 0)
            if is_done:
                tb = draw.textbbox((tx, ly + sc(4, 2)), t_txt, font=f_body)
                sy = (tb[1] + tb[3]) // 2
                draw.line([tx, sy, tb[2], sy], fill=130, width=lw)
            sub_parts = [p for p in (todo.get("category"), todo.get("time_hint")) if p]
            if sub_parts:
                draw.text((tx, ly + sc(34, 18)), _truncate_text(draw, " · ".join(sub_parts), f_meta, avail), font=f_meta, fill=110)
            ly += row_h

    # Right Column: Progress Summary Box + Timetable
    ry = y
    box_h = sc(168, 92)
    draw.rectangle([right_x, ry, screen_w - pad, ry + box_h], fill=244, outline=0, width=lw)
    pct_str = f"{percent}%"
    pw = _text_width(draw, pct_str, f_big_pct)
    draw.text((right_x + (right_w - pw) // 2, ry + sc(16, 8)), pct_str, font=f_big_pct, fill=0)
    stat_sub = f"已完成 {done_cnt} / {total_cnt} 项"
    sw_txt = _text_width(draw, stat_sub, f_meta)
    draw.text((right_x + (right_w - sw_txt) // 2, ry + sc(102, 56)), stat_sub, font=f_meta, fill=50)
    if pomo_str:
        pmw = _text_width(draw, pomo_str, f_meta)
        draw.text((right_x + (right_w - pmw) // 2, ry + sc(132, 72)), pomo_str, font=f_meta, fill=70)
    ry += box_h + sc(26, 14)

    tt_title = state.get("active_timetable_title", "今日课程表")
    draw.text((right_x, ry), _truncate_text(draw, tt_title, f_head, right_w), font=f_head, fill=0)
    ry += sc(36, 20)
    draw.line([right_x, ry, screen_w - pad, ry], fill=0, width=lw)
    ry += sc(16, 8)

    courses = state.get("active_timetable", [])
    c_row_h = sc(44, 24)
    max_courses = max(1, (footer_y - ry - sc(24, 12)) // c_row_h)
    if not courses:
        draw.text((right_x, ry + sc(6, 3)), "今日无课 · 休息日", font=f_body, fill=90)
    else:
        for course in courses[:max_courses]:
            lbl = f"{course.get('period_label', '')}  {course.get('subject', '')}"
            if course.get("note"):
                lbl += f" ({course['note']})"
            draw.text((right_x, ry), _truncate_text(draw, lbl, f_body, right_w), font=f_body, fill=15)
            ry += c_row_h

    # Editorial Footer
    draw.line([pad, footer_y, screen_w - pad, footer_y], fill=0, width=lw)
    sync_time = state.get("server_time", "")
    draw.text((pad, footer_y + sc(14, 8)), f"STUDY PANEL GAZETTE · 更新于 {sync_time}", font=f_meta, fill=80)
    return img


def _render_notebook(state: dict[str, Any], screen_w: int, screen_h: int) -> Image.Image:
    """Dot-grid paper notebook with binder rings, ruled checklist, and stamped progress."""
    scale = min(screen_w / SCREEN_W, screen_h / SCREEN_H)

    def sc(val: float, minimum: int = 1) -> int:
        return max(minimum, int(round(val * scale)))

    img = Image.new("L", (screen_w, screen_h), 255)
    draw = ImageDraw.Draw(img)

    # 1. Subtle dot-grid paper background
    dot_step = sc(32, 18)
    dot_r = max(1, sc(1.5, 1))
    for gx in range(sc(32, 16), screen_w - sc(20, 10), dot_step):
        for gy in range(sc(86, 46), screen_h - sc(24, 12), dot_step):
            draw.ellipse([gx - dot_r, gy - dot_r, gx + dot_r, gy + dot_r], fill=215)

    # 2. Top spiral binder rings
    ring_count = 11
    ring_margin = sc(64, 30)
    ring_span = (screen_w - ring_margin * 2) // max(1, ring_count - 1)
    ring_r = sc(10, 5)
    ring_y = sc(34, 18)
    draw.line([0, ring_y + ring_r + sc(14, 8), screen_w, ring_y + ring_r + sc(14, 8)], fill=160, width=sc(2, 1))
    for i in range(ring_count):
        rx = ring_margin + i * ring_span
        draw.ellipse([rx - ring_r, ring_y - ring_r, rx + ring_r, ring_y + ring_r], fill=240, outline=50, width=sc(2, 1))
        draw.rectangle([rx - sc(3, 2), 0, rx + sc(3, 2), ring_y], fill=40)

    f_date = _load_font(sc(40, 20))
    f_head = _load_font(sc(26, 13))
    f_body = _load_font(sc(27, 14))
    f_meta = _load_font(sc(21, 11))

    pad = sc(56, 26)
    cw = screen_w - pad * 2
    lw = sc(2, 1)
    y = sc(84, 44)

    settings = state.get("settings", {})
    child_name = settings.get("child_name", "小宝贝")
    date_str = state.get("date", "")
    weekday_cn = state.get("weekday_cn", "")
    stats = state.get("stats", {})
    done_cnt = stats.get("done", 0)
    total_cnt = stats.get("total", 0)
    percent = stats.get("percent", 0)
    pomo_str = _pomodoro_label(state)

    # Header + circular progress stamp
    stamp_r = sc(48, 26)
    stamp_cx = screen_w - pad - stamp_r
    stamp_cy = y + stamp_r
    draw.ellipse([stamp_cx - stamp_r, stamp_cy - stamp_r, stamp_cx + stamp_r, stamp_cy + stamp_r], fill=255, outline=20, width=sc(3, 2))
    inner_r = stamp_r - sc(7, 4)
    draw.ellipse([stamp_cx - inner_r, stamp_cy - inner_r, stamp_cx + inner_r, stamp_cy + inner_r], fill=255, outline=80, width=1)
    pct_txt = f"{percent}%"
    pw = _text_width(draw, pct_txt, f_head)
    draw.text((stamp_cx - pw // 2, stamp_cy - sc(22, 12)), pct_txt, font=f_head, fill=0)
    sub_stamp = f"{done_cnt}/{total_cnt}"
    sw = _text_width(draw, sub_stamp, f_meta)
    draw.text((stamp_cx - sw // 2, stamp_cy + sc(8, 4)), sub_stamp, font=f_meta, fill=70)

    max_hdr_w = stamp_cx - stamp_r - pad - sc(18, 10)
    draw.text((pad, y + sc(6, 3)), _truncate_text(draw, f"{date_str} {weekday_cn}", f_date, max_hdr_w), font=f_date, fill=0)
    draw.text(
        (pad, y + sc(58, 30)),
        _truncate_text(draw, f"{child_name} 的学习手账" + (f" · {pomo_str}" if pomo_str else ""), f_meta, max_hdr_w),
        font=f_meta,
        fill=80,
    )
    y += stamp_r * 2 + sc(22, 12)

    # Sticky note style encouragement box
    parent_title = settings.get("parent_title", "爸爸妈妈的话")
    encouragement = settings.get("encouragement", "")
    q_lines = _wrap_text(draw, encouragement, f_body, cw - sc(48, 24), max_lines=3)
    q_h = sc(54, 30) + len(q_lines) * sc(38, 20) + sc(16, 8)
    # Offset drop-shadow for sticky-note feel
    sh = sc(6, 3)
    draw.rectangle([pad + sh, y + sh, screen_w - pad + sh, y + q_h + sh], fill=180)
    draw.rectangle([pad, y, screen_w - pad, y + q_h], fill=250, outline=20, width=lw)
    draw.text((pad + sc(22, 12), y + sc(14, 8)), f"★ {parent_title}", font=f_head, fill=30)
    qy = y + sc(52, 28)
    for line in q_lines:
        draw.text((pad + sc(24, 12), qy), line, font=f_body, fill=0)
        qy += sc(38, 20)
    y += q_h + sc(30, 16)

    # Section: Ruled Todo Checklist
    draw.text((pad, y), "■ 今日打卡清单", font=f_head, fill=0)
    y += sc(38, 20)
    draw.line([pad, y, screen_w - pad, y], fill=20, width=sc(3, 2))
    y += sc(12, 6)

    courses = state.get("active_timetable", [])
    tt_reserve = sc(240, 130) if courses else sc(120, 68)
    footer_y = screen_h - sc(70, 38)
    todo_bottom = max(y + sc(150, 90), footer_y - tt_reserve)

    todos = state.get("todos", [])
    row_h = sc(58, 32)
    cb_size = sc(26, 15)
    max_rows = max(1, (todo_bottom - y) // row_h)
    if not todos:
        draw.text((pad + sc(8, 4), y + sc(10, 5)), "今天没有固定任务，享受自由阅读时光~", font=f_body, fill=90)
        y += row_h
    else:
        for todo in todos[:max_rows]:
            is_done = bool(todo.get("done"))
            _draw_checkbox(draw, pad + sc(4, 2), y + sc(10, 5), cb_size, is_done, radius=sc(4, 2), stroke_w=lw)
            tx = pad + cb_size + sc(20, 10)
            right_txt = todo.get("time_hint") or todo.get("category") or ""
            rw = _text_width(draw, right_txt, f_meta) if right_txt else 0
            avail = cw - (cb_size + sc(20, 10)) - (rw + sc(16, 8) if right_txt else 0)
            t_txt = _truncate_text(draw, todo.get("title", ""), f_body, max(sc(100, 60), avail))
            draw.text((tx, y + sc(7, 4)), t_txt, font=f_body, fill=125 if is_done else 0)
            if is_done:
                tb = draw.textbbox((tx, y + sc(7, 4)), t_txt, font=f_body)
                sy = (tb[1] + tb[3]) // 2
                draw.line([tx, sy, tb[2], sy], fill=125, width=lw)
            if right_txt:
                draw.text((screen_w - pad - rw, y + sc(11, 6)), right_txt, font=f_meta, fill=95)
            # Notebook ruled baseline
            draw.line([pad, y + row_h - sc(4, 2), screen_w - pad, y + row_h - sc(4, 2)], fill=175, width=1)
            y += row_h

    # Section: Compact Timetable Strip
    y = max(y + sc(22, 12), todo_bottom + sc(14, 8))
    tt_title = state.get("active_timetable_title", "今日课程表")
    draw.text((pad, y), f"◆ {tt_title}", font=f_head, fill=0)
    y += sc(36, 20)
    draw.line([pad, y, screen_w - pad, y], fill=20, width=lw)
    y += sc(14, 8)

    if not courses:
        draw.text((pad + sc(8, 4), y), "今日休息，无学校课程", font=f_body, fill=90)
    else:
        col_w = cw // 2
        c_row_h = sc(40, 22)
        for idx, course in enumerate(courses[:8]):
            col = idx % 2
            row = idx // 2
            cy = y + row * c_row_h
            if cy + c_row_h > footer_y:
                break
            lbl = f"{course.get('period_label', '')} {course.get('subject', '')}"
            if course.get("note"):
                lbl += f" [{course['note']}]"
            draw.text((pad + col * col_w, cy), _truncate_text(draw, lbl, f_meta, col_w - sc(12, 6)), font=f_meta, fill=20)

    sync_time = state.get("server_time", "")
    draw.text((pad, footer_y + sc(12, 6)), f"更新于 {sync_time} · Study Panel 手账模式", font=f_meta, fill=100)
    return img


def _render_focus(state: dict[str, Any], screen_w: int, screen_h: int) -> Image.Image:
    """High-impact Focus poster: big date, giant NEXT task hero banner, compact queue & quote."""
    scale = min(screen_w / SCREEN_W, screen_h / SCREEN_H)

    def sc(val: float, minimum: int = 1) -> int:
        return max(minimum, int(round(val * scale)))

    img = Image.new("L", (screen_w, screen_h), 255)
    draw = ImageDraw.Draw(img)

    f_huge = _load_font(sc(64, 30))
    f_hero = _load_font(sc(46, 22))
    f_head = _load_font(sc(26, 13))
    f_body = _load_font(sc(28, 14))
    f_meta = _load_font(sc(22, 11))

    pad = sc(48, 22)
    cw = screen_w - pad * 2
    lw = sc(2, 1)
    y = sc(44, 22)

    settings = state.get("settings", {})
    child_name = settings.get("child_name", "小宝贝")
    date_str = state.get("date", "")
    weekday_cn = state.get("weekday_cn", "")
    stats = state.get("stats", {})
    done_cnt = stats.get("done", 0)
    total_cnt = stats.get("total", 0)
    percent = stats.get("percent", 0)
    pomo = state.get("pomodoro") or {}
    pomo_cnt = int(pomo.get("today_count") or 0)
    pomo_mins = int(pomo.get("today_minutes") or 0)

    # 1. Bold Poster Header
    short_date = date_str[5:] if len(date_str) == 10 else date_str
    draw.text((pad, y), f"{short_date}  {weekday_cn}", font=f_huge, fill=0)
    y += sc(82, 42)
    draw.text(
        (pad, y),
        _truncate_text(
            draw,
            f"{child_name} · 已完成 {done_cnt}/{total_cnt} ({percent}%) · 今日专注 {pomo_cnt} 番茄 ({pomo_mins}分钟)",
            f_meta,
            cw,
        ),
        font=f_meta,
        fill=70,
    )
    y += sc(44, 24)

    # 2. Hero "NOW / NEXT TASK" Card
    todos = state.get("todos", [])
    undone = [t for t in todos if not t.get("done")]
    next_todo = undone[0] if undone else None

    banner_h = sc(56, 30)
    hero_body_h = sc(210, 115)
    hero_h = banner_h + hero_body_h
    r = sc(20, 10)
    draw.rounded_rectangle([pad, y, screen_w - pad, y + hero_h], radius=r, fill=255, outline=0, width=sc(4, 2))
    draw.rounded_rectangle([pad, y, screen_w - pad, y + banner_h], radius=r, fill=15, outline=15)
    # Square off bottom corners of the top banner
    draw.rectangle([pad, y + banner_h - r, screen_w - pad, y + banner_h], fill=15)

    banner_label = "NOW · 下一步专注任务" if next_todo else "ALL DONE · 今日任务圆满完成"
    draw.text((pad + sc(26, 14), y + sc(13, 7)), banner_label, font=f_head, fill=255)

    if next_todo:
        hero_lines = _wrap_text(draw, next_todo.get("title", ""), f_hero, cw - sc(56, 28), max_lines=2)
        hy = y + banner_h + sc(32, 16)
        for line in hero_lines:
            draw.text((pad + sc(28, 14), hy), line, font=f_hero, fill=0)
            hy += sc(62, 32)
        meta_txt = "  ·  ".join([x for x in (next_todo.get("category"), next_todo.get("time_hint")) if x])
        if meta_txt:
            draw.text((pad + sc(28, 14), y + hero_h - sc(46, 26)), meta_txt, font=f_meta, fill=80)
    else:
        draw.text((pad + sc(28, 14), y + banner_h + sc(52, 28)), "太棒啦！所有任务均已完成", font=f_hero, fill=0)
        draw.text((pad + sc(28, 14), y + hero_h - sc(54, 28)), "安心享受喜欢的课外阅读吧~", font=f_head, fill=80)

    y += hero_h + sc(28, 14)

    # 3. Remaining Queue + Progress Bar
    footer_top = screen_h - sc(250, 140)
    draw.text((pad, y), "其余任务队列", font=f_head, fill=0)
    y += sc(38, 20)
    draw.line([pad, y, screen_w - pad, y], fill=180, width=lw)
    y += sc(14, 8)

    other_todos = [t for t in todos if t is not next_todo]
    row_h = sc(54, 30)
    cb_size = sc(24, 14)
    max_rows = max(1, (footer_top - y - sc(18, 10)) // row_h)
    if not other_todos:
        draw.text((pad, y + sc(8, 4)), "专注做好眼前这一件事就够啦~", font=f_body, fill=95)
    else:
        for todo in other_todos[:max_rows]:
            is_done = bool(todo.get("done"))
            _draw_checkbox(draw, pad, y + sc(9, 5), cb_size, is_done, radius=sc(5, 3), stroke_w=lw)
            tx = pad + cb_size + sc(16, 8)
            t_txt = _truncate_text(draw, todo.get("title", ""), f_body, cw - (cb_size + sc(16, 8)))
            draw.text((tx, y + sc(5, 3)), t_txt, font=f_body, fill=135 if is_done else 15)
            if is_done:
                tb = draw.textbbox((tx, y + sc(5, 3)), t_txt, font=f_body)
                sy = (tb[1] + tb[3]) // 2
                draw.line([tx, sy, tb[2], sy], fill=135, width=lw)
            y += row_h

    # 4. Bottom Strip: Timetable Compact + Parent Quote
    by = footer_top
    courses = state.get("active_timetable", [])
    tt_title = state.get("active_timetable_title", "今日课程")
    subjects = " · ".join(c.get("subject", "") for c in courses) if courses else "休息日，无学校课程"
    draw.rounded_rectangle([pad, by, screen_w - pad, by + sc(74, 42)], radius=sc(12, 6), fill=244, outline=120, width=lw)
    draw.text((pad + sc(20, 10), by + sc(10, 5)), tt_title, font=f_meta, fill=75)
    draw.text((pad + sc(20, 10), by + sc(38, 21)), _truncate_text(draw, subjects, f_head, cw - sc(40, 20)), font=f_head, fill=0)
    by += sc(90, 50)

    encouragement = settings.get("encouragement", "")
    parent_title = settings.get("parent_title", "爸爸妈妈的话")
    q_lines = _wrap_text(draw, f"{parent_title}：{encouragement}", f_meta, cw, max_lines=2)
    for line in q_lines:
        draw.text((pad, by), line, font=f_meta, fill=55)
        by += sc(30, 16)

    sync_time = state.get("server_time", "")
    draw.text((pad, screen_h - sc(48, 26)), f"更新于 {sync_time} · 专注海报模式", font=f_meta, fill=110)
    return img


def render_lockscreen(
    state: dict[str, Any],
    width: int | None = None,
    height: int | None = None,
    theme: str | None = None,
) -> bytes:
    """Render state dictionary into an 8-bit grayscale PNG at the target resolution and theme."""
    screen_w, screen_h = normalize_dimensions(width, height)
    settings = state.get("settings") or {}
    active_theme = normalize_theme(theme or settings.get("lockscreen_theme"))

    if active_theme == "dark":
        img = _render_classic_or_dark(state, screen_w, screen_h, dark=True)
    elif active_theme == "newspaper":
        img = _render_newspaper(state, screen_w, screen_h)
    elif active_theme == "notebook":
        img = _render_notebook(state, screen_w, screen_h)
    elif active_theme == "focus":
        img = _render_focus(state, screen_w, screen_h)
    else:
        img = _render_classic_or_dark(state, screen_w, screen_h, dark=False)

    buf = BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()
