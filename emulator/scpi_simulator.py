import argparse
import math
import random
import threading
from datetime import datetime, timedelta, timezone
from typing import Any, Literal
import numpy as np
import psycopg

SimulationMode = Literal["normal", "contact_loss", "overload", "trigger_timeout"]


class MockScpiTransport:
    """Эмулятор низкоуровневого SCPI-транспорта (TCP/VISA) для одного физического прибора."""

    def __init__(
        self,
        device_id: int,
        tango_uri: str,
        model_name: str = "",
        ip_address: str | None = None,
        port: int | None = None,
        trace_sink: list[str] | None = None,
    ) -> None:
        self.device_id = device_id
        self.tango_uri = tango_uri
        self.model_name = model_name
        self.ip_address = ip_address
        self.port = port
        self.history: list[str] = []
        self._trace_sink = trace_sink

    def _record(self, direction: str, command: str) -> None:
        entry = f"[{self.tango_uri} | {self.model_name}] {direction}: {command}"
        self.history.append(entry)
        if self._trace_sink is not None:
            self._trace_sink.append(entry)

    def write(self, command: str) -> None:
        self._record("WRITE", command)

    def query(self, command: str) -> str:
        self._record("QUERY", command)
        return "0.0"


class ScpiInstrumentSession:
    """
    Потокобезопасная сессия взаимодействия с физическим прибором.
    Кэширует активный аппаратный канал и атомарно переключает контекст (select)
    только при фактической смене channel_index.
    """

    def __init__(self, device_id: int, transport: MockScpiTransport) -> None:
        self.device_id = device_id
        self.transport = transport
        self.lock = threading.Lock()
        self.active_channel: int | None = None

    def execute_channel_cmd(
        self,
        channel_index: int,
        scpi_commands: dict[str, Any] | None,
        cmd_key: str,
        **kwargs: Any,
    ) -> str | None:
        commands = scpi_commands or {}
        template = commands.get(cmd_key)
        if not template:
            return None

        cmd_str = str(template).format(**kwargs) if kwargs else str(template)
        select_tpl = commands.get("select")

        with self.lock:
            if select_tpl is not None and str(select_tpl).strip() and self.active_channel != channel_index:
                select_cmd = str(select_tpl).format(channel=channel_index, **kwargs)
                self.transport.write(select_cmd)
                self.active_channel = channel_index

            if cmd_str.strip().endswith("?"):
                return self.transport.query(cmd_str)
            self.transport.write(cmd_str)
            return None


def _compute_measurement(
    idx: int,
    total_points: int,
    u_set: float,
    iv_model: str,
    mode: SimulationMode,
    noise_floor: float,
    compliance_limit: float | None,
    sample_r_series: float,
    sample_resistor: float,
) -> tuple[float, float, str]:
    """Рассчитывает измеренные напряжение, ток и статус качества Tango для одной точки."""
    u_meas = float(u_set + np.random.normal(0, 0.002))

    if mode == "contact_loss" and idx >= int(total_points * 0.25):
        eff_noise = noise_floor if noise_floor > 0 else 1e-6
        i_meas = abs(float(np.random.normal(0, eff_noise * 0.35)))
        return u_meas, i_meas, "VALID"

    if mode == "overload" and idx >= int(total_points * 0.6):
        comp_lim = compliance_limit if compliance_limit is not None else 0.5
        i_meas = float(comp_lim * 1.05)
        return u_meas, i_meas, "VALID"

    if mode == "trigger_timeout" and idx % 3 == 0:
        return u_meas, float("nan"), "INVALID"

    if iv_model == "DIODE":
        i_s = 1e-9
        v_t = 0.038
        u_eff = max(0.0, u_meas - 0.15)
        i_ideal = i_s * (math.exp(min(u_eff / v_t, 22.0)) - 1.0)
        i_ideal = min(i_ideal, max(u_meas, 0.0) / sample_r_series)
        i_meas = max(5e-6, float(i_ideal + np.random.normal(0, 0.0004)))
    else:
        i_meas = max(5e-6, float((u_meas / sample_resistor) + np.random.normal(0, 1e-5)))

    return u_meas, i_meas, "VALID"


