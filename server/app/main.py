"""FastAPI backend for Study Panel."""

from __future__ import annotations

import os
from datetime import datetime
from pathlib import Path
from typing import Any

from fastapi import Depends, FastAPI, Header, HTTPException, Response
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from .db import PlannerDB, state_fingerprint
from .renderer import LOCKSCREEN_THEMES, normalize_dimensions, normalize_theme, render_lockscreen
from .vision import VisionError, parse_timetable_image, parse_timetable_text

STATIC_DIR = Path(__file__).resolve().parent / "static"

# The Kindle plugin must never show a lockscreen that does not match the panel
# page, so every lockscreen byte stream is tagged with the fingerprint of the
# exact state snapshot that produced it. Rendered PNGs are memoized per
# (fingerprint, HH:MM) to keep repeated downloads cheap on small NAS hardware.
LOCKSCREEN_CACHE_MAX_ENTRIES = 12


class SettingsUpdate(BaseModel):
    child_name: str | None = None
    parent_title: str | None = None
    encouragement: str | None = None
    evening_switch_hour: int | None = Field(default=None, ge=0, le=24)
    rest_reminder_minutes: int | None = Field(default=None, ge=0, le=180)
    pomodoro_focus_minutes: int | None = Field(default=None, ge=5, le=120)
    pomodoro_break_minutes: int | None = Field(default=None, ge=1, le=60)
    lockscreen_theme: str | None = None


class TextItemCreate(BaseModel):
    text: str = Field(min_length=1, max_length=300)


class TimetableItem(BaseModel):
    period_order: int = 1
    period_label: str = Field(default="", max_length=24)
    subject: str = Field(min_length=1, max_length=40)
    note: str = Field(default="", max_length=60)


class TimetableReplace(BaseModel):
    items: list[TimetableItem]


class TimetableBulkReplace(BaseModel):
    weekdays: dict[str, list[TimetableItem]]


class VisionConfigUpdate(BaseModel):
    api_base: str | None = None
    api_key: str | None = None
    model: str | None = None
    clear_key: bool = False


class TimetableParseImageRequest(BaseModel):
    image_data_url: str = Field(min_length=10)


class TimetableParseTextRequest(BaseModel):
    text: str = Field(min_length=1)


class TodoCreate(BaseModel):
    title: str = Field(min_length=1, max_length=120)
    category: str = Field(default="学习", max_length=20)
    time_hint: str = Field(default="", max_length=20)
    todo_date: str | None = None
    sort_order: int = 100


class TodoUpdate(BaseModel):
    title: str | None = Field(default=None, min_length=1, max_length=120)
    category: str | None = Field(default=None, max_length=20)
    time_hint: str | None = Field(default=None, max_length=20)
    done: bool | None = None
    sort_order: int | None = None


class TodoToggleRequest(BaseModel):
    done: bool | None = None


class PomodoroCompleteRequest(BaseModel):
    minutes: int = Field(default=25, ge=1, le=180)
    task_title: str = Field(default="", max_length=120)
    session_date: str | None = None


class OfflineToggleOp(BaseModel):
    id: int
    done: bool


class OfflineSyncRequest(BaseModel):
    toggles: list[OfflineToggleOp] = Field(default_factory=list)
    acks: list[int] = Field(default_factory=list)
    pomodoros: list[PomodoroCompleteRequest] = Field(default_factory=list)


class TemplateCreate(BaseModel):
    title: str = Field(min_length=1, max_length=120)
    category: str = Field(default="学习", max_length=20)
    time_hint: str = Field(default="", max_length=20)
    weekdays: str = Field(default="1,2,3,4,5,6,7", max_length=20)
    sort_order: int = 100
    enabled: bool = True
    apply_today: bool = True


class TemplateUpdate(BaseModel):
    title: str | None = Field(default=None, min_length=1, max_length=120)
    category: str | None = Field(default=None, max_length=20)
    time_hint: str | None = Field(default=None, max_length=20)
    weekdays: str | None = Field(default=None, max_length=20)
    sort_order: int | None = None
    enabled: bool | None = None


class ReminderCreate(BaseModel):
    message: str = Field(min_length=1, max_length=300)
    trigger_time: str = Field(default="", max_length=10)
    target_date: str | None = None


class ReminderRuleCreate(BaseModel):
    message: str = Field(min_length=1, max_length=300)
    trigger_time: str = Field(min_length=4, max_length=10)
    weekdays: str = Field(default="1,2,3,4,5,6,7", max_length=20)
    enabled: bool = True


class PinLoginRequest(BaseModel):
    pin: str = ""


