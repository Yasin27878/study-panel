"""Automated tests for Kindle Planner backend and 1072x1448 e-ink renderer."""

from __future__ import annotations

from datetime import datetime
from io import BytesIO
from pathlib import Path

from fastapi.testclient import TestClient
from PIL import Image

from app.db import PlannerDB
from app.main import create_app
from app.renderer import SCREEN_H, SCREEN_W, render_lockscreen


def test_db_materialization_and_evening_switch(tmp_path: Path) -> None:
    db = PlannerDB(tmp_path / "test.db")
    morning = datetime(2026, 11, 27, 9, 0)  # Friday 09:00
    state_am = db.get_state(now=morning)

    assert state_am["date"] == "2026-11-27"
    assert state_am["weekday"] == 5
    assert state_am["weekday_cn"] == "星期五"
    assert state_am["show_tomorrow_timetable"] is False
    assert len(state_am["todos"]) == 2  # Friday templates: reading + homework
    assert state_am["stats"] == {"total": 2, "done": 0, "percent": 0}

    # Evening after 18:00 switches preview to Saturday (which has no classes by default -> stays today)
    # Add a Saturday class and verify evening switch works!
    db.replace_weekday_timetable(6, [{"period_order": 1, "period_label": "上午", "subject": "围棋", "note": "带棋盒"}])
    evening = datetime(2026, 11, 27, 19, 0)
    state_pm = db.get_state(now=evening)
    assert state_pm["show_tomorrow_timetable"] is True
    assert state_pm["active_timetable"][0]["subject"] == "围棋"
    # Materialization is idempotent on same day
    assert len(state_pm["todos"]) == 2


def test_api_crud_toggle_and_lockscreen_png(tmp_path: Path) -> None:
    app = create_app(db_path=tmp_path / "api.db")
    client = TestClient(app)

    res = client.get("/api/health")
    assert res.status_code == 200
    assert res.json()["ok"] is True

    # Update encouragement & add a custom todo
    r_set = client.put("/api/settings", json={"encouragement": "写完口算就可以看哈利波特啦！"})
    assert r_set.status_code == 200

    r_todo = client.post("/api/todos", json={"title": "口算练习 2 页", "category": "学习", "time_hint": "19:00"})
    assert r_todo.status_code == 200
    todo_id = r_todo.json()["id"]

    # Idempotent toggle from Kindle
    r_tog = client.post(f"/api/todos/{todo_id}/toggle", json={"done": True})
    assert r_tog.status_code == 200
    assert r_tog.json()["todo"]["done"] is True

    # Create & acknowledge a reminder
    r_rem = client.post("/api/reminders", json={"message": "记得喝水休息眼睛！"})
    assert r_rem.status_code == 200
    rem_id = r_rem.json()["id"]

    state = client.get("/api/state").json()
    assert any(r["id"] == rem_id for r in state["pending_reminders"])

    r_ack = client.post(f"/api/reminders/{rem_id}/ack")
    assert r_ack.status_code == 200
    state_after = client.get("/api/state").json()
    assert not any(r["id"] == rem_id for r in state_after["pending_reminders"])

    # Render PNG and validate exact PW3 dimensions and grayscale mode
    png_res = client.get("/api/lockscreen.png")
    assert png_res.status_code == 200
    assert png_res.headers["content-type"] == "image/png"
    img = Image.open(BytesIO(png_res.content))
    assert img.size == (SCREEN_W, SCREEN_H)
    assert img.mode == "L"


def test_admin_pin_and_device_token(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.setenv("ADMIN_PIN", "1234")
    monkeypatch.setenv("DEVICE_TOKEN", "kindle-secret")
    app = create_app(db_path=tmp_path / "auth.db")
    client = TestClient(app)

    assert client.put("/api/settings", json={"child_name": "果果"}).status_code == 401
    assert client.put("/api/settings", headers={"X-Admin-Pin": "1234"}, json={"child_name": "果果"}).status_code == 200

    assert client.get("/api/state").status_code == 401
    assert client.get("/api/state", headers={"X-Device-Token": "kindle-secret"}).status_code == 200
    assert client.get("/api/lockscreen.png?token=kindle-secret").status_code == 200
