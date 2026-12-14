INSERT INTO app_users (username, password_hash, full_name, role) VALUES
    ('operator1',   'demo_hash_op',    'Иванов Алексей Петрович',      'role_operator'),
    ('metrologist', 'demo_hash_metro', 'Смирнова Елена Викторовна',    'role_metrologist'),
    ('analyst1',    'demo_hash_an',    'Стецкий Святослав Николаевич', 'role_analyst');

INSERT INTO device_types (type_name, protocol, description) VALUES
    ('Источник-измеритель (SMU)',       'SCPI',        'Прецизионный источник напряжения/тока и измеритель ВАХ'),
    ('Цифровой мультиметр',             'SCPI',        'Высокоточный вольтметр/амперметр постоянного тока'),
    ('Цифровой осциллограф',            'TANGO_EVENT', 'Многоканальный осциллограф с триггерной синхронизацией'),
    ('Программируемый источник питания', 'SCPI',       'Одноканальный или многоканальный лабораторный источник питания');

-- Регистрация приборов и каналов через наши процедуры
DO $$
DECLARE
    v_dev1 INT;
    v_dev2 INT;
    v_dev_ngi INT;
    v_dev_gwi INT;
    v_ch_u INT;
    v_ch_i INT;
    v_ch_vpp INT;
    v_ch_ngi1_u INT;
    v_ch_ngi1_i INT;
    v_ch_ngi2_u INT;
    v_ch_ngi2_i INT;
    v_ch_ngi3_u INT;
    v_ch_ngi3_i INT;
    v_ch_gwi_u INT;
    v_ch_gwi_i INT;
    v_batch INT;
    v_cnt INT;
    v_sess1 BIGINT;
    v_sess2 BIGINT;
    v_ins INT;
    v_inv INT;
    v_verd VARCHAR;
    v_pct DOUBLE PRECISION;
