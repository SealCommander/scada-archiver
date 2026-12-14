-- 1. Данные для ВАХ (Scatter Plot: JOIN каналов напряжения и тока по времени в сессии)
CREATE OR REPLACE VIEW vw_session_iv_curve AS
SELECT u.session_id,
       u.time,
       u.numeric_value AS voltage_v,
       i.numeric_value AS current_a,
       CASE
           WHEN u.quality_flag = 'VALID' AND i.quality_flag = 'VALID' THEN 'VALID'
           WHEN u.quality_flag = 'OVERLOAD' OR i.quality_flag = 'OVERLOAD' THEN 'OVERLOAD'
           ELSE 'NO_CONTACT'
       END AS point_status
  FROM telemetry_records u
  JOIN device_channels dcu ON dcu.channel_id = u.channel_id AND dcu.unit = 'V'
  JOIN telemetry_records i ON i.session_id = u.session_id AND i.time = u.time
  JOIN device_channels dci ON dci.channel_id = i.channel_id AND dci.unit = 'A';

-- 2. Рейтинг надёжности каналов и приборов (Bar Chart)
CREATE OR REPLACE VIEW vw_channel_reliability AS
SELECT td.device_id,
       td.real_name AS device_name,
       td.tango_uri,
       dc.channel_id,
       dc.display_name AS channel_name,
       COUNT(tr.time) AS total_points,
       COUNT(tr.time) FILTER (WHERE tr.quality_flag = 'NO_CONTACT') AS no_contact_points,
       COUNT(tr.time) FILTER (WHERE tr.quality_flag = 'OVERLOAD') AS overload_points,
       COUNT(tr.time) FILTER (WHERE tr.quality_flag <> 'VALID') AS total_bad_points
  FROM device_channels dc
  JOIN tango_devices td ON td.device_id = dc.device_id
  LEFT JOIN telemetry_records tr ON tr.channel_id = dc.channel_id
 GROUP BY td.device_id, td.real_name, td.tango_uri, dc.channel_id, dc.display_name
 ORDER BY total_bad_points DESC;

-- 3. Структура итогов испытаний по партиям (Pie Chart)
CREATE OR REPLACE VIEW vw_batch_verdict_summary AS
SELECT b.batch_id,
       b.batch_code,
       ms.verdict,
       COUNT(ms.session_id) AS session_count,
       ROUND(
           COUNT(ms.session_id)::NUMERIC * 100.0
           / NULLIF(SUM(COUNT(ms.session_id)) OVER (PARTITION BY b.batch_id), 0),
           1
       ) AS share_percent
  FROM batches b
  JOIN samples s ON s.batch_id = b.batch_id
  JOIN measurement_sessions ms ON ms.sample_id = s.sample_id
 WHERE ms.verdict <> 'RUNNING'
 GROUP BY b.batch_id, b.batch_code, ms.verdict;

-- 4. Расчёт дифференциального сопротивления с оконной функцией LAG (для Histogram)
CREATE OR REPLACE VIEW vw_sample_resistance_stats AS
WITH iv_deltas AS (
    SELECT session_id,
           voltage_v,
           current_a,
           voltage_v - LAG(voltage_v) OVER (PARTITION BY session_id ORDER BY time) AS du,
           current_a - LAG(current_a) OVER (PARTITION BY session_id ORDER BY time) AS di
      FROM vw_session_iv_curve
     WHERE point_status = 'VALID'
)
SELECT s.sample_id,
       s.serial_number,
       b.batch_code,
       ms.session_id,
       ROUND(AVG(ABS(du / NULLIF(di, 0)))::NUMERIC, 2) AS avg_diff_resistance_ohm
  FROM iv_deltas d
  JOIN measurement_sessions ms ON ms.session_id = d.session_id
  JOIN samples s ON s.sample_id = ms.sample_id
  JOIN batches b ON b.batch_id = s.batch_id
 WHERE d.di IS NOT NULL AND ABS(d.di) > 1e-9
 GROUP BY s.sample_id, s.serial_number, b.batch_code, ms.session_id;