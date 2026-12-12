"""Automated tests for Study Panel backend, vision parser, and 1072x1448 e-ink renderer."""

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


def test_state_and_lockscreen_share_fingerprint(tmp_path: Path) -> None:
    """The lockscreen PNG must always belong to the exact snapshot /api/state served."""
    app = create_app(db_path=tmp_path / "fp.db")
    client = TestClient(app)

    r_todo = client.post("/api/todos", json={"title": "朗读课文 10 分钟", "category": "阅读", "time_hint": "20:00"})
    assert r_todo.status_code == 200

    state_res = client.get("/api/state")
    assert state_res.status_code == 200
    assert "no-store" in state_res.headers["cache-control"]
    fingerprint = state_res.json()["fingerprint"]
    assert fingerprint
    assert state_res.headers["x-studypanel-fingerprint"] == fingerprint

    png_first = client.get("/api/lockscreen.png")
    assert png_first.status_code == 200
    assert png_first.headers["x-studypanel-fingerprint"] == fingerprint
    assert "no-store" in png_first.headers["cache-control"]

    # A cache buster (as sent by the Kindle plugin) may not change the content:
    # the render is memoized per (fingerprint, HH:MM). Skip the byte comparison
    # when the clock rolled into a new minute between the two calls.
    same_minute = client.get(f"/api/lockscreen.png?v={fingerprint}")
    assert same_minute.headers["x-studypanel-fingerprint"] == fingerprint
    if client.get("/api/state").json()["server_time"] == state_res.json()["server_time"]:
        assert same_minute.content == png_first.content

    # A real change must move both the fingerprint and the rendered image.
    todo_id = r_todo.json()["id"]
    assert client.post(f"/api/todos/{todo_id}/toggle", json={"done": True}).status_code == 200
    state_after = client.get("/api/state").json()
    assert state_after["fingerprint"] != fingerprint
    png_after = client.get("/api/lockscreen.png")
    assert png_after.headers["x-studypanel-fingerprint"] == state_after["fingerprint"]
    assert png_after.content != png_first.content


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


def test_lockscreen_multi_kindle_resolutions(tmp_path: Path) -> None:
    """Common Kindle screen resolutions render crisply at exact requested size."""
    app = create_app(db_path=tmp_path / "res.db")
    client = TestClient(app)
    client.post("/api/todos", json={"title": "完成数学练习册", "category": "作业", "time_hint": "19:30"})

    for w, h in [
        (600, 800),     # Kindle Basic 7/8/10
        (758, 1024),    # Kindle PW1/PW2
        (1072, 1448),   # Kindle PW3/PW4/Voyage/11
        (1236, 1648),   # Kindle PW5/SE
        (1264, 1680),   # Kindle Oasis 2/3 / PW6
        (1860, 2480),   # Kindle Scribe
    ]:
        res = client.get(f"/api/lockscreen.png?w={w}&h={h}")
        assert res.status_code == 200
        assert res.headers["x-studypanel-resolution"] == f"{w}x{h}"
        img = Image.open(BytesIO(res.content))
        assert img.size == (w, h)
        assert img.mode == "L"

    # Out-of-range values are safely clamped instead of failing or OOMing.
    clamped = client.get("/api/lockscreen.png?w=100&h=99999")
    assert clamped.status_code == 200
    assert Image.open(BytesIO(clamped.content)).size == (480, 3200)


def test_timetable_text_parse_and_bulk_import(tmp_path: Path, monkeypatch) -> None:
    app = create_app(db_path=tmp_path / "tt.db")
    client = TestClient(app)

    sample_table = "\n".join([
        "节次\t周一\t周二\t周三",
        "第1节\t语文\t数学\t英语",
        "第2节\t体育(穿运动鞋)\t美术(带水彩笔)\t科学",
    ])
    res = client.post("/api/timetable/parse-text", json={"text": sample_table})
    assert res.status_code == 200
    wk = res.json()["weekdays"]
    assert wk["1"][0]["subject"] == "语文"
    assert wk["1"][1]["subject"] == "体育"
    assert wk["1"][1]["note"] == "穿运动鞋"
    assert wk["2"][1]["note"] == "带水彩笔"

    # Bulk import into DB
    imp = client.put("/api/timetable/bulk/import", json={"weekdays": wk})
    assert imp.status_code == 200
    mon = client.get("/api/timetable?weekday=1").json()
    assert len(mon) == 2 and mon[1]["note"] == "穿运动鞋"

    # Vision config save & mocked parse-image call
    cfg_put = client.put("/api/vision/config", json={
        "api_base": "https://example.com/v1",
        "api_key": "sk-test-1234567890",
        "model": "qwen-vl-max",
    })
    assert cfg_put.status_code == 200
    assert cfg_put.json()["has_key"] is True
    assert "sk-t" in cfg_put.json()["key_preview"]

    import app.main as app_main

    def fake_parse_image(image_data_url: str, api_base: str, api_key: str, model: str):
        assert api_base == "https://example.com/v1"
        assert api_key == "sk-test-1234567890"
        assert model == "qwen-vl-max"
        return {"1": [{"period_order": 1, "period_label": "第1节", "subject": "阅读", "note": ""}]}

    monkeypatch.setattr(app_main, "parse_timetable_image", fake_parse_image)
    img_res = client.post("/api/timetable/parse-image", json={"image_data_url": "data:image/jpeg;base64,/9j/4AAQ"})
    assert img_res.status_code == 200
    assert img_res.json()["weekdays"]["1"][0]["subject"] == "阅读"

    # Root `/` serves student E-Ink view (without /admin link), `/admin` serves parent panel
    root_res = client.get("/")
    assert root_res.status_code == 200
    assert "text/html" in root_res.headers["content-type"]
    assert "学生看板" in root_res.text
    assert "/admin" not in root_res.text

    adm_res = client.get("/admin")
    assert adm_res.status_code == 200
    assert "家长管理面板" in adm_res.text

    stu_res = client.get("/student")
    assert stu_res.status_code == 200
    assert "学生看板" in stu_res.text


