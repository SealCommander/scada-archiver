import json
from pathlib import Path
from urllib.parse import quote
from fastapi import FastAPI, Request, Form
from fastapi.responses import HTMLResponse, RedirectResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from psycopg.types.json import Jsonb

from backend.auth import (
    COOKIE_NAME,
    encode_user_session,
    get_current_user,
    require_user,
)
from backend.db import get_db_cursor, DatabaseBusinessError
from emulator.scpi_simulator import run_simulation_for_session, SimulationMode

BASE_DIR = Path(__file__).resolve().parent
app = FastAPI(title="ИС «SCADA-Архиватор»")

# Создаём папку static при первом запуске, если она ещё пустая
(BASE_DIR / "static").mkdir(parents=True, exist_ok=True)
app.mount("/static", StaticFiles(directory=str(BASE_DIR / "static")), name="static")
templates = Jinja2Templates(directory=str(BASE_DIR / "templates"))


def redirect_with_msg(url: str, msg: str, is_error: bool = False) -> RedirectResponse:
    key = "err" if is_error else "ok"
    sep = "&" if "?" in url else "?"
    return RedirectResponse(url=f"{url}{sep}{key}={quote(msg)}", status_code=303)


def base_context(request: Request, user: dict, active_tab: str) -> dict:
    return {
        "request": request,
        "user": user,
        "active_tab": active_tab,
        "msg_ok": request.query_params.get("ok"),
        "msg_err": request.query_params.get("err"),
    }


# =============================================================================
# 1. АУТЕНТИФИКАЦИЯ
# =============================================================================

@app.get("/login", response_class=HTMLResponse)
def login_page(request: Request):
    return templates.TemplateResponse(
        "login.html",
        {"request": request, "err": request.query_params.get("err")},
    )


@app.post("/login")
def login_submit(username: str = Form(...), password: str = Form(...)):
    # Для входа проверяем учётную запись в app_users
    with get_db_cursor() as cur:
        cur.execute(
            """
            SELECT user_id, username, password_hash, full_name, role, is_active
              FROM app_users
             WHERE username = %s
            """,
            (username.strip(),),
        )
        user = cur.fetchone()

    if not user or not user["is_active"] or user["password_hash"] != password.strip():
        return redirect_with_msg("/login", "Неверный логин или пароль.", is_error=True)

    token = encode_user_session(user)
    resp = RedirectResponse(url="/", status_code=303)
    resp.set_cookie(key=COOKIE_NAME, value=token, httponly=True, samesite="lax")
    return resp


@app.get("/logout")
def logout():
    resp = RedirectResponse(url="/login", status_code=303)
    resp.delete_cookie(COOKIE_NAME)
    return resp


# =============================================================================
# 2. ДИСПЕТЧЕРИЗАЦИЯ СЕССИЙ И УПРАВЛЕНИЕ ИСПЫТАНИЯМИ
# =============================================================================

