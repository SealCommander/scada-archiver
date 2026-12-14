-- ============================================================================
-- A. РЕГИСТРАЦИЯ И УПРАВЛЕНИЕ ОБОРУДОВАНИЕМ
-- ============================================================================

CREATE OR REPLACE PROCEDURE pr_register_device(
    p_device_type_id   INT,
    p_tango_uri        VARCHAR,
    p_real_name        VARCHAR,
    p_model_name       VARCHAR,
    OUT p_device_id    INT,
    p_serial_number    VARCHAR DEFAULT NULL,
    p_inventory_number VARCHAR DEFAULT NULL,
    p_ip_address       VARCHAR DEFAULT NULL,
    p_port             INT DEFAULT NULL,
    p_description      TEXT DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO tango_devices (
        device_type_id, tango_uri, real_name, model_name,
        serial_number, inventory_number, ip_address, port, description
    )
    VALUES (
        p_device_type_id, TRIM(p_tango_uri), TRIM(p_real_name), TRIM(p_model_name),
        NULLIF(TRIM(p_serial_number), ''), NULLIF(TRIM(p_inventory_number), ''),
        NULLIF(TRIM(p_ip_address), ''), p_port, p_description
    )
    RETURNING device_id INTO p_device_id;
END;
$$;

CREATE OR REPLACE PROCEDURE pr_update_device(
    p_device_id        INT,
    p_real_name        VARCHAR,
    p_model_name       VARCHAR,
    p_serial_number    VARCHAR,
    p_inventory_number VARCHAR,
    p_ip_address       VARCHAR,
    p_port             INT,
    p_is_online        BOOLEAN,
    p_description      TEXT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE tango_devices
       SET real_name        = TRIM(p_real_name),
           model_name       = TRIM(p_model_name),
           serial_number    = NULLIF(TRIM(p_serial_number), ''),
           inventory_number = NULLIF(TRIM(p_inventory_number), ''),
           ip_address       = NULLIF(TRIM(p_ip_address), ''),
           port             = p_port,
           is_online        = p_is_online,
           description      = p_description
     WHERE device_id = p_device_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Прибор с ID % не найден.', p_device_id;
    END IF;
END;
$$;

CREATE OR REPLACE PROCEDURE pr_delete_device(p_device_id INT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    DELETE FROM tango_devices WHERE device_id = p_device_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Прибор с ID % не найден.', p_device_id;
    END IF;
END;
$$;

CREATE OR REPLACE PROCEDURE pr_upsert_channel(
    p_device_id        INT,
    p_attribute_name   VARCHAR,
    p_display_name     VARCHAR,
    p_unit             VARCHAR,
    p_noise_floor      DOUBLE PRECISION,
    p_compliance_limit DOUBLE PRECISION,
    OUT p_channel_id   INT,
    p_channel_index    INT DEFAULT 1,
    p_scpi_commands    JSONB DEFAULT '{}'::jsonb
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO device_channels (
        device_id, channel_index, attribute_name, display_name,
        unit, noise_floor, compliance_limit, scpi_commands
    )
    VALUES (
        p_device_id, COALESCE(p_channel_index, 1), TRIM(p_attribute_name), TRIM(p_display_name),
        TRIM(p_unit), p_noise_floor, p_compliance_limit, COALESCE(p_scpi_commands, '{}'::jsonb)
    )
    ON CONFLICT (device_id, attribute_name) DO UPDATE
        SET channel_index    = EXCLUDED.channel_index,
            display_name     = EXCLUDED.display_name,
            unit             = EXCLUDED.unit,
            noise_floor      = EXCLUDED.noise_floor,
            compliance_limit = EXCLUDED.compliance_limit,
            scpi_commands    = EXCLUDED.scpi_commands
    RETURNING channel_id INTO p_channel_id;
END;
$$;

-- ============================================================================
-- B. УПРАВЛЕНИЕ ОБРАЗЦАМИ И МЕТОДИКАМИ ИСПЫТАНИЙ
-- ============================================================================

CREATE OR REPLACE PROCEDURE pr_create_sample(
    p_batch_id       INT,
    p_sample_type_id INT,
    p_serial_number  VARCHAR,
    OUT p_sample_id  BIGINT,
    p_pad_coord      VARCHAR DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO samples (batch_id, sample_type_id, serial_number, pad_coord)
    VALUES (p_batch_id, p_sample_type_id, TRIM(p_serial_number), NULLIF(TRIM(p_pad_coord), ''))
    RETURNING sample_id INTO p_sample_id;
END;
$$;

CREATE OR REPLACE PROCEDURE pr_generate_sample_batch(
    p_batch_id       INT,
    p_sample_type_id INT,
    p_prefix         VARCHAR,
    p_start_num      INT,
    p_end_num        INT,
    OUT p_created    INT
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF p_end_num < p_start_num OR (p_end_num - p_start_num) > 500 THEN
        RAISE EXCEPTION 'Некорректный диапазон генерации образцов (допускается от 1 до 500 за раз).';
    END IF;

    INSERT INTO samples (batch_id, sample_type_id, serial_number, pad_coord)
    SELECT p_batch_id,
           p_sample_type_id,
           TRIM(p_prefix) || '-' || LPAD(gs::TEXT, 3, '0'),
           'PAD-' || gs::TEXT
      FROM generate_series(p_start_num, p_end_num) AS gs
    ON CONFLICT (serial_number) DO NOTHING;

    GET DIAGNOSTICS p_created = ROW_COUNT;
END;
$$;

-- ============================================================================
-- C. ДИСПЕТЧЕРИЗАЦИЯ ИСПЫТАНИЙ И ПАКЕТНЫЙ ПРИЁМ ТЕЛЕМЕТРИИ
-- ============================================================================

CREATE OR REPLACE PROCEDURE pr_start_session(
    p_sample_id      BIGINT,
    p_profile_id     INT,
    p_operator_id    INT,
    p_channel_ids    INT[],
    OUT p_session_id BIGINT,
    p_notes          TEXT DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_sample_status VARCHAR(20);
    v_duration_sec  INT;
    v_locked_count  INT;
    v_offline_dev   TEXT;
    v_busy_info     TEXT;
BEGIN
    IF p_channel_ids IS NULL OR COALESCE(array_length(p_channel_ids, 1), 0) = 0 THEN
        RAISE EXCEPTION 'Не выбрано ни одного измерительного канала стенда для проведения испытания.';
    END IF;

    PERFORM dc.channel_id
      FROM device_channels dc
     WHERE dc.channel_id = ANY(p_channel_ids)
     ORDER BY dc.channel_id
       FOR UPDATE;

    GET DIAGNOSTICS v_locked_count = ROW_COUNT;
    IF v_locked_count < (SELECT COUNT(DISTINCT x) FROM unnest(p_channel_ids) AS x) THEN
        RAISE EXCEPTION 'Один или несколько выбранных каналов не найдены в реестре.';
    END IF;

    SELECT td.real_name || ' (' || td.tango_uri || ')'
      INTO v_offline_dev
      FROM device_channels dc
      JOIN tango_devices td ON td.device_id = dc.device_id
     WHERE dc.channel_id = ANY(p_channel_ids)
       AND td.is_online = FALSE
     LIMIT 1;

    IF v_offline_dev IS NOT NULL THEN
        RAISE EXCEPTION 'Прибор "%" отключён. Запуск испытания невозможен.', v_offline_dev;
    END IF;

    SELECT dc.display_name || ' (занят в активной сессии № ' || ms.session_id || ')'
      INTO v_busy_info
      FROM session_channels sc
      JOIN measurement_sessions ms ON ms.session_id = sc.session_id
      JOIN device_channels dc ON dc.channel_id = sc.channel_id
     WHERE sc.channel_id = ANY(p_channel_ids)
       AND ms.verdict = 'RUNNING'
     LIMIT 1;

    IF v_busy_info IS NOT NULL THEN
        RAISE EXCEPTION 'Конфликт ресурсов стенда: канал %.', v_busy_info;
    END IF;

    SELECT status INTO v_sample_status
      FROM samples
     WHERE sample_id = p_sample_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Образец с ID % не найден.', p_sample_id;
    END IF;
    IF v_sample_status = 'TESTING' THEN
        RAISE EXCEPTION 'Образец № % уже находится в процессе активного испытания.', p_sample_id;
    END IF;
    IF v_sample_status = 'REJECTED' THEN
        RAISE EXCEPTION 'Образец № % ранее забракован и не допускается к повторным испытаниям.', p_sample_id;
    END IF;

    SELECT planned_duration_sec INTO v_duration_sec
      FROM test_profiles
     WHERE profile_id = p_profile_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Профиль испытания с ID % не найден.', p_profile_id;
    END IF;

    UPDATE samples SET status = 'TESTING' WHERE sample_id = p_sample_id;

    INSERT INTO measurement_sessions (
        sample_id, profile_id, operator_id, start_time, planned_end_time, notes
    )
    VALUES (
        p_sample_id,
        p_profile_id,
        p_operator_id,
        NOW(),
        CASE WHEN v_duration_sec IS NOT NULL
             THEN NOW() + make_interval(secs => v_duration_sec)
             ELSE NULL
        END,
        p_notes
    )
    RETURNING session_id INTO p_session_id;

    INSERT INTO session_channels (session_id, channel_id)
    SELECT DISTINCT p_session_id, unnest(p_channel_ids);
END;
$$;

CREATE OR REPLACE PROCEDURE pr_record_telemetry_batch(
    p_session_id      BIGINT,
    p_channel_ids     INT[],
    p_timestamps      TIMESTAMPTZ[],
    p_values          DOUBLE PRECISION[],
    OUT p_inserted    INT,
    OUT p_invalid_cnt INT,
    p_tango_qualities VARCHAR[] DEFAULT NULL
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_min_streak INT;
BEGIN
    SELECT tp.min_bad_streak
      INTO v_min_streak
      FROM measurement_sessions ms
      JOIN test_profiles tp ON tp.profile_id = ms.profile_id
     WHERE ms.session_id = p_session_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Сессия № % не найдена.', p_session_id;
    END IF;

    WITH raw_batch AS (
        SELECT u.channel_id,
               u.ts,
               u.val,
               u.tq,
               dc.noise_floor,
               dc.compliance_limit
          FROM unnest(p_channel_ids, p_timestamps, p_values, p_tango_qualities)
               AS u(channel_id, ts, val, tq)
          JOIN device_channels dc ON dc.channel_id = u.channel_id
    ),
    classified AS (
        SELECT ts,
               p_session_id AS session_id,
               channel_id,
               val AS numeric_value,
               CASE
                   WHEN tq = 'INVALID' THEN 'TANGO_INVALID'
                   WHEN val IS NULL OR val = 'NaN'::DOUBLE PRECISION THEN 'NO_TRIGGER'
                   WHEN compliance_limit IS NOT NULL AND ABS(val) >= compliance_limit THEN 'OVERLOAD'
                   WHEN noise_floor > 0 AND ABS(val) <= noise_floor THEN 'NO_CONTACT'
                   ELSE 'VALID'
               END AS quality_flag
          FROM raw_batch
    ),
    ins AS (
        INSERT INTO telemetry_records (time, session_id, channel_id, numeric_value, quality_flag)
        SELECT ts, session_id, channel_id, numeric_value, quality_flag
          FROM classified
        ON CONFLICT (session_id, channel_id, time) DO NOTHING
        RETURNING channel_id, quality_flag, time
    )
    SELECT COUNT(*)::INT,
           COUNT(*) FILTER (WHERE quality_flag <> 'VALID')::INT
      INTO p_inserted, p_invalid_cnt
      FROM ins;

    IF p_invalid_cnt >= COALESCE(v_min_streak, 5) THEN
        INSERT INTO test_incidents (session_id, channel_id, incident_time, incident_type, severity, details)
        SELECT p_session_id,
               p_channel_ids[1],
               NOW(),
               'CONTACT_LOSS',
               'WARNING',
               FORMAT('В пакете зафиксировано %s недостоверных отсчётов (порог профиля: %s).',
                      p_invalid_cnt, COALESCE(v_min_streak, 5));
    END IF;
END;
$$;

CREATE OR REPLACE PROCEDURE pr_finalize_session(
    p_session_id    BIGINT,
    OUT p_verdict   VARCHAR,
    OUT p_valid_pct DOUBLE PRECISION,
    p_abort         BOOLEAN DEFAULT FALSE
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_sample_id     BIGINT;
    v_max_inv_ratio DOUBLE PRECISION;
    v_total         BIGINT;
    v_valid         BIGINT;
    v_overload      BIGINT;
BEGIN
    SELECT ms.sample_id, tp.max_invalid_ratio
      INTO v_sample_id, v_max_inv_ratio
      FROM measurement_sessions ms
      JOIN test_profiles tp ON tp.profile_id = ms.profile_id
     WHERE ms.session_id = p_session_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Сессия № % не найдена.', p_session_id;
    END IF;

    SELECT COUNT(*),
           COUNT(*) FILTER (WHERE quality_flag = 'VALID'),
           COUNT(*) FILTER (WHERE quality_flag = 'OVERLOAD')
      INTO v_total, v_valid, v_overload
      FROM telemetry_records
     WHERE session_id = p_session_id;

    IF v_total = 0 THEN
        p_valid_pct := 0.0;
    ELSE
        p_valid_pct := ROUND((v_valid::NUMERIC / v_total::NUMERIC) * 100.0, 2)::DOUBLE PRECISION;
    END IF;

    IF p_abort THEN
        p_verdict := 'ABORTED';
    ELSIF v_overload > 0 THEN
        p_verdict := 'OVERLOAD';
    ELSIF v_total = 0 OR ((v_total - v_valid)::DOUBLE PRECISION / v_total::DOUBLE PRECISION) > v_max_inv_ratio THEN
        p_verdict := 'CONTACT_FAIL';
    ELSE
        p_verdict := 'PASSED';
    END IF;

    UPDATE measurement_sessions
       SET end_time = NOW(),
           verdict  = p_verdict
     WHERE session_id = p_session_id;

    UPDATE samples
       SET status = CASE
                        WHEN p_verdict = 'PASSED' THEN 'PASSED'
                        WHEN p_verdict IN ('CONTACT_FAIL', 'OVERLOAD') THEN 'REJECTED'
                        ELSE 'READY'
                    END
     WHERE sample_id = v_sample_id;
END;
$$;

CREATE OR REPLACE FUNCTION fn_get_downsampled_telemetry(
    p_session_id BIGINT,
    p_channel_id INT,
    p_bucket     INTERVAL DEFAULT INTERVAL '1 second'
)
RETURNS TABLE (
    bucket_time TIMESTAMPTZ,
    avg_val     DOUBLE PRECISION,
    min_val     DOUBLE PRECISION,
    max_val     DOUBLE PRECISION,
    valid_share DOUBLE PRECISION
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT time_bucket(p_bucket, time) AS bucket_time,
           AVG(numeric_value) AS avg_val,
           MIN(numeric_value) AS min_val,
           MAX(numeric_value) AS max_val,
           ROUND(
               COUNT(*) FILTER (WHERE quality_flag = 'VALID')::NUMERIC / NULLIF(COUNT(*), 0) * 100,
               1
           )::DOUBLE PRECISION AS valid_share
      FROM telemetry_records
     WHERE session_id = p_session_id
       AND channel_id = p_channel_id
     GROUP BY bucket_time
     ORDER BY bucket_time;
$$;