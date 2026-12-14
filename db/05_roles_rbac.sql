DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'role_operator') THEN
        CREATE ROLE role_operator NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'role_metrologist') THEN
        CREATE ROLE role_metrologist NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'role_analyst') THEN
        CREATE ROLE role_analyst NOLOGIN;
    END IF;
END
$$;

-- Запрещаем прямую модификацию таблиц в обход хранимых процедур
REVOKE INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public FROM role_operator, role_metrologist, role_analyst;

-- Права на чтение справочников и представлений
GRANT SELECT ON device_types, tango_devices, device_channels, sample_types, batches, samples,
                test_profiles, measurement_sessions, session_channels, telemetry_records, test_incidents,
                vw_session_iv_curve, vw_channel_reliability, vw_batch_verdict_summary,
                vw_sample_resistance_stats
   TO role_operator, role_metrologist, role_analyst;

GRANT SELECT ON audit_log, app_users TO role_metrologist;

GRANT EXECUTE ON PROCEDURE pr_create_sample, pr_generate_sample_batch,
                           pr_start_session, pr_record_telemetry_batch, pr_finalize_session
   TO role_operator;

GRANT EXECUTE ON PROCEDURE pr_register_device, pr_update_device, pr_delete_device, pr_upsert_channel
   TO role_metrologist;

GRANT EXECUTE ON PROCEDURE pr_start_session(BIGINT, INT, INT, INT[], TEXT, BIGINT)
   TO role_operator;

GRANT EXECUTE ON FUNCTION fn_get_downsampled_telemetry(BIGINT, INT, INTERVAL)
   TO role_operator, role_metrologist, role_analyst;