@app.get("/", response_class=HTMLResponse)
def sessions_dashboard(request: Request):
    user = get_current_user(request)
    if not user:
        return RedirectResponse(url="/login", status_code=303)

    ctx = base_context(request, user, "sessions")
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                """
                SELECT s.sample_id, s.serial_number, s.pad_coord, s.status,
                       b.batch_code, st.type_name AS sample_type
                  FROM samples s
                  JOIN batches b ON b.batch_id = s.batch_id
                  JOIN sample_types st ON st.sample_type_id = s.sample_type_id
                 WHERE s.status IN ('READY', 'TESTING')
                 ORDER BY s.sample_id
                """
            )
            ctx["available_samples"] = cur.fetchall()

            cur.execute(
                """
                SELECT tp.profile_id, tp.profile_name, st.type_name AS sample_type,
                       tp.planned_duration_sec, tp.sample_rate_hz, tp.stimulus_params,
                       tp.max_invalid_ratio
                  FROM test_profiles tp
                  JOIN sample_types st ON st.sample_type_id = tp.sample_type_id
                 ORDER BY tp.profile_id
                """
            )
            ctx["profiles"] = cur.fetchall()

            cur.execute(
                """
                SELECT dc.channel_id,
                       dc.device_id,
                       dc.attribute_name,
                       dc.display_name,
                       dc.unit,
                       dc.channel_index,
                       td.real_name AS device_name,
                       td.model_name,
                       td.tango_uri,
                       td.is_online,
                       (
                           SELECT ms.session_id
                             FROM session_channels sc
                             JOIN measurement_sessions ms ON ms.session_id = sc.session_id
                            WHERE sc.channel_id = dc.channel_id
                              AND ms.verdict = 'RUNNING'
                            ORDER BY ms.session_id DESC
                            LIMIT 1
                       ) AS busy_session_id
                  FROM device_channels dc
                  JOIN tango_devices td ON td.device_id = dc.device_id
                 ORDER BY td.device_id, dc.channel_index, dc.channel_id
                """
            )
            ctx["channels"] = cur.fetchall()

            cur.execute(
                """
                SELECT ms.session_id, ms.start_time, ms.planned_end_time, ms.end_time, ms.verdict, ms.notes,
                       s.serial_number AS sample_sn, b.batch_code,
                       tp.profile_name,
                       COALESCE(
                           (
                               SELECT string_agg(
                                          td.model_name || ' CH' || dc.channel_index || ':' || dc.attribute_name,
                                          ', ' ORDER BY dc.channel_id
                                      )
                                 FROM session_channels sc
                                 JOIN device_channels dc ON dc.channel_id = sc.channel_id
                                 JOIN tango_devices td ON td.device_id = dc.device_id
                                WHERE sc.session_id = ms.session_id
                           ),
                           '—'
                       ) AS channels_label,
                       (SELECT COUNT(*) FROM telemetry_records tr WHERE tr.session_id = ms.session_id) AS total_pts,
                       (SELECT COUNT(*) FROM telemetry_records tr
                         WHERE tr.session_id = ms.session_id AND tr.quality_flag = 'VALID') AS valid_pts
                  FROM measurement_sessions ms
                  JOIN samples s ON s.sample_id = ms.sample_id
                  JOIN batches b ON b.batch_id = s.batch_id
                  JOIN test_profiles tp ON tp.profile_id = ms.profile_id
                 ORDER BY ms.session_id DESC
                 LIMIT 30
                """
            )
            ctx["sessions"] = cur.fetchall()

            cur.execute(
                """
                SELECT ti.incident_id, ti.session_id, ti.incident_time, ti.incident_type,
                       ti.severity, ti.details, dc.display_name AS channel_name
                  FROM test_incidents ti
                  LEFT JOIN device_channels dc ON dc.channel_id = ti.channel_id
                 ORDER BY ti.incident_id DESC
                 LIMIT 15
                """
            )
            ctx["incidents"] = cur.fetchall()
    except DatabaseBusinessError as exc:
        ctx["msg_err"] = str(exc)

    return templates.TemplateResponse("sessions.html", ctx)


@app.post("/sessions/start")
def start_session(
    request: Request,
    sample_id: int = Form(...),
    profile_id: int = Form(...),
    channel_ids: list[int] = Form(default=[]),
    notes: str = Form(""),
):
    user = require_user(request)
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                "CALL pr_start_session(%s, %s, %s, %s::int[], %s, NULL)",
                (sample_id, profile_id, user["user_id"], channel_ids, notes.strip() or None),
            )
            new_session_id = cur.fetchone()["p_session_id"]
        return redirect_with_msg("/", f"Сессия испытания № {new_session_id} успешно запущена.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/", str(exc), is_error=True)


@app.post("/sessions/{session_id}/simulate")
def simulate_session_run(
    request: Request,
    session_id: int,
    mode: SimulationMode = Form("normal"),
    points: str = Form(""),
):
    user = require_user(request)
    points_val = int(points) if points.strip().isdigit() and int(points) > 0 else None
    try:
        # Для эмулятора используем стандартное соединение с переключением роли
        import psycopg
        from backend.config import DATABASE_DSN

        with psycopg.connect(DATABASE_DSN) as conn:
            with conn.cursor() as cur:
                cur.execute(f"SET LOCAL ROLE {user['role']};")
                cur.execute("SELECT set_config('app.current_user_id', %s, true)", (str(user["user_id"]),))
            res = run_simulation_for_session(conn, session_id=session_id, mode=mode, points_count=points_val)
            conn.commit()
        return redirect_with_msg(
            "/",
            f"Имитация ({mode}) для сессии № {session_id} выполнена: записано {res['inserted']} точек, "
            f"отбраковано {res['invalid_cnt']}, SCPI-команд: {res['scpi_commands_total']}.",
        )
    except Exception as exc:
        err_text = exc.diag.message_primary if getattr(exc, "diag", None) and exc.diag.message_primary else str(exc)
        return redirect_with_msg("/", err_text, is_error=True)


