-- 1. Триггер защиты завершённых сессий от дозаписи «хвостов» телеметрии
CREATE OR REPLACE FUNCTION fn_tr_check_session_active()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
DECLARE
    v_verdict VARCHAR(20);
    v_end_time TIMESTAMPTZ;
BEGIN
    SELECT verdict, end_time
      INTO v_verdict, v_end_time
      FROM measurement_sessions
     WHERE session_id = NEW.session_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Сессия испытания № % не найдена в базе данных.', NEW.session_id;
    END IF;

    IF v_verdict <> 'RUNNING' OR v_end_time IS NOT NULL THEN
        RAISE EXCEPTION 'Запись телеметрии запрещена: сессия № % уже завершена со статусом "%".',
            NEW.session_id, v_verdict;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER tr_check_session_active
    BEFORE INSERT ON telemetry_records
    FOR EACH ROW
    EXECUTE FUNCTION fn_tr_check_session_active();


-- 2. Универсальный триггер сквозного аудита DML-операций
CREATE OR REPLACE FUNCTION fn_tr_audit_mutations()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_pk_col    TEXT := TG_ARGV[0];
    v_user_id   INT;
    v_record_id BIGINT;
    v_old       JSONB := NULL;
    v_new       JSONB := NULL;
BEGIN
    BEGIN
        v_user_id := NULLIF(current_setting('app.current_user_id', true), '')::INT;
    EXCEPTION WHEN OTHERS THEN
        v_user_id := NULL;
    END;

    IF TG_OP = 'DELETE' THEN
        v_old := to_jsonb(OLD);
        v_record_id := (v_old ->> v_pk_col)::BIGINT;
    ELSIF TG_OP = 'INSERT' THEN
        v_new := to_jsonb(NEW);
        v_record_id := (v_new ->> v_pk_col)::BIGINT;
    ELSE
        v_old := to_jsonb(OLD);
        v_new := to_jsonb(NEW);
        v_record_id := (v_new ->> v_pk_col)::BIGINT;
    END IF;

    INSERT INTO audit_log (op_time, op_type, table_name, record_id, user_id, old_data, new_data)
    VALUES (NOW(), TG_OP, TG_TABLE_NAME, v_record_id, v_user_id, v_old, v_new);

    RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE TRIGGER tr_audit_tango_devices
    AFTER INSERT OR UPDATE OR DELETE ON tango_devices
    FOR EACH ROW EXECUTE FUNCTION fn_tr_audit_mutations('device_id');

CREATE TRIGGER tr_audit_device_channels
    AFTER INSERT OR UPDATE OR DELETE ON device_channels
    FOR EACH ROW EXECUTE FUNCTION fn_tr_audit_mutations('channel_id');

CREATE TRIGGER tr_audit_test_profiles
    AFTER INSERT OR UPDATE OR DELETE ON test_profiles
    FOR EACH ROW EXECUTE FUNCTION fn_tr_audit_mutations('profile_id');

CREATE TRIGGER tr_audit_samples
    AFTER INSERT OR UPDATE OR DELETE ON samples
    FOR EACH ROW EXECUTE FUNCTION fn_tr_audit_mutations('sample_id');