def create_app(db_path: str | Path | None = None) -> FastAPI:
    app = FastAPI(title="Study Panel", version="0.2.0")
    db = PlannerDB(db_path=db_path)
    lockscreen_cache: dict[str, bytes] = {}

    def _render_lockscreen_cached(
        state: dict[str, Any],
        width: int | None = None,
        height: int | None = None,
        theme: str | None = None,
    ) -> tuple[str, int, int, str, bytes]:
        fingerprint = state_fingerprint(state)
        w, h = normalize_dimensions(width, height)
        active_theme = normalize_theme(theme or (state.get("settings") or {}).get("lockscreen_theme"))
        cache_key = f"{fingerprint}:{active_theme}:{w}x{h}@{state.get('server_time', '')}"
        cached = lockscreen_cache.get(cache_key)
        if cached is not None:
            return fingerprint, w, h, active_theme, cached
        png_bytes = render_lockscreen(state, width=w, height=h, theme=active_theme)
        if len(lockscreen_cache) >= LOCKSCREEN_CACHE_MAX_ENTRIES:
            lockscreen_cache.clear()
        lockscreen_cache[cache_key] = png_bytes
        return fingerprint, w, h, active_theme, png_bytes

    def _admin_pin() -> str:
        return (os.environ.get("ADMIN_PIN") or "").strip()

    def _device_token() -> str:
        return (os.environ.get("DEVICE_TOKEN") or "").strip()

    def require_admin(x_admin_pin: str = Header(default="")) -> None:
        pin = _admin_pin()
        if pin and x_admin_pin != pin:
            raise HTTPException(status_code=401, detail="家长口令错误或未登录")

    def require_device_or_admin(
        x_device_token: str = Header(default=""),
        x_admin_pin: str = Header(default=""),
        token: str = "",
    ) -> None:
        dev_tok = _device_token()
        if not dev_tok:
            return
        if x_device_token == dev_tok or token == dev_tok:
            return
        pin = _admin_pin()
        if pin and x_admin_pin == pin:
            return
        raise HTTPException(status_code=401, detail="设备令牌校验失败")

    @app.get("/", include_in_schema=False)
    def student_home() -> FileResponse:
        return FileResponse(STATIC_DIR / "student.html")

    @app.get("/admin", include_in_schema=False)
    def admin_panel() -> FileResponse:
        return FileResponse(STATIC_DIR / "admin.html")

    @app.get("/student", include_in_schema=False)
    def student_alias() -> FileResponse:
        return FileResponse(STATIC_DIR / "student.html")

    @app.get("/api/health")
    def health() -> dict[str, Any]:
        return {"ok": True, "auth_required": bool(_admin_pin())}

    @app.post("/api/admin/login")
    def admin_login(body: PinLoginRequest) -> dict[str, Any]:
        pin = _admin_pin()
        if not pin or body.pin == pin:
            return {"ok": True, "auth_required": bool(pin)}
        raise HTTPException(status_code=401, detail="口令不正确")

    @app.get("/api/state", dependencies=[Depends(require_device_or_admin)])
    def get_state(response: Response) -> dict[str, Any]:
        state = db.get_state()
        fingerprint = state_fingerprint(state)
        # A reverse proxy or a browser must never serve a stale snapshot: the
        # Kindle panel would then disagree with the freshly rendered lockscreen.
        response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
        response.headers["Pragma"] = "no-cache"
        response.headers["X-StudyPanel-Fingerprint"] = fingerprint
        return {**state, "fingerprint": fingerprint}

    @app.get("/api/lockscreen/themes")
    def list_lockscreen_themes() -> list[dict[str, str]]:
        return LOCKSCREEN_THEMES

    @app.get("/api/lockscreen.png", dependencies=[Depends(require_device_or_admin)])
    def get_lockscreen(
        v: str = "",
        w: int | None = None,
        h: int | None = None,
        theme: str | None = None,
    ) -> Response:
        # `v` is a client-side cache buster (state fingerprint or timestamp);
        # `w` and `h` allow any Kindle / E-Ink reader to request its native resolution.
        del v
        state = db.get_state()
        fingerprint, width, height, active_theme, png_bytes = _render_lockscreen_cached(
            state, width=w, height=h, theme=theme
        )
        return Response(
            content=png_bytes,
            media_type="image/png",
            headers={
                "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0",
                "Pragma": "no-cache",
                "ETag": f'"{fingerprint}-{active_theme}-{width}x{height}"',
                "X-StudyPanel-Fingerprint": fingerprint,
                "X-StudyPanel-Resolution": f"{width}x{height}",
                "X-StudyPanel-Theme": active_theme,
                "X-StudyPanel-Rendered-At": datetime.now().strftime("%Y-%m-%dT%H:%M:%S"),
            },
        )

    @app.post("/api/todos/{todo_id}/toggle", dependencies=[Depends(require_device_or_admin)])
    def toggle_todo(todo_id: int, body: TodoToggleRequest | None = None) -> dict[str, Any]:
        done = body.done if body is not None else None
        updated = db.toggle_todo(todo_id, done=done)
        if not updated:
            raise HTTPException(status_code=404, detail="任务不存在")
        return {"ok": True, "todo": updated}

    @app.post("/api/reminders/{reminder_id}/ack", dependencies=[Depends(require_device_or_admin)])
    def ack_reminder(reminder_id: int) -> dict[str, Any]:
        if not db.ack_reminder(reminder_id):
            raise HTTPException(status_code=404, detail="提醒不存在")
        return {"ok": True}

    @app.post("/api/pomodoro/complete", dependencies=[Depends(require_device_or_admin)])
    def complete_pomodoro(body: PomodoroCompleteRequest) -> dict[str, Any]:
        session = db.record_pomodoro(
            minutes=body.minutes,
            task_title=body.task_title,
            session_date=body.session_date,
        )
        state = db.get_state()
        return {"ok": True, "session": session, "pomodoro": state["pomodoro"]}

    @app.post("/api/offline/sync", dependencies=[Depends(require_device_or_admin)])
    def sync_offline_ops(body: OfflineSyncRequest, response: Response) -> dict[str, Any]:
        summary = db.apply_offline_ops(
            toggles=[op.model_dump() for op in body.toggles],
            acks=body.acks,
            pomodoros=[p.model_dump() for p in body.pomodoros],
        )
        state = db.get_state()
        fingerprint = state_fingerprint(state)
        response.headers["Cache-Control"] = "no-store, no-cache, must-revalidate, max-age=0"
        response.headers["Pragma"] = "no-cache"
        response.headers["X-StudyPanel-Fingerprint"] = fingerprint
        return {"ok": True, **summary, "state": {**state, "fingerprint": fingerprint}}

    @app.put("/api/settings", dependencies=[Depends(require_admin)])
    def update_settings(body: SettingsUpdate) -> dict[str, Any]:
        return db.update_settings(body.model_dump(exclude_none=True))

    @app.get("/api/encouragements")
    def list_encouragements() -> list[dict[str, Any]]:
        return db.list_encouragements()

    @app.post("/api/encouragements", dependencies=[Depends(require_admin)])
    def add_encouragement(body: TextItemCreate) -> dict[str, Any]:
        return db.add_encouragement(body.text)

    @app.delete("/api/encouragements/{item_id}", dependencies=[Depends(require_admin)])
    def delete_encouragement(item_id: int) -> dict[str, Any]:
        if not db.delete_encouragement(item_id):
            raise HTTPException(status_code=404, detail="鼓励语不存在")
        return {"ok": True}

    @app.get("/api/timetable")
    def list_timetable(weekday: int | None = None) -> list[dict[str, Any]]:
        return db.list_timetable(weekday=weekday)

    @app.put("/api/timetable/{weekday}", dependencies=[Depends(require_admin)])
    def replace_timetable(weekday: int, body: TimetableReplace) -> list[dict[str, Any]]:
        if weekday < 1 or weekday > 7:
            raise HTTPException(status_code=400, detail="weekday 必须在 1..7 之间")
        return db.replace_weekday_timetable(
            weekday, [item.model_dump() for item in body.items]
        )

    @app.put("/api/timetable/bulk/import", dependencies=[Depends(require_admin)])
    def replace_timetable_bulk(body: TimetableBulkReplace) -> list[dict[str, Any]]:
        converted: dict[int, list[dict[str, Any]]] = {}
        for day_key, items in body.weekdays.items():
            if str(day_key).isdigit():
                day_num = int(day_key)
                if 1 <= day_num <= 7:
                    converted[day_num] = [item.model_dump() for item in items]
        if not converted:
            raise HTTPException(status_code=400, detail="至少需要导入一天（1..7）的课表")
        return db.replace_bulk_timetable(converted)

    @app.get("/api/vision/config", dependencies=[Depends(require_admin)])
    def get_vision_config() -> dict[str, Any]:
        cfg = db.get_vision_config()
        cfg.pop("_raw_key", None)
        return cfg

    @app.put("/api/vision/config", dependencies=[Depends(require_admin)])
    def update_vision_config(body: VisionConfigUpdate) -> dict[str, Any]:
        return db.update_vision_config(
            api_base=body.api_base,
            api_key=body.api_key,
            model=body.model,
            clear_key=body.clear_key,
        )

    @app.post("/api/timetable/parse-image", dependencies=[Depends(require_admin)])
    def parse_timetable_from_image(body: TimetableParseImageRequest) -> dict[str, Any]:
        cfg = db.get_vision_config()
        try:
            weekdays = parse_timetable_image(
                image_data_url=body.image_data_url,
                api_base=cfg["api_base"],
                api_key=cfg["_raw_key"],
                model=cfg["model"],
            )
            return {"ok": True, "weekdays": weekdays}
        except VisionError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/timetable/parse-text", dependencies=[Depends(require_admin)])
    def parse_timetable_from_text(body: TimetableParseTextRequest) -> dict[str, Any]:
        try:
            weekdays = parse_timetable_text(body.text)
            return {"ok": True, "weekdays": weekdays}
        except VisionError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/todos", dependencies=[Depends(require_admin)])
    def create_todo(body: TodoCreate) -> dict[str, Any]:
        return db.create_todo(
            title=body.title,
            category=body.category,
            time_hint=body.time_hint,
            todo_date=body.todo_date,
            sort_order=body.sort_order,
        )

    @app.patch("/api/todos/{todo_id}", dependencies=[Depends(require_admin)])
    def update_todo(todo_id: int, body: TodoUpdate) -> dict[str, Any]:
        updated = db.update_todo(todo_id, body.model_dump(exclude_none=True))
        if not updated:
            raise HTTPException(status_code=404, detail="任务不存在")
        return updated

    @app.delete("/api/todos/{todo_id}", dependencies=[Depends(require_admin)])
    def delete_todo(todo_id: int) -> dict[str, Any]:
        if not db.delete_todo(todo_id):
            raise HTTPException(status_code=404, detail="任务不存在")
        return {"ok": True}

    @app.get("/api/templates")
    def list_templates() -> list[dict[str, Any]]:
        return db.list_templates()

    @app.post("/api/templates", dependencies=[Depends(require_admin)])
    def create_template(body: TemplateCreate) -> dict[str, Any]:
        return db.create_template(**body.model_dump())

    @app.patch("/api/templates/{tpl_id}", dependencies=[Depends(require_admin)])
    def update_template(tpl_id: int, body: TemplateUpdate) -> dict[str, Any]:
        updated = db.update_template(tpl_id, body.model_dump(exclude_none=True))
        if not updated:
            raise HTTPException(status_code=404, detail="模板不存在")
        return updated

    @app.delete("/api/templates/{tpl_id}", dependencies=[Depends(require_admin)])
    def delete_template(tpl_id: int) -> dict[str, Any]:
        if not db.delete_template(tpl_id):
            raise HTTPException(status_code=404, detail="模板不存在")
        return {"ok": True}

    @app.post("/api/templates/apply-today", dependencies=[Depends(require_admin)])
    def apply_templates_today() -> dict[str, Any]:
        added = db.apply_templates_today()
        return {"ok": True, "added": added}

    @app.get("/api/reminders")
    def list_reminders(target_date: str | None = None) -> list[dict[str, Any]]:
        return db.list_reminders(target_date=target_date)

    @app.post("/api/reminders", dependencies=[Depends(require_admin)])
    def create_reminder(body: ReminderCreate) -> dict[str, Any]:
        return db.create_reminder(
            message=body.message,
            trigger_time=body.trigger_time,
            target_date=body.target_date,
        )

    @app.delete("/api/reminders/{reminder_id}", dependencies=[Depends(require_admin)])
    def delete_reminder(reminder_id: int) -> dict[str, Any]:
        if not db.delete_reminder(reminder_id):
            raise HTTPException(status_code=404, detail="提醒不存在")
        return {"ok": True}

    @app.get("/api/reminder-rules")
    def list_reminder_rules() -> list[dict[str, Any]]:
        return db.list_reminder_rules()

    @app.post("/api/reminder-rules", dependencies=[Depends(require_admin)])
    def create_reminder_rule(body: ReminderRuleCreate) -> dict[str, Any]:
        return db.create_reminder_rule(**body.model_dump())

    @app.delete("/api/reminder-rules/{rule_id}", dependencies=[Depends(require_admin)])
    def delete_reminder_rule(rule_id: int) -> dict[str, Any]:
        if not db.delete_reminder_rule(rule_id):
            raise HTTPException(status_code=404, detail="定时规则不存在")
        return {"ok": True}

    return app


app = create_app()