@app.post("/sessions/{session_id}/finalize")
def finalize_session(request: Request, session_id: int, abort: bool = Form(False)):
    user = require_user(request)
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute("CALL pr_finalize_session(%s, %s, NULL, NULL)", (session_id, abort))
            res = cur.fetchone()
        return redirect_with_msg(
            "/",
            f"Сессия № {session_id} завершена. Вердикт: {res['p_verdict']} (валидных точек: {res['p_valid_pct']}%).",
        )
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/", str(exc), is_error=True)


# =============================================================================
# 3. УПРАВЛЕНИЕ ОБРАЗЦАМИ И ПАРТИЯМИ (DUT)
# =============================================================================

@app.get("/samples", response_class=HTMLResponse)
def samples_page(request: Request, q: str = "", status_filter: str = ""):
    user = require_user(request)
    ctx = base_context(request, user, "samples")
    ctx["q"] = q
    ctx["status_filter"] = status_filter
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute("SELECT batch_id, batch_code, wafer_material FROM batches ORDER BY batch_id DESC")
            ctx["batches"] = cur.fetchall()

            cur.execute("SELECT sample_type_id, type_name, expected_iv_model FROM sample_types ORDER BY sample_type_id")
            ctx["sample_types"] = cur.fetchall()

            cur.execute(
                """
                SELECT s.sample_id, s.serial_number, s.pad_coord, s.status, s.created_at,
                       b.batch_code, st.type_name AS sample_type
                  FROM samples s
                  JOIN batches b ON b.batch_id = s.batch_id
                  JOIN sample_types st ON st.sample_type_id = s.sample_type_id
                 WHERE (%s = '' OR s.serial_number ILIKE %s OR b.batch_code ILIKE %s)
                   AND (%s = '' OR s.status = %s)
                 ORDER BY s.sample_id DESC
                """,
                (q.strip(), f"%{q.strip()}%", f"%{q.strip()}%", status_filter, status_filter),
            )
            ctx["samples"] = cur.fetchall()
    except DatabaseBusinessError as exc:
        ctx["msg_err"] = str(exc)

    return templates.TemplateResponse("samples.html", ctx)


@app.post("/samples/create")
def create_single_sample(
    request: Request,
    batch_id: int = Form(...),
    sample_type_id: int = Form(...),
    serial_number: str = Form(...),
    pad_coord: str = Form(""),
):
    user = require_user(request)
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                "CALL pr_create_sample(%s, %s, %s, %s, NULL)",
                (batch_id, sample_type_id, serial_number, pad_coord),
            )
        return redirect_with_msg("/samples", f"Образец {serial_number} успешно зарегистрирован.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/samples", str(exc), is_error=True)


@app.post("/samples/generate-batch")
def generate_samples_batch(
    request: Request,
    batch_id: int = Form(...),
    sample_type_id: int = Form(...),
    prefix: str = Form(...),
    start_num: int = Form(...),
    end_num: int = Form(...),
):
    user = require_user(request)
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                "CALL pr_generate_sample_batch(%s, %s, %s, %s, %s, NULL)",
                (batch_id, sample_type_id, prefix, start_num, end_num),
            )
            created = cur.fetchone()["p_created"]
        return redirect_with_msg("/samples", f"Сгенерировано паспортов образцов: {created} шт.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/samples", str(exc), is_error=True)


# =============================================================================
# 4. УПРАВЛЕНИЕ ПРИБОРАМИ И КАНАЛАМИ (Метролог)
# =============================================================================

