"""SQLite persistence and daily task materialization for Study Panel."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
from contextlib import contextmanager
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

WEEKDAY_CN = {
    1: "星期一",
    2: "星期二",
    3: "星期三",
    4: "星期四",
    5: "星期五",
    6: "星期六",
    7: "星期日",
}

DEFAULT_SETTINGS = {
    "child_name": "小宝贝",
    "parent_title": "爸爸妈妈的话",
    "encouragement": "今天也要开开心心看书、按时完成小目标哦，爸爸妈妈为你加油！",
    "evening_switch_hour": "18",
    "rest_reminder_minutes": "30",
    "pomodoro_focus_minutes": "25",
    "pomodoro_break_minutes": "5",
    "lockscreen_theme": "classic",
}

VALID_LOCKSCREEN_THEMES = ("classic", "newspaper", "notebook", "focus", "dark")

STARTER_ENCOURAGEMENTS = [
    "今天也要开开心心看书、按时完成小目标哦，爸爸妈妈为你加油！",
    "专注做好眼前这一件小事，你比自己想象的更厉害！",
    "完成今天的任务后，就可以安心享受你喜欢的课外书啦~",
    "慢一点没关系，认真把每一件事做完就是最棒的进步！",
]

STARTER_TIMETABLE = [
    (1, 1, "第1节", "语文", ""),
    (1, 2, "第2节", "数学", ""),
    (1, 3, "第3节", "英语", ""),
    (1, 4, "第4节", "体育", "穿运动鞋"),
    (1, 5, "第5节", "音乐", ""),
    (2, 1, "第1节", "数学", ""),
    (2, 2, "第2节", "语文", ""),
    (2, 3, "第3节", "科学", ""),
    (2, 4, "第4节", "美术", "带水彩笔"),
    (2, 5, "第5节", "阅读", ""),
    (3, 1, "第1节", "语文", ""),
    (3, 2, "第2节", "英语", ""),
    (3, 3, "第3节", "数学", ""),
    (3, 4, "第4节", "体育", "穿运动鞋"),
    (3, 5, "第5节", "班会", ""),
    (4, 1, "第1节", "数学", ""),
    (4, 2, "第2节", "语文", ""),
    (4, 3, "第3节", "英语", ""),
    (4, 4, "第4节", "信息", ""),
    (4, 5, "第5节", "音乐", ""),
    (5, 1, "第1节", "语文", ""),
    (5, 2, "第2节", "数学", ""),
    (5, 3, "第3节", "道德与法治", ""),
    (5, 4, "第4节", "美术", "带素描本"),
    (5, 5, "第5节", "体育", "穿运动鞋"),
]

STARTER_TEMPLATES = [
    ("整理书包与明日课本", "习惯", "20:30", "1,2,3,4,7", 10),
    ("课外阅读 30 分钟", "阅读", "19:30", "1,2,3,4,5,6,7", 20),
    ("完成当天作业", "学习", "18:30", "1,2,3,4,5", 30),
]


def parse_weekdays(raw: str) -> list[int]:
    """Parse comma-separated weekday integers (1..7) sorted uniquely."""
    days: set[int] = set()
    for part in (raw or "").split(","):
        part = part.strip()
        if part.isdigit():
            val = int(part)
            if 1 <= val <= 7:
                days.add(val)
    return sorted(days)


def format_weekdays(days: list[int]) -> str:
    """Format validated weekday integers (1..7) as comma-separated string."""
    valid = sorted({int(d) for d in days if 1 <= int(d) <= 7})
    return ",".join(str(d) for d in valid)


def _hhmm_to_minutes(hhmm: str) -> int | None:
    parts = (hhmm or "").strip().split(":")
    if len(parts) != 2 or not (parts[0].isdigit() and parts[1].isdigit()):
        return None
    h, m = int(parts[0]), int(parts[1])
    if 0 <= h <= 23 and 0 <= m <= 59:
        return h * 60 + m
    return None


def state_fingerprint(state: dict[str, Any]) -> str:
    """Stable short hash of everything the student panel/lockscreen renders.

    The Kindle plugin stores this alongside its cached snapshot and compares it
    with the ``X-StudyPanel-Fingerprint`` header of the downloaded PNG, so a
    stale lockscreen (proxy/browser cache, failed download, render race) can be
    detected instead of silently staying out of sync with the panel page.

    ``server_time`` is intentionally excluded: the footer clock changes every
    minute while the panel content stays identical.
    """
    settings = state.get("settings") or {}
    stats = state.get("stats") or {}
    payload = {
        "date": state.get("date"),
        "weekday": state.get("weekday"),
        "tomorrow_weekday": state.get("tomorrow_weekday"),
        "show_tomorrow": bool(state.get("show_tomorrow_timetable")),
        "active_title": state.get("active_timetable_title"),
        "courses": [
            [
                c.get("period_order"),
                c.get("period_label"),
                c.get("subject"),
                c.get("note"),
            ]
            for c in state.get("active_timetable") or []
        ],
        "todos": [
            [
                t.get("id"),
                bool(t.get("done")),
                t.get("title"),
                t.get("category"),
                t.get("time_hint"),
            ]
            for t in state.get("todos") or []
        ],
        "stats": [stats.get("done"), stats.get("total")],
        "pomodoro": [
            (state.get("pomodoro") or {}).get("today_count", 0),
            (state.get("pomodoro") or {}).get("today_minutes", 0),
        ],
        "child_name": settings.get("child_name"),
        "parent_title": settings.get("parent_title"),
        "encouragement": settings.get("encouragement"),
        "lockscreen_theme": settings.get("lockscreen_theme", "classic"),
    }
    raw = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    return hashlib.sha1(raw.encode("utf-8")).hexdigest()[:16]


class PlannerDB:
    """Thread-safe SQLite storage layer for Study Panel."""

    def __init__(self, db_path: str | Path | None = None) -> None:
        raw_path = db_path or os.environ.get("PLANNER_DB") or "./data/planner.db"
        self.db_path = Path(raw_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_db()

    @contextmanager
    def _conn(self):
        conn = sqlite3.connect(self.db_path, timeout=15)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA foreign_keys = ON")
        conn.execute("PRAGMA journal_mode = WAL")
        try:
            yield conn
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            conn.close()

    def _init_db(self) -> None:
        with self._conn() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS settings (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS encouragements (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    text TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS timetable (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    weekday INTEGER NOT NULL CHECK(weekday BETWEEN 1 AND 7),
                    period_order INTEGER NOT NULL,
                    period_label TEXT NOT NULL,
                    subject TEXT NOT NULL,
                    note TEXT NOT NULL DEFAULT ''
                );

                CREATE TABLE IF NOT EXISTS todo_templates (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    title TEXT NOT NULL,
                    category TEXT NOT NULL DEFAULT '学习',
                    time_hint TEXT NOT NULL DEFAULT '',
                    weekdays TEXT NOT NULL DEFAULT '1,2,3,4,5,6,7',
                    sort_order INTEGER NOT NULL DEFAULT 100,
                    enabled INTEGER NOT NULL DEFAULT 1
                );

                CREATE TABLE IF NOT EXISTS template_runs (
                    todo_date TEXT NOT NULL,
                    template_id INTEGER NOT NULL,
                    PRIMARY KEY (todo_date, template_id)
                );

                CREATE TABLE IF NOT EXISTS todos (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    todo_date TEXT NOT NULL,
                    template_id INTEGER,
                    title TEXT NOT NULL,
                    category TEXT NOT NULL DEFAULT '学习',
                    time_hint TEXT NOT NULL DEFAULT '',
                    done INTEGER NOT NULL DEFAULT 0,
                    done_at TEXT,
                    sort_order INTEGER NOT NULL DEFAULT 100,
                    created_at TEXT NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_todos_date ON todos(todo_date);

                CREATE TABLE IF NOT EXISTS reminder_rules (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    message TEXT NOT NULL,
                    trigger_time TEXT NOT NULL,
                    weekdays TEXT NOT NULL DEFAULT '1,2,3,4,5,6,7',
                    enabled INTEGER NOT NULL DEFAULT 1
                );

                CREATE TABLE IF NOT EXISTS rule_runs (
                    run_date TEXT NOT NULL,
                    rule_id INTEGER NOT NULL,
                    PRIMARY KEY (run_date, rule_id)
                );

                CREATE TABLE IF NOT EXISTS reminders (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    target_date TEXT NOT NULL,
                    message TEXT NOT NULL,
                    trigger_time TEXT NOT NULL DEFAULT '',
                    kind TEXT NOT NULL DEFAULT 'once',
                    rule_id INTEGER,
                    acked INTEGER NOT NULL DEFAULT 0,
                    acked_at TEXT,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS pomodoro_sessions (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    session_date TEXT NOT NULL,
                    minutes INTEGER NOT NULL,
                    task_title TEXT NOT NULL DEFAULT '',
                    completed_at TEXT NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_pomodoro_date ON pomodoro_sessions(session_date);
                """
            )

            now_iso = datetime.now().isoformat(timespec="seconds")
            for key, val in DEFAULT_SETTINGS.items():
                conn.execute(
                    "INSERT OR IGNORE INTO settings (key, value) VALUES (?, ?)",
                    (key, val),
                )
            conn.execute(
                "INSERT OR IGNORE INTO settings (key, value) VALUES ('encouragement_updated_at', ?)",
                (now_iso,),
            )

            seeded_row = conn.execute(
                "SELECT value FROM settings WHERE key = 'seeded'"
            ).fetchone()
            if not seeded_row:
                for txt in STARTER_ENCOURAGEMENTS:
                    conn.execute(
                        "INSERT INTO encouragements (text, created_at) VALUES (?, ?)",
                        (txt, now_iso),
                    )
                conn.executemany(
                    "INSERT INTO timetable (weekday, period_order, period_label, subject, note) VALUES (?, ?, ?, ?, ?)",
                    STARTER_TIMETABLE,
                )
                conn.executemany(
                    "INSERT INTO todo_templates (title, category, time_hint, weekdays, sort_order, enabled) VALUES (?, ?, ?, ?, ?, 1)",
                    STARTER_TEMPLATES,
                )
                conn.execute(
                    "INSERT INTO reminder_rules (message, trigger_time, weekdays, enabled) VALUES (?, ?, ?, 1)",
                    ("准备收拾书包、检查明天课本，准备洗漱休息啦~", "20:30", "1,2,3,4,7"),
                )
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES ('seeded', '1')"
                )

    def _materialize_today(self, conn: sqlite3.Connection, now: datetime) -> None:
        today_str = now.strftime("%Y-%m-%d")
        weekday = now.isoweekday()
        now_mins = now.hour * 60 + now.minute
        now_iso = now.isoformat(timespec="seconds")

        # 1. Materialize enabled todo templates matching today's weekday
        templates = conn.execute(
            "SELECT * FROM todo_templates WHERE enabled = 1 ORDER BY sort_order ASC, id ASC"
        ).fetchall()
        for tpl in templates:
            if weekday not in parse_weekdays(tpl["weekdays"]):
                continue
            cur = conn.execute(
                "INSERT OR IGNORE INTO template_runs (todo_date, template_id) VALUES (?, ?)",
                (today_str, tpl["id"]),
            )
            if cur.rowcount > 0:
                conn.execute(
                    """
                    INSERT INTO todos (todo_date, template_id, title, category, time_hint, done, sort_order, created_at)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?)
                    """,
                    (
                        today_str,
                        tpl["id"],
                        tpl["title"],
                        tpl["category"],
                        tpl["time_hint"],
                        tpl["sort_order"],
                        now_iso,
                    ),
                )

        # 2. Fire due daily reminder rules (only within 180-min freshness window)
        rules = conn.execute(
            "SELECT * FROM reminder_rules WHERE enabled = 1 ORDER BY trigger_time ASC, id ASC"
        ).fetchall()
        for rule in rules:
            if weekday not in parse_weekdays(rule["weekdays"]):
                continue
            trig_mins = _hhmm_to_minutes(rule["trigger_time"])
            if trig_mins is None or now_mins < trig_mins:
                continue
            cur = conn.execute(
                "INSERT OR IGNORE INTO rule_runs (run_date, rule_id) VALUES (?, ?)",
                (today_str, rule["id"]),
            )
            if cur.rowcount > 0 and (now_mins - trig_mins) <= 180:
                conn.execute(
                    """
                    INSERT INTO reminders (target_date, message, trigger_time, kind, rule_id, acked, created_at)
                    VALUES (?, ?, ?, 'daily', ?, 0, ?)
                    """,
                    (
                        today_str,
                        rule["message"],
                        rule["trigger_time"],
                        rule["id"],
                        now_iso,
                    ),
                )

    def get_settings(self) -> dict[str, Any]:
        with self._conn() as conn:
            rows = conn.execute("SELECT key, value FROM settings").fetchall()
            raw = {r["key"]: r["value"] for r in rows}
        return {
            "child_name": raw.get("child_name", DEFAULT_SETTINGS["child_name"]),
            "parent_title": raw.get("parent_title", DEFAULT_SETTINGS["parent_title"]),
            "encouragement": raw.get("encouragement", DEFAULT_SETTINGS["encouragement"]),
            "encouragement_updated_at": raw.get("encouragement_updated_at", ""),
            "evening_switch_hour": int(raw.get("evening_switch_hour", "18") or 18),
            "rest_reminder_minutes": int(raw.get("rest_reminder_minutes", "30") or 30),
            "pomodoro_focus_minutes": int(raw.get("pomodoro_focus_minutes", "25") or 25),
            "pomodoro_break_minutes": int(raw.get("pomodoro_break_minutes", "5") or 5),
            "lockscreen_theme": raw.get("lockscreen_theme", "classic")
            if raw.get("lockscreen_theme", "classic") in VALID_LOCKSCREEN_THEMES
            else "classic",
        }

    def get_vision_config(self) -> dict[str, Any]:
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT key, value FROM settings WHERE key IN ('vision_api_base', 'vision_api_key', 'vision_model')"
            ).fetchall()
            raw = {r["key"]: r["value"] for r in rows}

        db_base = (raw.get("vision_api_base") or "").strip()
        db_key = (raw.get("vision_api_key") or "").strip()
        db_model = (raw.get("vision_model") or "").strip()
        env_base = (os.environ.get("VISION_API_BASE") or "").strip()
        env_key = (os.environ.get("VISION_API_KEY") or "").strip()
        env_model = (os.environ.get("VISION_MODEL") or "").strip()

        eff_base = db_base or env_base
        eff_key = db_key or env_key
        eff_model = db_model or env_model
        preview = ""
        if eff_key:
            preview = (eff_key[:4] + "..." + eff_key[-4:]) if len(eff_key) > 10 else "***"
        return {
            "api_base": eff_base,
            "model": eff_model,
            "has_key": bool(eff_key),
            "key_preview": preview,
            "using_env_fallback": bool(not db_base and env_base),
            "_raw_key": eff_key,
        }

    def update_vision_config(
        self,
        api_base: str | None = None,
        api_key: str | None = None,
        model: str | None = None,
        clear_key: bool = False,
    ) -> dict[str, Any]:
        with self._conn() as conn:
            if api_base is not None:
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES ('vision_api_base', ?) "
                    "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (api_base.strip(),),
                )
            if model is not None:
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES ('vision_model', ?) "
                    "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (model.strip(),),
                )
            if clear_key:
                conn.execute("DELETE FROM settings WHERE key = 'vision_api_key'")
            elif api_key is not None and api_key.strip() != "":
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES ('vision_api_key', ?) "
                    "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (api_key.strip(),),
                )
        cfg = self.get_vision_config()
        cfg.pop("_raw_key", None)
        return cfg

    def update_settings(self, updates: dict[str, Any]) -> dict[str, Any]:
        allowed = {
            "child_name",
            "parent_title",
            "encouragement",
            "evening_switch_hour",
            "rest_reminder_minutes",
            "pomodoro_focus_minutes",
            "pomodoro_break_minutes",
            "lockscreen_theme",
        }
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            for key, val in updates.items():
                if key not in allowed or val is None:
                    continue
                if key == "evening_switch_hour":
                    val = str(max(0, min(24, int(val))))
                elif key == "rest_reminder_minutes":
                    val = str(max(0, min(180, int(val))))
                elif key == "pomodoro_focus_minutes":
                    val = str(max(5, min(120, int(val))))
                elif key == "pomodoro_break_minutes":
                    val = str(max(1, min(60, int(val))))
                elif key == "lockscreen_theme":
                    cand = str(val).strip().lower()
                    val = cand if cand in VALID_LOCKSCREEN_THEMES else "classic"
                else:
                    val = str(val).strip()
                conn.execute(
                    "INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                    (key, val),
                )
                if key == "encouragement":
                    conn.execute(
                        "INSERT INTO settings (key, value) VALUES ('encouragement_updated_at', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                        (now_iso,),
                    )
        return self.get_settings()

    def get_state(self, now: datetime | None = None) -> dict[str, Any]:
        now = now or datetime.now()
        today_str = now.strftime("%Y-%m-%d")
        weekday = now.isoweekday()
        tomorrow_dt = now + timedelta(days=1)
        tomorrow_weekday = tomorrow_dt.isoweekday()
        hhmm = now.strftime("%H:%M")

        with self._conn() as conn:
            self._materialize_today(conn, now)

            settings_rows = conn.execute("SELECT key, value FROM settings").fetchall()
            raw_settings = {r["key"]: r["value"] for r in settings_rows}

            today_courses = [
                dict(r)
                for r in conn.execute(
                    "SELECT * FROM timetable WHERE weekday = ? ORDER BY period_order ASC, id ASC",
                    (weekday,),
                ).fetchall()
            ]
            tomorrow_courses = [
                dict(r)
                for r in conn.execute(
                    "SELECT * FROM timetable WHERE weekday = ? ORDER BY period_order ASC, id ASC",
                    (tomorrow_weekday,),
                ).fetchall()
            ]
            todos = [
                {
                    **dict(r),
                    "done": bool(r["done"]),
                }
                for r in conn.execute(
                    "SELECT * FROM todos WHERE todo_date = ? ORDER BY sort_order ASC, id ASC",
                    (today_str,),
                ).fetchall()
            ]
            pending_reminders = [
                dict(r)
                for r in conn.execute(
                    """
                    SELECT * FROM reminders
                    WHERE target_date = ? AND acked = 0
                      AND (trigger_time = '' OR trigger_time <= ?)
                    ORDER BY id ASC
                    """,
                    (today_str, hhmm),
                ).fetchall()
            ]
            pomo_row = conn.execute(
                """
                SELECT COUNT(*) AS cnt, COALESCE(SUM(minutes), 0) AS total_mins
                FROM pomodoro_sessions
                WHERE session_date = ?
                """,
                (today_str,),
            ).fetchone()

        evening_switch_hour = int(raw_settings.get("evening_switch_hour", "18") or 18)
        rest_reminder_minutes = int(raw_settings.get("rest_reminder_minutes", "30") or 30)
        pomodoro_focus_minutes = int(raw_settings.get("pomodoro_focus_minutes", "25") or 25)
        pomodoro_break_minutes = int(raw_settings.get("pomodoro_break_minutes", "5") or 5)
        raw_theme = raw_settings.get("lockscreen_theme", "classic")
        lockscreen_theme = raw_theme if raw_theme in VALID_LOCKSCREEN_THEMES else "classic"
        show_tomorrow = now.hour >= evening_switch_hour and len(tomorrow_courses) > 0

        total = len(todos)
        done_count = sum(1 for t in todos if t["done"])
        percent = int(round((done_count / total) * 100)) if total > 0 else 0

        return {
            "date": today_str,
            "weekday": weekday,
            "weekday_cn": WEEKDAY_CN[weekday],
            "tomorrow_weekday": tomorrow_weekday,
            "tomorrow_weekday_cn": WEEKDAY_CN[tomorrow_weekday],
            "server_time": hhmm,
            "settings": {
                "child_name": raw_settings.get("child_name", DEFAULT_SETTINGS["child_name"]),
                "parent_title": raw_settings.get("parent_title", DEFAULT_SETTINGS["parent_title"]),
                "encouragement": raw_settings.get("encouragement", DEFAULT_SETTINGS["encouragement"]),
                "encouragement_updated_at": raw_settings.get("encouragement_updated_at", ""),
                "evening_switch_hour": evening_switch_hour,
                "rest_reminder_minutes": rest_reminder_minutes,
                "pomodoro_focus_minutes": pomodoro_focus_minutes,
                "pomodoro_break_minutes": pomodoro_break_minutes,
                "lockscreen_theme": lockscreen_theme,
            },
            "today_timetable": today_courses,
            "tomorrow_timetable": tomorrow_courses,
            "show_tomorrow_timetable": show_tomorrow,
            "active_timetable_title": (
                f"明日课程预览 ({WEEKDAY_CN[tomorrow_weekday]})"
                if show_tomorrow
                else f"今日课程表 ({WEEKDAY_CN[weekday]})"
            ),
            "active_timetable": tomorrow_courses if show_tomorrow else today_courses,
            "todos": todos,
            "stats": {
                "total": total,
                "done": done_count,
                "percent": percent,
            },
            "pomodoro": {
                "today_count": int(pomo_row["cnt"] or 0),
                "today_minutes": int(pomo_row["total_mins"] or 0),
            },
            "pending_reminders": pending_reminders,
        }

    # --- Encouragements ---
    def list_encouragements(self) -> list[dict[str, Any]]:
        with self._conn() as conn:
            rows = conn.execute("SELECT * FROM encouragements ORDER BY id DESC").fetchall()
            return [dict(r) for r in rows]

    def add_encouragement(self, text: str) -> dict[str, Any]:
        clean = text.strip()
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            cur = conn.execute(
                "INSERT INTO encouragements (text, created_at) VALUES (?, ?)",
                (clean, now_iso),
            )
            row = conn.execute("SELECT * FROM encouragements WHERE id = ?", (cur.lastrowid,)).fetchone()
            return dict(row)

    def delete_encouragement(self, item_id: int) -> bool:
        with self._conn() as conn:
            cur = conn.execute("DELETE FROM encouragements WHERE id = ?", (item_id,))
            return cur.rowcount > 0

    # --- Timetable ---
    def list_timetable(self, weekday: int | None = None) -> list[dict[str, Any]]:
        with self._conn() as conn:
            if weekday is not None:
                rows = conn.execute(
                    "SELECT * FROM timetable WHERE weekday = ? ORDER BY period_order ASC, id ASC",
                    (weekday,),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM timetable ORDER BY weekday ASC, period_order ASC, id ASC"
                ).fetchall()
            return [dict(r) for r in rows]

    @staticmethod
    def _replace_weekday_rows(
        conn: sqlite3.Connection,
        weekday: int,
        items: list[dict[str, Any]],
    ) -> None:
        conn.execute("DELETE FROM timetable WHERE weekday = ?", (weekday,))
        for idx, item in enumerate(items, start=1):
            subject = str(item.get("subject", "")).strip()
            if not subject:
                continue
            period_label = str(item.get("period_label") or f"第{idx}节").strip()
            note = str(item.get("note") or "").strip()
            order = int(item.get("period_order") or idx)
            conn.execute(
                "INSERT INTO timetable (weekday, period_order, period_label, subject, note) VALUES (?, ?, ?, ?, ?)",
                (weekday, order, period_label, subject, note),
            )

    def replace_weekday_timetable(self, weekday: int, items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        with self._conn() as conn:
            self._replace_weekday_rows(conn, weekday, items)
            rows = conn.execute(
                "SELECT * FROM timetable WHERE weekday = ? ORDER BY period_order ASC, id ASC",
                (weekday,),
            ).fetchall()
            return [dict(r) for r in rows]

    def replace_bulk_timetable(self, weekdays_map: dict[int, list[dict[str, Any]]]) -> list[dict[str, Any]]:
        with self._conn() as conn:
            for day, items in weekdays_map.items():
                if 1 <= day <= 7:
                    self._replace_weekday_rows(conn, day, items)
            rows = conn.execute(
                "SELECT * FROM timetable ORDER BY weekday ASC, period_order ASC, id ASC"
            ).fetchall()
            return [dict(r) for r in rows]

    # --- Todos ---
    def create_todo(
        self,
        title: str,
        category: str = "学习",
        time_hint: str = "",
        todo_date: str | None = None,
        sort_order: int = 100,
    ) -> dict[str, Any]:
        target_date = todo_date or datetime.now().strftime("%Y-%m-%d")
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            cur = conn.execute(
                """
                INSERT INTO todos (todo_date, template_id, title, category, time_hint, done, sort_order, created_at)
                VALUES (?, NULL, ?, ?, ?, 0, ?, ?)
                """,
                (target_date, title.strip(), category.strip() or "学习", time_hint.strip(), sort_order, now_iso),
            )
            row = conn.execute("SELECT * FROM todos WHERE id = ?", (cur.lastrowid,)).fetchone()
            return {**dict(row), "done": bool(row["done"])}

    def update_todo(self, todo_id: int, updates: dict[str, Any]) -> dict[str, Any] | None:
        fields = []
        values: list[Any] = []
        for key in ("title", "category", "time_hint", "sort_order"):
            if key in updates and updates[key] is not None:
                fields.append(f"{key} = ?")
                val = updates[key].strip() if isinstance(updates[key], str) else updates[key]
                values.append(val)
        if "done" in updates and updates["done"] is not None:
            done_int = 1 if updates["done"] else 0
            fields.append("done = ?")
            values.append(done_int)
            fields.append("done_at = ?")
            values.append(datetime.now().isoformat(timespec="seconds") if done_int else None)

        if not fields:
            return self.get_todo(todo_id)

        values.append(todo_id)
        with self._conn() as conn:
            cur = conn.execute(
                f"UPDATE todos SET {', '.join(fields)} WHERE id = ?",
                values,
            )
            if cur.rowcount == 0:
                return None
            row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
            return {**dict(row), "done": bool(row["done"])}

    def get_todo(self, todo_id: int) -> dict[str, Any] | None:
        with self._conn() as conn:
            row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
            return {**dict(row), "done": bool(row["done"])} if row else None

    def toggle_todo(self, todo_id: int, done: bool | None = None) -> dict[str, Any] | None:
        with self._conn() as conn:
            row = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
            if not row:
                return None
            new_done = (1 if done else 0) if done is not None else (0 if row["done"] else 1)
            done_at = datetime.now().isoformat(timespec="seconds") if new_done else None
            conn.execute(
                "UPDATE todos SET done = ?, done_at = ? WHERE id = ?",
                (new_done, done_at, todo_id),
            )
            updated = conn.execute("SELECT * FROM todos WHERE id = ?", (todo_id,)).fetchone()
            return {**dict(updated), "done": bool(updated["done"])}

    def delete_todo(self, todo_id: int) -> bool:
        with self._conn() as conn:
            cur = conn.execute("DELETE FROM todos WHERE id = ?", (todo_id,))
            return cur.rowcount > 0

    # --- Todo Templates ---
    def list_templates(self) -> list[dict[str, Any]]:
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT * FROM todo_templates ORDER BY sort_order ASC, id ASC"
            ).fetchall()
            return [{**dict(r), "enabled": bool(r["enabled"])} for r in rows]

    def create_template(
        self,
        title: str,
        category: str = "学习",
        time_hint: str = "",
        weekdays: str = "1,2,3,4,5,6,7",
        sort_order: int = 100,
        enabled: bool = True,
        apply_today: bool = True,
    ) -> dict[str, Any]:
        clean_days = format_weekdays(parse_weekdays(weekdays)) or "1,2,3,4,5,6,7"
        with self._conn() as conn:
            cur = conn.execute(
                """
                INSERT INTO todo_templates (title, category, time_hint, weekdays, sort_order, enabled)
                VALUES (?, ?, ?, ?, ?, ?)
                """,
                (title.strip(), category.strip() or "学习", time_hint.strip(), clean_days, sort_order, 1 if enabled else 0),
            )
            tpl_id = cur.lastrowid
            if apply_today and enabled:
                self._materialize_today(conn, datetime.now())
            row = conn.execute("SELECT * FROM todo_templates WHERE id = ?", (tpl_id,)).fetchone()
            return {**dict(row), "enabled": bool(row["enabled"])}

    def update_template(self, tpl_id: int, updates: dict[str, Any]) -> dict[str, Any] | None:
        fields = []
        values: list[Any] = []
        for key in ("title", "category", "time_hint", "sort_order"):
            if key in updates and updates[key] is not None:
                fields.append(f"{key} = ?")
                val = updates[key].strip() if isinstance(updates[key], str) else updates[key]
                values.append(val)
        if "weekdays" in updates and updates["weekdays"] is not None:
            fields.append("weekdays = ?")
            values.append(format_weekdays(parse_weekdays(updates["weekdays"])) or "1,2,3,4,5,6,7")
        if "enabled" in updates and updates["enabled"] is not None:
            fields.append("enabled = ?")
            values.append(1 if updates["enabled"] else 0)
        if not fields:
            with self._conn() as conn:
                row = conn.execute("SELECT * FROM todo_templates WHERE id = ?", (tpl_id,)).fetchone()
                return {**dict(row), "enabled": bool(row["enabled"])} if row else None

        values.append(tpl_id)
        with self._conn() as conn:
            cur = conn.execute(f"UPDATE todo_templates SET {', '.join(fields)} WHERE id = ?", values)
            if cur.rowcount == 0:
                return None
            row = conn.execute("SELECT * FROM todo_templates WHERE id = ?", (tpl_id,)).fetchone()
            return {**dict(row), "enabled": bool(row["enabled"])}

    def delete_template(self, tpl_id: int) -> bool:
        with self._conn() as conn:
            cur = conn.execute("DELETE FROM todo_templates WHERE id = ?", (tpl_id,))
            return cur.rowcount > 0

    def apply_templates_today(self) -> int:
        now = datetime.now()
        today_str = now.strftime("%Y-%m-%d")
        with self._conn() as conn:
            before = conn.execute(
                "SELECT COUNT(*) FROM todos WHERE todo_date = ?", (today_str,)
            ).fetchone()[0]
            self._materialize_today(conn, now)
            after = conn.execute(
                "SELECT COUNT(*) FROM todos WHERE todo_date = ?", (today_str,)
            ).fetchone()[0]
            return after - before

    # --- Reminders & Rules ---
    def list_reminders(self, target_date: str | None = None) -> list[dict[str, Any]]:
        target_date = target_date or datetime.now().strftime("%Y-%m-%d")
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT * FROM reminders WHERE target_date = ? ORDER BY id DESC",
                (target_date,),
            ).fetchall()
            return [{**dict(r), "acked": bool(r["acked"])} for r in rows]

    def create_reminder(
        self,
        message: str,
        trigger_time: str = "",
        target_date: str | None = None,
    ) -> dict[str, Any]:
        target_date = target_date or datetime.now().strftime("%Y-%m-%d")
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            cur = conn.execute(
                """
                INSERT INTO reminders (target_date, message, trigger_time, kind, rule_id, acked, created_at)
                VALUES (?, ?, ?, 'once', NULL, 0, ?)
                """,
                (target_date, message.strip(), trigger_time.strip(), now_iso),
            )
            row = conn.execute("SELECT * FROM reminders WHERE id = ?", (cur.lastrowid,)).fetchone()
            return {**dict(row), "acked": bool(row["acked"])}

    def ack_reminder(self, reminder_id: int) -> bool:
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            cur = conn.execute(
                "UPDATE reminders SET acked = 1, acked_at = ? WHERE id = ?",
                (now_iso, reminder_id),
            )
            return cur.rowcount > 0

    def delete_reminder(self, reminder_id: int) -> bool:
        with self._conn() as conn:
            cur = conn.execute("DELETE FROM reminders WHERE id = ?", (reminder_id,))
            return cur.rowcount > 0

    def list_reminder_rules(self) -> list[dict[str, Any]]:
        with self._conn() as conn:
            rows = conn.execute(
                "SELECT * FROM reminder_rules ORDER BY trigger_time ASC, id ASC"
            ).fetchall()
            return [{**dict(r), "enabled": bool(r["enabled"])} for r in rows]

    def create_reminder_rule(
        self,
        message: str,
        trigger_time: str,
        weekdays: str = "1,2,3,4,5,6,7",
        enabled: bool = True,
    ) -> dict[str, Any]:
        clean_days = format_weekdays(parse_weekdays(weekdays)) or "1,2,3,4,5,6,7"
        with self._conn() as conn:
            cur = conn.execute(
                "INSERT INTO reminder_rules (message, trigger_time, weekdays, enabled) VALUES (?, ?, ?, ?)",
                (message.strip(), trigger_time.strip(), clean_days, 1 if enabled else 0),
            )
            row = conn.execute("SELECT * FROM reminder_rules WHERE id = ?", (cur.lastrowid,)).fetchone()
            return {**dict(row), "enabled": bool(row["enabled"])}

    def delete_reminder_rule(self, rule_id: int) -> bool:
        with self._conn() as conn:
            cur = conn.execute("DELETE FROM reminder_rules WHERE id = ?", (rule_id,))
            return cur.rowcount > 0

    # --- Pomodoro & Offline Batch Sync ---
    def record_pomodoro(
        self,
        minutes: int,
        task_title: str = "",
        session_date: str | None = None,
    ) -> dict[str, Any]:
        clean_mins = max(1, min(180, int(minutes)))
        clean_date = (session_date or "").strip() or datetime.now().strftime("%Y-%m-%d")
        now_iso = datetime.now().isoformat(timespec="seconds")
        with self._conn() as conn:
            cur = conn.execute(
                """
                INSERT INTO pomodoro_sessions (session_date, minutes, task_title, completed_at)
                VALUES (?, ?, ?, ?)
                """,
                (clean_date, clean_mins, (task_title or "").strip()[:120], now_iso),
            )
            row = conn.execute(
                "SELECT * FROM pomodoro_sessions WHERE id = ?", (cur.lastrowid,)
            ).fetchone()
            return dict(row)

    def apply_offline_ops(
        self,
        toggles: list[dict[str, Any]] | None = None,
        acks: list[int] | None = None,
        pomodoros: list[dict[str, Any]] | None = None,
    ) -> dict[str, int]:
        applied_toggles = 0
        dropped_toggles = 0
        applied_acks = 0
        dropped_acks = 0
        applied_pomodoros = 0
        now_iso = datetime.now().isoformat(timespec="seconds")
        today_str = datetime.now().strftime("%Y-%m-%d")

        with self._conn() as conn:
            for op in toggles or []:
                todo_id = op.get("id")
                done = op.get("done")
                if todo_id is None or done is None:
                    dropped_toggles += 1
                    continue
                new_done = 1 if bool(done) else 0
                done_at = now_iso if new_done else None
                cur = conn.execute(
                    "UPDATE todos SET done = ?, done_at = ? WHERE id = ?",
                    (new_done, done_at, int(todo_id)),
                )
                if cur.rowcount > 0:
                    applied_toggles += 1
                else:
                    dropped_toggles += 1

            for rem_id in acks or []:
                cur = conn.execute(
                    "UPDATE reminders SET acked = 1, acked_at = ? WHERE id = ?",
                    (now_iso, int(rem_id)),
                )
                if cur.rowcount > 0:
                    applied_acks += 1
                else:
                    dropped_acks += 1

            for pomo in pomodoros or []:
                mins = max(1, min(180, int(pomo.get("minutes") or 25)))
                title = str(pomo.get("task_title") or "").strip()[:120]
                sdate = str(pomo.get("session_date") or "").strip() or today_str
                conn.execute(
                    """
                    INSERT INTO pomodoro_sessions (session_date, minutes, task_title, completed_at)
                    VALUES (?, ?, ?, ?)
                    """,
                    (sdate, mins, title, now_iso),
                )
                applied_pomodoros += 1

        return {
            "applied_toggles": applied_toggles,
            "dropped_toggles": dropped_toggles,
            "applied_acks": applied_acks,
            "dropped_acks": dropped_acks,
            "applied_pomodoros": applied_pomodoros,
        }