BEGIN
    CALL pr_register_device(1, 'stand1/smu/keithley_01', 'Основной SMU стенда №1', 'Keithley 2450', 'SN-2450-881', 'ИНВ-101', '192.168.10.11', 5025, 'Снятие статических ВАХ', v_dev1);
    CALL pr_register_device(3, 'stand1/scope/rigol_01',  'Осциллограф контроля импульсов', 'Rigol MSO5074', NULL, 'ИНВ-102', '192.168.10.12', 5555, 'Без *IDN?, привязан по IP/Tango', v_dev2);
    CALL pr_register_device(4, 'stand1/psu/ngi_01',      '3-канальный источник питания NGI', 'NGI N3413E', 'SN-NGI-301', 'ИНВ-103', '192.168.10.13', 5025, 'Многоканальный ИП с переключением контекста INST:NSEL', v_dev_ngi);
    CALL pr_register_device(4, 'stand1/psu/gw_instek_01', '1-канальный источник питания GW Instek', 'GW Instek GPP-1326', 'SN-GWI-104', 'ИНВ-104', '192.168.10.14', 5025, 'Одноканальный ИП без переключения каналов', v_dev_gwi);

    -- Каналы Keithley 2450
    CALL pr_upsert_channel(
        v_dev1, 'voltage', 'Напряжение SMU, В', 'V', 0.001, 40.0, 1,
        '{"select": null, "enable": "OUTP ON", "disable": "OUTP OFF", "set_v": "SOUR:VOLT {v:.4f}", "meas": "MEAS:VOLT?"}'::jsonb,
        v_ch_u
    );
    CALL pr_upsert_channel(
        v_dev1, 'current', 'Ток образца, А', 'A', 1e-6, 0.5, 1,
        '{"select": null, "enable": "OUTP ON", "disable": "OUTP OFF", "meas": "MEAS:CURR?"}'::jsonb,
        v_ch_i
    );

    -- Канал осциллографа Rigol
    CALL pr_upsert_channel(
        v_dev2, 'ch1_vpp', 'Амплитуда импульса, В', 'V', 0.01, 20.0, 1,
        '{"select": null, "meas": "MEAS:ITEM? VPP,CHAN1"}'::jsonb,
        v_ch_vpp
    );

    -- 3-канальный NGI (каналы 1, 2, 3 с переключением INST:NSEL <n>)
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch1_voltage', 'Напряжение CH1 (NGI), В', 'V', 0.001, 30.0, 1,
        '{"select": "INST:NSEL 1", "enable": "OUTP ON", "disable": "OUTP OFF", "set_v": "VOLT {v:.3f}", "meas": "MEAS:VOLT?"}'::jsonb,
        v_ch_ngi1_u
    );
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch1_current', 'Ток CH1 (NGI), А', 'A', 1e-6, 3.0, 1,
        '{"select": "INST:NSEL 1", "enable": "OUTP ON", "disable": "OUTP OFF", "meas": "MEAS:CURR?"}'::jsonb,
        v_ch_ngi1_i
    );
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch2_voltage', 'Напряжение CH2 (NGI), В', 'V', 0.001, 30.0, 2,
        '{"select": "INST:NSEL 2", "enable": "OUTP ON", "disable": "OUTP OFF", "set_v": "VOLT {v:.3f}", "meas": "MEAS:VOLT?"}'::jsonb,
        v_ch_ngi2_u
    );
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch2_current', 'Ток CH2 (NGI), А', 'A', 1e-6, 3.0, 2,
        '{"select": "INST:NSEL 2", "enable": "OUTP ON", "disable": "OUTP OFF", "meas": "MEAS:CURR?"}'::jsonb,
        v_ch_ngi2_i
    );
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch3_voltage', 'Напряжение CH3 (NGI), В', 'V', 0.001, 6.0, 3,
        '{"select": "INST:NSEL 3", "enable": "OUTP ON", "disable": "OUTP OFF", "set_v": "VOLT {v:.3f}", "meas": "MEAS:VOLT?"}'::jsonb,
        v_ch_ngi3_u
    );
    CALL pr_upsert_channel(
        v_dev_ngi, 'ch3_current', 'Ток CH3 (NGI), А', 'A', 1e-6, 3.0, 3,
        '{"select": "INST:NSEL 3", "enable": "OUTP ON", "disable": "OUTP OFF", "meas": "MEAS:CURR?"}'::jsonb,
        v_ch_ngi3_i
    );

    -- 1-канальный GW Instek (без команды select)
    CALL pr_upsert_channel(
        v_dev_gwi, 'voltage', 'Напряжение GW Instek, В', 'V', 0.001, 30.0, 1,
        '{"select": null, "enable": "OUTP 1", "disable": "OUTP 0", "set_v": "VSET1:{v:.3f}", "meas": "VOUT1?"}'::jsonb,
        v_ch_gwi_u
    );
    CALL pr_upsert_channel(
        v_dev_gwi, 'current', 'Ток GW Instek, А', 'A', 1e-6, 3.0, 1,
        '{"select": null, "enable": "OUTP 1", "disable": "OUTP 0", "meas": "IOUT1?"}'::jsonb,
        v_ch_gwi_i
    );

    INSERT INTO sample_types (type_name, expected_iv_model, description) VALUES
        ('Диод Шоттки КД213', 'DIODE',  'Кремниевый барьерный диод'),
        ('Тензорезистор 1 кОм', 'LINEAR', 'Линейный измерительный элемент');

    INSERT INTO batches (batch_code, wafer_material, responsible_id)
    VALUES ('WAFER-2026-01', 'Кремний КЭФ-4.5', 2)
    RETURNING batch_id INTO v_batch;

    CALL pr_generate_sample_batch(v_batch, 1, 'KD213', 1, 5, v_cnt);
    CALL pr_generate_sample_batch(v_batch, 2, 'TENZO', 1, 3, v_cnt);

    INSERT INTO test_profiles (
        sample_type_id, profile_name, planned_duration_sec, sample_rate_hz,
        stimulus_params, timeout_ms, max_invalid_ratio, min_bad_streak
    ) VALUES
        (
            1,
            'Прямая ВАХ диода (0..1.2 В, 3 с)',
            3,
            20.0,
            '{"mode": "sweep", "v_start": 0.0, "v_stop": 1.2}'::jsonb,
            500,
            0.20,
            4
        ),
        (
            2,
            'Нагрузочный тест тензорезистора (5 с, 10 Гц)',
            5,
            10.0,
            '{"mode": "sweep", "v_start": 0.5, "v_stop": 5.0}'::jsonb,
            1000,
            0.20,
            5
        );

    -- Сессия 1: успешный прогон (PASSED)
    CALL pr_start_session(1, 1, 1, ARRAY[v_ch_u, v_ch_i], 'Штатная проверка образца KD213-001', v_sess1);
    CALL pr_record_telemetry_batch(
        v_sess1,
        ARRAY[v_ch_u, v_ch_i, v_ch_u, v_ch_i, v_ch_u, v_ch_i],
        ARRAY[NOW() - INTERVAL '3 sec', NOW() - INTERVAL '3 sec',
              NOW() - INTERVAL '2 sec', NOW() - INTERVAL '2 sec',
              NOW() - INTERVAL '1 sec', NOW() - INTERVAL '1 sec'],
        ARRAY[0.2, 0.0012, 0.5, 0.015, 0.8, 0.145],
        NULL, v_ins, v_inv
    );
    CALL pr_finalize_session(v_sess1, FALSE, v_verd, v_pct);

    -- Сессия 2: имитация отхода щупа (CONTACT_FAIL)
    CALL pr_start_session(2, 1, 1, ARRAY[v_ch_i], 'Проверка при ослабленном прижиме щупа', v_sess2);
    CALL pr_record_telemetry_batch(
        v_sess2,
        ARRAY[v_ch_i, v_ch_i, v_ch_i, v_ch_i, v_ch_i],
        ARRAY[NOW() - INTERVAL '5 sec', NOW() - INTERVAL '4 sec',
              NOW() - INTERVAL '3 sec', NOW() - INTERVAL '2 sec', NOW() - INTERVAL '1 sec'],
        ARRAY[2e-7, 1e-7, 3e-7, 1.5e-7, 2.5e-7], -- ниже noise_floor (1e-6) -> NO_CONTACT
        NULL, v_ins, v_inv
    );
    CALL pr_finalize_session(v_sess2, FALSE, v_verd, v_pct);
END
$$;