@app.get("/equipment", response_class=HTMLResponse)
def equipment_page(request: Request):
    user = require_user(request)
    ctx = base_context(request, user, "equipment")
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute("SELECT device_type_id, type_name, protocol FROM device_types ORDER BY device_type_id")
            ctx["device_types"] = cur.fetchall()

            cur.execute(
                """
                SELECT td.*, dt.type_name, dt.protocol
                  FROM tango_devices td
                  JOIN device_types dt ON dt.device_type_id = td.device_type_id
                 ORDER BY td.device_id
                """
            )
            ctx["devices"] = cur.fetchall()

            cur.execute(
                """
                SELECT dc.*, td.real_name AS device_name, td.tango_uri
                  FROM device_channels dc
                  JOIN tango_devices td ON td.device_id = dc.device_id
                 ORDER BY dc.device_id, dc.channel_id
                """
            )
            ctx["channels"] = cur.fetchall()
    except DatabaseBusinessError as exc:
        ctx["msg_err"] = str(exc)

    return templates.TemplateResponse("equipment.html", ctx)


@app.post("/devices/register")
def register_device(
    request: Request,
    device_type_id: int = Form(...),
    tango_uri: str = Form(...),
    real_name: str = Form(...),
    model_name: str = Form(...),
    serial_number: str = Form(""),
    inventory_number: str = Form(""),
    ip_address: str = Form(""),
    port: str = Form(""),
    description: str = Form(""),
):
    user = require_user(request)
    port_val = int(port) if port.strip().isdigit() else None
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                "CALL pr_register_device(%s, %s, %s, %s, %s, %s, %s, %s, %s, NULL)",
                (
                    device_type_id,
                    tango_uri,
                    real_name,
                    model_name,
                    serial_number,
                    inventory_number,
                    ip_address,
                    port_val,
                    description,
                ),
            )
        return redirect_with_msg("/equipment", f"Прибор «{real_name}» ({tango_uri}) зарегистрирован.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/equipment", str(exc), is_error=True)


@app.post("/devices/{device_id}/delete")
def delete_device(request: Request, device_id: int):
    user = require_user(request)
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute("CALL pr_delete_device(%s)", (device_id,))
        return redirect_with_msg("/equipment", f"Прибор ID {device_id} удалён из реестра.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/equipment", str(exc), is_error=True)


@app.post("/channels/upsert")
def upsert_channel(
    request: Request,
    device_id: int = Form(...),
    attribute_name: str = Form(...),
    display_name: str = Form(...),
    unit: str = Form(...),
    noise_floor: float = Form(0.0),
    compliance_limit: str = Form(""),
    channel_index: int = Form(1),
    scpi_commands: str = Form("{}"),
):
    user = require_user(request)
    comp_val = float(compliance_limit) if compliance_limit.strip() else None
    if channel_index < 1:
        return redirect_with_msg("/equipment", "Физический номер канала должен быть >= 1.", is_error=True)

    scpi_raw = scpi_commands.strip() or "{}"
    try:
        scpi_parsed = json.loads(scpi_raw)
    except json.JSONDecodeError as exc:
        return redirect_with_msg("/equipment", f"Некорректный JSON в шаблонах SCPI-команд: {exc.msg}", is_error=True)

    if not isinstance(scpi_parsed, dict):
        return redirect_with_msg("/equipment", "Шаблоны SCPI-команд должны быть JSON-объектом.", is_error=True)

    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                "CALL pr_upsert_channel(%s, %s, %s, %s, %s, %s, %s, %s::jsonb, NULL)",
                (
                    device_id,
                    attribute_name,
                    display_name,
                    unit,
                    noise_floor,
                    comp_val,
                    channel_index,
                    Jsonb(scpi_parsed),
                ),
            )
        return redirect_with_msg("/equipment", f"Канал «{display_name}» ({attribute_name}) сохранён.")
    except DatabaseBusinessError as exc:
        return redirect_with_msg("/equipment", str(exc), is_error=True)


# =============================================================================
# 5. ЖУРНАЛ АУДИТА (Доступно только Метрологу)
# =============================================================================

@app.get("/audit", response_class=HTMLResponse)
def audit_page(request: Request):
    user = require_user(request)
    ctx = base_context(request, user, "audit")
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                """
                SELECT al.log_id, al.op_time, al.op_type, al.table_name, al.record_id,
                       au.full_name AS user_name, au.role AS user_role,
                       al.old_data::TEXT AS old_json, al.new_data::TEXT AS new_json
                  FROM audit_log al
                  LEFT JOIN app_users au ON au.user_id = al.user_id
                 ORDER BY al.log_id DESC
                 LIMIT 100
                """
            )
            ctx["logs"] = cur.fetchall()
    except DatabaseBusinessError as exc:
        ctx["msg_err"] = str(exc)
        ctx["logs"] = []

    return templates.TemplateResponse("audit.html", ctx)