def test_offline_batch_sync_and_pomodoro(tmp_path: Path, monkeypatch) -> None:
    monkeypatch.setenv("DEVICE_TOKEN", "dev-tok")
    app = create_app(db_path=tmp_path / "offline_pomo.db")
    client = TestClient(app)
    dev_hdr = {"X-Device-Token": "dev-tok"}

    # Update Pomodoro durations in settings
    r_set = client.put(
        "/api/settings",
        json={"pomodoro_focus_minutes": 30, "pomodoro_break_minutes": 8},
    )
    assert r_set.status_code == 200
    assert r_set.json()["pomodoro_focus_minutes"] == 30
    assert r_set.json()["pomodoro_break_minutes"] == 8

    # Create a todo and a reminder
    todo_id = client.post("/api/todos", json={"title": "背诵古诗", "category": "学习"}).json()["id"]
    rem_id = client.post("/api/reminders", json={"message": "休息一下眼睛"}).json()["id"]

    # Unauthorized device calls must be rejected
    assert client.post("/api/pomodoro/complete", json={"minutes": 30}).status_code == 401
    assert client.post("/api/offline/sync", json={}).status_code == 401

    # Direct pomodoro completion
    r_pomo = client.post(
        "/api/pomodoro/complete",
        headers=dev_hdr,
        json={"minutes": 30, "task_title": "背诵古诗"},
    )
    assert r_pomo.status_code == 200
    assert r_pomo.json()["pomodoro"] == {"today_count": 1, "today_minutes": 30}

    # Batch offline sync: 1 valid toggle + 1 missing todo, 1 valid ack + 1 missing ack, 1 offline pomodoro
    r_sync = client.post(
        "/api/offline/sync",
        headers=dev_hdr,
        json={
            "toggles": [
                {"id": todo_id, "done": True},
                {"id": 999999, "done": True},
            ],
            "acks": [rem_id, 888888],
            "pomodoros": [{"minutes": 25, "task_title": "数学口算"}],
        },
    )
    assert r_sync.status_code == 200
    body = r_sync.json()
    assert body["ok"] is True
    assert body["applied_toggles"] == 1
    assert body["dropped_toggles"] == 1
    assert body["applied_acks"] == 1
    assert body["dropped_acks"] == 1
    assert body["applied_pomodoros"] == 1
    assert "no-store" in r_sync.headers["cache-control"]
    assert r_sync.headers["x-studypanel-fingerprint"] == body["state"]["fingerprint"]

    state = body["state"]
    assert state["settings"]["pomodoro_focus_minutes"] == 30
    assert state["settings"]["pomodoro_break_minutes"] == 8
    assert state["pomodoro"] == {"today_count": 2, "today_minutes": 55}
    assert any(t["id"] == todo_id and t["done"] is True for t in state["todos"])
    assert not any(r["id"] == rem_id for r in state["pending_reminders"])


def test_student_html_stays_es5_and_has_no_admin_link() -> None:
    html = (Path(__file__).resolve().parent.parent / "app" / "static" / "student.html").read_text(encoding="utf-8")
    assert "/admin" not in html
    script = html.split("<script>", 1)[1].split("</script>", 1)[0]
    for forbidden in ("const ", "let ", "=>", "`", "fetch(", "Promise"):
        assert forbidden not in script, f"ES6+ token {forbidden!r} found in student.html"


def test_lockscreen_themes_and_fingerprint(tmp_path: Path) -> None:
    app = create_app(db_path=tmp_path / "themes.db")
    client = TestClient(app)
    client.post("/api/todos", json={"title": "完成数学口算", "category": "学习", "time_hint": "19:00"})
    client.post("/api/pomodoro/complete", json={"minutes": 25, "task_title": "完成数学口算"})

    themes_res = client.get("/api/lockscreen/themes")
    assert themes_res.status_code == 200
    theme_ids = [t["id"] for t in themes_res.json()]
    assert theme_ids == ["classic", "newspaper", "notebook", "focus", "dark"]

    rendered_bytes: dict[str, bytes] = {}
    fingerprints: set[str] = set()
    for tid in theme_ids:
        r_set = client.put("/api/settings", json={"lockscreen_theme": tid})
        assert r_set.status_code == 200
        assert r_set.json()["lockscreen_theme"] == tid

        st = client.get("/api/state").json()
        fp = st["fingerprint"]
        fingerprints.add(fp)

        png_res = client.get("/api/lockscreen.png?w=600&h=800")
        assert png_res.status_code == 200
        assert png_res.headers["x-studypanel-theme"] == tid
        assert png_res.headers["x-studypanel-fingerprint"] == fp
        img = Image.open(BytesIO(png_res.content))
        assert img.size == (600, 800)
        assert img.mode == "L"
        rendered_bytes[tid] = png_res.content

    # Every theme produces a distinct fingerprint and distinct rendered PNG
    assert len(fingerprints) == len(theme_ids)
    assert len(set(rendered_bytes.values())) == len(theme_ids)