def run_simulation_for_session(
    conn: psycopg.Connection,
    session_id: int,
    mode: SimulationMode = "normal",
    points_count: int | None = None,
) -> dict[str, Any]:
    """
    Генерирует пакет потоковой телеметрии от забронированных каналов сессии
    (с использованием декларативных SCPI-шаблонов и переключения контекста каналов)
    и передаёт его в СУБД через векторную хранимую процедуру pr_record_telemetry_batch.
    """
    with conn.cursor() as cur:
        # 1. Получаем временной регламент, частоту опроса, параметры стимула и модель образца
        cur.execute(
            """
            SELECT tp.planned_duration_sec,
                   tp.sample_rate_hz,
                   tp.stimulus_params,
                   st.expected_iv_model
              FROM measurement_sessions ms
              JOIN test_profiles tp ON tp.profile_id = ms.profile_id
              JOIN samples s ON s.sample_id = ms.sample_id
              JOIN sample_types st ON st.sample_type_id = s.sample_type_id
             WHERE ms.session_id = %s
            """,
            (session_id,),
        )
        row = cur.fetchone()
        if not row:
            raise ValueError(f"Сессия № {session_id} не найдена.")

        if isinstance(row, dict):
            planned_duration_sec = row["planned_duration_sec"]
            sample_rate_hz = float(row["sample_rate_hz"])
            stimulus_params = row["stimulus_params"] or {}
            iv_model = row["expected_iv_model"]
        else:
            planned_duration_sec, sample_rate_raw, stimulus_raw, iv_model = row
            sample_rate_hz = float(sample_rate_raw)
            stimulus_params = stimulus_raw or {}

        # 2. Выбираем только каналы, привязанные к данной сессии в session_channels
        cur.execute(
            """
            SELECT dc.channel_id,
                   dc.device_id,
                   dc.attribute_name,
                   dc.unit,
                   dc.channel_index,
                   dc.scpi_commands,
                   dc.noise_floor,
                   dc.compliance_limit,
                   td.tango_uri,
                   td.model_name,
                   td.ip_address,
                   td.port,
                   td.is_online
              FROM session_channels sc
              JOIN device_channels dc ON dc.channel_id = sc.channel_id
              JOIN tango_devices td ON td.device_id = dc.device_id
             WHERE sc.session_id = %s
             ORDER BY dc.device_id, dc.channel_index, dc.channel_id
            """,
            (session_id,),
        )
        raw_channels = cur.fetchall()
        if not raw_channels:
            raise RuntimeError(f"К сессии № {session_id} не привязан ни один канал в session_channels.")

        channels: list[dict[str, Any]] = []
        for ch in raw_channels:
            if isinstance(ch, dict):
                ch_dict = dict(ch)
            else:
                ch_dict = {
                    "channel_id": ch[0],
                    "device_id": ch[1],
                    "attribute_name": ch[2],
                    "unit": ch[3],
                    "channel_index": ch[4],
                    "scpi_commands": ch[5] or {},
                    "noise_floor": float(ch[6]),
                    "compliance_limit": float(ch[7]) if ch[7] is not None else None,
                    "tango_uri": ch[8],
                    "model_name": ch[9],
                    "ip_address": ch[10],
                    "port": ch[11],
                    "is_online": ch[12],
                }
            if not ch_dict["is_online"]:
                raise RuntimeError(
                    f"Прибор {ch_dict['tango_uri']} ({ch_dict['model_name']}) находится в статусе офлайн."
                )
            channels.append(ch_dict)

        if points_count is not None and points_count > 0:
            total_points = int(points_count)
        else:
            duration_sec = planned_duration_sec if planned_duration_sec is not None else 3
            total_points = max(1, int(round(duration_sec * sample_rate_hz)))

        if "v_start" in stimulus_params or "v_stop" in stimulus_params:
            v_start = float(stimulus_params.get("v_start", 0.0))
            v_stop = float(stimulus_params.get("v_stop", v_start))
        elif "v_set" in stimulus_params:
            v_start = float(stimulus_params["v_set"])
            v_stop = v_start
        else:
            v_start = 0.0
            v_stop = 1.2

        # 3. Инициализируем по одному ScpiInstrumentSession на каждый физический прибор
        trace_log: list[str] = []
        instrument_sessions: dict[int, ScpiInstrumentSession] = {}
        physical_channel_cmds: dict[tuple[int, int], dict[str, Any]] = {}

        for ch in channels:
            dev_id = ch["device_id"]
            if dev_id not in instrument_sessions:
                transport = MockScpiTransport(
                    device_id=dev_id,
                    tango_uri=ch["tango_uri"],
                    model_name=ch["model_name"],
                    ip_address=ch["ip_address"],
                    port=ch["port"],
                    trace_sink=trace_log,
                )
                instrument_sessions[dev_id] = ScpiInstrumentSession(device_id=dev_id, transport=transport)

            phys_key = (dev_id, int(ch["channel_index"]))
            merged = physical_channel_cmds.setdefault(phys_key, {})
            for k, v in (ch["scpi_commands"] or {}).items():
                if k not in merged and v is not None:
                    merged[k] = v

        channel_ids: list[int] = []
        timestamps: list[datetime] = []
        values: list[float | None] = []
        tango_qualities: list[str] = []

        step_sec = 1.0 / sample_rate_hz
        base_time = datetime.now(timezone.utc) - timedelta(seconds=max(0, total_points - 1) * step_sec)
        voltages = np.linspace(v_start, v_stop, total_points)

        sample_r_series = random.uniform(4.2, 6.8)
        sample_resistor = random.uniform(950.0, 1050.0)

        # 4. Включаем выходы перед опросом и гарантированно отключаем в finally
        for (dev_id, ch_idx), cmds in physical_channel_cmds.items():
            instrument_sessions[dev_id].execute_channel_cmd(ch_idx, cmds, "enable")

        try:
            for idx, u_set in enumerate(voltages):
                ts = base_time + timedelta(seconds=idx * step_sec)

                for ch in channels:
                    dev_id = ch["device_id"]
                    ch_idx = int(ch["channel_index"])
                    scpi_cmds = ch["scpi_commands"] or {}
                    instr = instrument_sessions[dev_id]

                    instr.execute_channel_cmd(ch_idx, scpi_cmds, "set_v", v=float(u_set))
                    instr.execute_channel_cmd(ch_idx, scpi_cmds, "meas")

                    u_meas, i_meas, tq_curr = _compute_measurement(
                        idx=idx,
                        total_points=total_points,
                        u_set=float(u_set),
                        iv_model=iv_model,
                        mode=mode,
                        noise_floor=float(ch["noise_floor"]),
                        compliance_limit=ch["compliance_limit"],
                        sample_r_series=sample_r_series,
                        sample_resistor=sample_resistor,
                    )

                    attr_lower = ch["attribute_name"].lower()
                    if "vpp" in attr_lower:
                        if idx % 2 != 0:
                            continue
                        val = (
                            float("nan")
                            if mode == "trigger_timeout" and idx % 4 == 0
                            else float(3.3 + 0.5 * math.sin(idx * 0.3) + np.random.normal(0, 0.03))
                        )
                        tq = "INVALID" if math.isnan(val) else "VALID"
                    elif ch["unit"] == "A":
                        val = i_meas
                        tq = tq_curr
                    elif ch["unit"] == "V":
                        val = u_meas
                        tq = "INVALID" if (mode == "trigger_timeout" and idx % 3 == 0 and not any(c["unit"] == "A" for c in channels)) else "VALID"
                    else:
                        val = float(u_set + np.random.normal(0, 0.01))
                        tq = "VALID"

                    channel_ids.append(ch["channel_id"])
                    timestamps.append(ts)
                    values.append(val)
                    tango_qualities.append(tq)
        finally:
            for (dev_id, ch_idx), cmds in physical_channel_cmds.items():
                instrument_sessions[dev_id].execute_channel_cmd(ch_idx, cmds, "disable")

        # 5. Пакетная запись через хранимую процедуру БД
        cur.execute(
            """
            CALL pr_record_telemetry_batch(
                %s,
                %s::int[],
                %s::timestamptz[],
                %s::double precision[],
                %s::varchar[],
                NULL,
                NULL
            )
            """,
            (session_id, channel_ids, timestamps, values, tango_qualities),
        )
        res_row = cur.fetchone()
        if isinstance(res_row, dict):
            inserted = res_row["p_inserted"]
            invalid_cnt = res_row["p_invalid_cnt"]
        else:
            inserted, invalid_cnt = res_row

    if len(trace_log) <= 35:
        scpi_trace_sample = list(trace_log)
    else:
        scpi_trace_sample = (
            trace_log[:25]
            + [f"... (пропущено {len(trace_log) - 31} команд) ..."]
            + trace_log[-6:]
        )

    return {
        "session_id": session_id,
        "mode": mode,
        "points_count": total_points,
        "sample_rate_hz": sample_rate_hz,
        "inserted": inserted,
        "invalid_cnt": invalid_cnt,
        "scpi_commands_total": len(trace_log),
        "scpi_trace_sample": scpi_trace_sample,
    }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Симулятор измерительного стенда Tango/SCPI")
    parser.add_argument("--dsn", default="postgresql://scada_admin:scada_secret_password@localhost:5432/scada_archiver")
    parser.add_argument("--session-id", type=int, required=True, help="ID активной (или закрытой для теста триггера) сессии")
    parser.add_argument("--mode", choices=["normal", "contact_loss", "overload", "trigger_timeout"], default="normal")
    parser.add_argument("--points", type=int, default=None, help="Переопределить число точек (по умолчанию из test_profiles)")
    args = parser.parse_args()

    with psycopg.connect(args.dsn) as connection:
        with connection.cursor() as c:
            c.execute("SET LOCAL ROLE role_operator;")
        res = run_simulation_for_session(connection, args.session_id, args.mode, args.points)
        connection.commit()
        trace = res.pop("scpi_trace_sample", [])
        print(f"Результат имитации: {res}")
        print("--- Трасса SCPI-команд (выборка) ---")
        for line in trace:
            print(line)