# =============================================================================
# 6. АНАЛИТИКА И JSON API ДЛЯ 5 ДИАГРАММ
# =============================================================================

@app.get("/analytics", response_class=HTMLResponse)
def analytics_page(request: Request):
    user = require_user(request)
    ctx = base_context(request, user, "analytics")
    try:
        with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
            cur.execute(
                """
                SELECT ms.session_id, s.serial_number, b.batch_code, ms.verdict
                  FROM measurement_sessions ms
                  JOIN samples s ON s.sample_id = ms.sample_id
                  JOIN batches b ON b.batch_id = s.batch_id
                 ORDER BY ms.session_id DESC
                """
            )
            ctx["sessions"] = cur.fetchall()

            cur.execute(
                """
                SELECT dc.channel_id, td.real_name || ' — ' || dc.display_name AS label
                  FROM device_channels dc
                  JOIN tango_devices td ON td.device_id = dc.device_id
                 ORDER BY dc.channel_id
                """
            )
            ctx["channels"] = cur.fetchall()
    except DatabaseBusinessError as exc:
        ctx["msg_err"] = str(exc)

    return templates.TemplateResponse("analytics.html", ctx)


@app.get("/api/analytics/overview")
def api_analytics_overview(request: Request, session_id: int = 1, channel_id: int = 2):
    user = require_user(request)
    with get_db_cursor(role=user["role"], user_id=user["user_id"]) as cur:
        # 1. Scatter Plot: ВАХ (U, I) по выбранной сессии
        cur.execute(
            """
            SELECT voltage_v, current_a, point_status
              FROM vw_session_iv_curve
             WHERE session_id = %s
             ORDER BY time
            """,
            (session_id,),
        )
        iv_points = cur.fetchall()

        # 2. Line Chart: Временной ряд с агрегацией time_bucket
        cur.execute(
            """
            SELECT to_char(bucket_time, 'HH24:MI:SS.MS') AS ts, avg_val, min_val, max_val
              FROM fn_get_downsampled_telemetry(%s, %s, INTERVAL '50 milliseconds')
            """,
            (session_id, channel_id),
        )
        ts_points = cur.fetchall()

        # 3. Bar Chart: Рейтинг сбоев по каналам
        cur.execute("SELECT channel_name, no_contact_points, overload_points FROM vw_channel_reliability")
        reliability = cur.fetchall()

        # 4. Pie Chart: Доли вердиктов по партиям
        cur.execute(
            """
            SELECT verdict, SUM(session_count)::INT AS cnt
              FROM vw_batch_verdict_summary
             GROUP BY verdict
            """
        )
        verdicts = cur.fetchall()

        # 5. Histogram: Распределение дифференциального сопротивления (WIDTH_BUCKET)
        cur.execute(
            """
            WITH stats AS (
                SELECT avg_diff_resistance_ohm AS r
                  FROM vw_sample_resistance_stats
                 WHERE avg_diff_resistance_ohm IS NOT NULL
            ),
            bounds AS (
                SELECT COALESCE(MIN(r), 0) AS min_r,
                       COALESCE(MAX(r), 100) + 0.01 AS max_r
                  FROM stats
            )
            SELECT WIDTH_BUCKET(s.r, b.min_r, b.max_r, 5) AS bucket,
                   ROUND(b.min_r + (WIDTH_BUCKET(s.r, b.min_r, b.max_r, 5) - 1) * (b.max_r - b.min_r) / 5.0, 1) AS bin_from,
                   ROUND(b.min_r + WIDTH_BUCKET(s.r, b.min_r, b.max_r, 5) * (b.max_r - b.min_r) / 5.0, 1) AS bin_to,
                   COUNT(*)::INT AS sample_cnt
              FROM stats s
              CROSS JOIN bounds b
             GROUP BY bucket, bin_from, bin_to
             ORDER BY bucket
            """
        )
        histogram = cur.fetchall()

    return JSONResponse(
        {
            "iv_points": iv_points,
            "ts_points": ts_points,
            "reliability": reliability,
            "verdicts": verdicts,
            "histogram": histogram,
        }
    )