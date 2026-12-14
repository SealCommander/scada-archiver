CREATE EXTENSION IF NOT EXISTS timescaledb;

-- 1. Пользователи и роли приложения
CREATE TABLE app_users (
    user_id       SERIAL PRIMARY KEY,
    username      VARCHAR(64) NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    full_name     VARCHAR(150) NOT NULL,
    role          VARCHAR(32) NOT NULL
                  CHECK (role IN ('role_operator', 'role_metrologist', 'role_analyst')),
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. Сквозной журнал аудита DML-операций
CREATE TABLE audit_log (
    log_id      BIGSERIAL PRIMARY KEY,
    op_time     TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    op_type     VARCHAR(10) NOT NULL CHECK (op_type IN ('INSERT', 'UPDATE', 'DELETE')),
    table_name  VARCHAR(64) NOT NULL,
    record_id   BIGINT,
    user_id     INT REFERENCES app_users(user_id) ON DELETE SET NULL,
    old_data    JSONB,
    new_data    JSONB
);

CREATE INDEX idx_audit_log_time ON audit_log (op_time DESC);
CREATE INDEX idx_audit_log_table ON audit_log (table_name, op_time DESC);

-- 3. Справочник типов оборудования (настраивается метрологом через UI)
CREATE TABLE device_types (
    device_type_id SERIAL PRIMARY KEY,
    type_name      VARCHAR(100) NOT NULL UNIQUE,
    protocol       VARCHAR(32) NOT NULL DEFAULT 'SCPI'
                   CHECK (protocol IN ('SCPI', 'MODBUS', 'TANGO_EVENT', 'ANALOG_DAQ')),
    description    TEXT
);

-- 4. Реестр приборов: связка логического tango_uri и реального паспорта железа
CREATE TABLE tango_devices (
    device_id        SERIAL PRIMARY KEY,
    device_type_id   INT NOT NULL REFERENCES device_types(device_type_id) ON DELETE RESTRICT,
    tango_uri        VARCHAR(120) NOT NULL UNIQUE, -- например: stand1/smu/keithley_01
    real_name        VARCHAR(150) NOT NULL,        -- человекочитаемое имя для UI и графиков
    model_name       VARCHAR(100) NOT NULL,        -- например: Keithley 2450 / NGI N3411E
    serial_number    VARCHAR(80),                  -- необязательно (не у всех приборов есть *IDN?)
    inventory_number VARCHAR(50) UNIQUE,
    ip_address       VARCHAR(45),
    port             INT CHECK (port IS NULL OR (port BETWEEN 1 AND 65535)),
    is_online        BOOLEAN NOT NULL DEFAULT TRUE,
    description      TEXT,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 5. Измерительные каналы / атрибуты Tango-девайса и их физические уставки
CREATE TABLE device_channels (
    channel_id       SERIAL PRIMARY KEY,
    device_id        INT NOT NULL REFERENCES tango_devices(device_id) ON DELETE CASCADE,
    attribute_name   VARCHAR(80) NOT NULL,         -- имя атрибута в Tango (voltage, current, vpp)
    display_name     VARCHAR(120) NOT NULL,        -- подпись на графиках ("Напряжение анода, В")
    unit             VARCHAR(24) NOT NULL,         -- V, A, Ohm, Hz, mV
    channel_index    INT NOT NULL DEFAULT 1 CHECK (channel_index >= 1), -- физический номер канала на приборе
    scpi_commands    JSONB NOT NULL DEFAULT '{}'::jsonb, -- словарь шаблонов SCPI-команд канала
    noise_floor      DOUBLE PRECISION NOT NULL DEFAULT 0.0 CHECK (noise_floor >= 0),
    compliance_limit DOUBLE PRECISION CHECK (compliance_limit IS NULL OR compliance_limit > noise_floor),
    UNIQUE (device_id, attribute_name)
);

-- 6. Типы испытуемых образцов (DUT)
CREATE TABLE sample_types (
    sample_type_id    SERIAL PRIMARY KEY,
    type_name         VARCHAR(100) NOT NULL UNIQUE,
    expected_iv_model VARCHAR(50) NOT NULL DEFAULT 'LINEAR'
                      CHECK (expected_iv_model IN ('LINEAR', 'DIODE', 'MEMRISTOR', 'PULSE')),
    description       TEXT
);

-- 7. Партии пластин / серии изделий
CREATE TABLE batches (
    batch_id       SERIAL PRIMARY KEY,
    batch_code     VARCHAR(64) NOT NULL UNIQUE,
    wafer_material VARCHAR(80),
    responsible_id INT REFERENCES app_users(user_id) ON DELETE SET NULL,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8. Конкретные испытуемые образцы (DUT)
CREATE TABLE samples (
    sample_id      BIGSERIAL PRIMARY KEY,
    batch_id       INT NOT NULL REFERENCES batches(batch_id) ON DELETE RESTRICT,
    sample_type_id INT NOT NULL REFERENCES sample_types(sample_type_id) ON DELETE RESTRICT,
    serial_number  VARCHAR(80) NOT NULL UNIQUE,
    pad_coord      VARCHAR(32),
    status         VARCHAR(20) NOT NULL DEFAULT 'READY'
                   CHECK (status IN ('READY', 'TESTING', 'PASSED', 'REJECTED')),
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 9. Технологические профили испытаний (уставки качества без «магических чисел» в коде)
CREATE TABLE test_profiles (
    profile_id           SERIAL PRIMARY KEY,
    sample_type_id       INT NOT NULL REFERENCES sample_types(sample_type_id) ON DELETE RESTRICT,
    profile_name         VARCHAR(120) NOT NULL UNIQUE,
    planned_duration_sec INT CHECK (planned_duration_sec IS NULL OR planned_duration_sec > 0),
    sample_rate_hz       DOUBLE PRECISION NOT NULL DEFAULT 20.0 CHECK (sample_rate_hz > 0),
    stimulus_params      JSONB NOT NULL DEFAULT '{}'::jsonb,
    timeout_ms           INT NOT NULL DEFAULT 1000 CHECK (timeout_ms > 0),
    max_invalid_ratio    DOUBLE PRECISION NOT NULL DEFAULT 0.20
                         CHECK (max_invalid_ratio >= 0 AND max_invalid_ratio <= 1),
    min_bad_streak       INT NOT NULL DEFAULT 5 CHECK (min_bad_streak >= 1)
);

-- 10. Сессии стендовых испытаний
CREATE TABLE measurement_sessions (
    session_id       BIGSERIAL PRIMARY KEY,
    sample_id        BIGINT NOT NULL REFERENCES samples(sample_id) ON DELETE RESTRICT,
    profile_id       INT NOT NULL REFERENCES test_profiles(profile_id) ON DELETE RESTRICT,
    operator_id      INT NOT NULL REFERENCES app_users(user_id) ON DELETE RESTRICT,
    start_time       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    planned_end_time TIMESTAMPTZ,
    end_time         TIMESTAMPTZ CHECK (end_time IS NULL OR end_time >= start_time),
    verdict          VARCHAR(20) NOT NULL DEFAULT 'RUNNING'
                     CHECK (verdict IN ('RUNNING', 'PASSED', 'CONTACT_FAIL', 'OVERLOAD', 'ABORTED')),
    notes            TEXT
);

CREATE INDEX idx_sessions_sample ON measurement_sessions (sample_id, start_time DESC);
CREATE INDEX idx_sessions_verdict ON measurement_sessions (verdict);

-- 10.1. Каналы стенда, забронированные под конкретную сессию испытаний
CREATE TABLE session_channels (
    session_id BIGINT NOT NULL REFERENCES measurement_sessions(session_id) ON DELETE CASCADE,
    channel_id INT NOT NULL REFERENCES device_channels(channel_id) ON DELETE RESTRICT,
    PRIMARY KEY (session_id, channel_id)
);

CREATE INDEX idx_session_channels_channel ON session_channels (channel_id);

-- 11. Потоковая телеметрия (Гипертаблица TimescaleDB)
CREATE TABLE telemetry_records (
    time           TIMESTAMPTZ NOT NULL,
    session_id     BIGINT NOT NULL REFERENCES measurement_sessions(session_id) ON DELETE CASCADE,
    channel_id     INT NOT NULL REFERENCES device_channels(channel_id) ON DELETE RESTRICT,
    numeric_value  DOUBLE PRECISION,
    waveform_array DOUBLE PRECISION[],
    quality_flag   VARCHAR(20) NOT NULL DEFAULT 'VALID'
                   CHECK (quality_flag IN ('VALID', 'NO_CONTACT', 'OVERLOAD', 'NO_TRIGGER', 'TANGO_INVALID')),
    PRIMARY KEY (session_id, channel_id, time)
);

SELECT create_hypertable('telemetry_records', 'time', if_not_exists => TRUE);

CREATE INDEX idx_telemetry_channel_time ON telemetry_records (channel_id, time DESC);

ALTER TABLE telemetry_records SET (
    timescaledb.compress,
    timescaledb.compress_segmentby = 'session_id, channel_id',
    timescaledb.compress_orderby = 'time DESC'
);

SELECT add_compression_policy('telemetry_records', INTERVAL '7 days', if_not_exists => TRUE);

-- 12. Журнал аппаратных инцидентов и сбоев контакта
CREATE TABLE test_incidents (
    incident_id   BIGSERIAL PRIMARY KEY,
    session_id    BIGINT NOT NULL REFERENCES measurement_sessions(session_id) ON DELETE CASCADE,
    channel_id    INT REFERENCES device_channels(channel_id) ON DELETE SET NULL,
    incident_time TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    incident_type VARCHAR(32) NOT NULL
                  CHECK (incident_type IN ('CONTACT_LOSS', 'OVERLOAD', 'TRIGGER_TIMEOUT', 'DEVICE_OFFLINE')),
    severity      VARCHAR(16) NOT NULL DEFAULT 'WARNING'
                  CHECK (severity IN ('INFO', 'WARNING', 'CRITICAL')),
    details       TEXT NOT NULL
);

CREATE INDEX idx_incidents_session ON test_incidents (session_id, incident_time DESC);