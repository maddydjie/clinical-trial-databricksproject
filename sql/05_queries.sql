-- =====================================================================
-- 05_queries.sql : analysis, data quality and governance queries
-- Expected results (from tests/local_test.py on the same CSVs) are in
-- the comments. Run one query at a time in the SQL editor.
-- =====================================================================

USE CATALOG workspace;

-- ---------------------------------------------------------------------
-- ANALYSIS
-- ---------------------------------------------------------------------

-- Q1. Clinical operations: enrollment funnel by site, latest starters first
SELECT d.site_id, f.subjects_screened, f.subjects_screen_failed, f.subjects_enrolled,
       f.subjects_completed, f.subjects_discontinued,
       f.first_subject_in_date, f.last_subject_in_date, f.last_subject_out_date
FROM gold.fact_site_enrollment f
JOIN gold.dim_site d ON d.site_sk = f.site_sk
ORDER BY f.first_subject_in_date DESC;

-- Q2. Safety: share of treated subjects with >= 1 TEAE, by actual arm
SELECT actual_arm,
       COUNT(*) FILTER (WHERE is_treated)                         AS subjects_treated,
       COUNT(*) FILTER (WHERE is_treated AND has_teae)            AS subjects_with_teae,
       ROUND(100.0 * COUNT(*) FILTER (WHERE is_treated AND has_teae)
             / NULLIF(COUNT(*) FILTER (WHERE is_treated), 0), 1)  AS pct_with_teae
FROM gold.dim_subject
WHERE is_treated
GROUP BY actual_arm
ORDER BY actual_arm;

-- Q3. Safety: top 10 TEAE preferred terms by number of subjects.
--     'records' counts AE records; one event can span several records.
SELECT m.meddra_system_organ_class, m.meddra_preferred_term,
       COUNT(DISTINCT f.subject_sk) AS subjects, SUM(f.ae_count) AS records
FROM gold.fact_adverse_event f
JOIN gold.dim_meddra_term m ON m.meddra_sk = f.meddra_sk
WHERE f.is_treatment_emergent
GROUP BY ALL
ORDER BY subjects DESC, records DESC
LIMIT 10;

-- Q4. Safety: serious TEAEs by SOC and actual arm
SELECT m.meddra_system_organ_class, s.actual_arm, SUM(f.ae_count) AS serious_teaes
FROM gold.fact_adverse_event f
JOIN gold.dim_meddra_term m ON m.meddra_sk = f.meddra_sk
JOIN gold.dim_subject s     ON s.subject_sk = f.subject_sk
WHERE f.is_serious AND f.is_treatment_emergent
GROUP BY ALL
ORDER BY serious_teaes DESC;

-- Q5. Lifecycle: final disposition and reason
SELECT disposition_status, disposition_reason, COUNT(*) AS subjects
FROM gold.dim_subject
GROUP BY ALL
ORDER BY subjects DESC;

-- Q6. Window function: days from first dose to each subject's first
--     TEAE (complete dates only)
WITH ranked AS (
  SELECT subject_sk, days_from_first_dose,
         ROW_NUMBER() OVER (PARTITION BY subject_sk ORDER BY start_date_imputed, ae_sequence) AS rn
  FROM gold.fact_adverse_event
  WHERE is_treatment_emergent AND days_from_first_dose IS NOT NULL
)
SELECT COUNT(*) AS subjects, ROUND(AVG(days_from_first_dose), 1) AS avg_days_to_first_teae,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY days_from_first_dose) AS median_days
FROM ranked WHERE rn = 1;

-- Q7. Platinum: the same TEAE metric through the metric view
SELECT actual_arm,
       MEASURE(subjects_treated)               AS subjects_treated,
       MEASURE(pct_treated_subjects_with_teae) AS pct_with_teae
FROM platinum.trial_metrics
GROUP BY ALL
ORDER BY actual_arm;

-- Q8. Platinum: enrollment per site, and the study-level average
SELECT site_id, MEASURE(subjects_enrolled) AS subjects_enrolled
FROM platinum.trial_metrics GROUP BY ALL ORDER BY subjects_enrolled DESC;
SELECT MEASURE(subjects_enrolled) AS subjects_enrolled,
       MEASURE(avg_enrolled_per_active_site) AS avg_enrolled_per_active_site
FROM platinum.trial_metrics;

-- Q9. Silver+: one enterprise subject, all source-system IDs
--     (CTMS and SAFETY IDs are SYNTHETIC)
WITH one_subject AS (
  SELECT MIN(enterprise_subject_id) AS enterprise_subject_id
  FROM silver_plus.subject_enterprise_xref WHERE source_system = 'SAFETY'
)
SELECT x.enterprise_subject_id, x.source_system, x.source_subject_id, x.is_synthetic
FROM silver_plus.subject_enterprise_xref x
JOIN one_subject o ON o.enterprise_subject_id = x.enterprise_subject_id
ORDER BY x.source_system;

-- ---------------------------------------------------------------------
-- DATA QUALITY (all should return 0 rows unless stated)
-- PK/FK are informational in Unity Catalog, so these queries ARE the
-- enforcement for uniqueness and orphans.
-- ---------------------------------------------------------------------

-- DQ1. Natural-key uniqueness in silver
SELECT 'subject' AS tbl, usubjid AS natural_key, COUNT(*) AS n FROM silver.subject GROUP BY usubjid HAVING COUNT(*) > 1
UNION ALL
SELECT 'adverse_event', concat(usubjid, '/', CAST(ae_sequence AS STRING)), COUNT(*) FROM silver.adverse_event GROUP BY usubjid, ae_sequence HAVING COUNT(*) > 1
UNION ALL
SELECT 'visit', concat(usubjid, '/', CAST(visit_number AS STRING), '/', CAST(visit_start_date AS STRING)), COUNT(*) FROM silver.visit GROUP BY usubjid, visit_number, visit_start_date HAVING COUNT(*) > 1;

-- DQ2. Visit number repeated for a subject (expected: 1 row,
--      01-711-1143 visit 9.20 on two dates - why the visit key includes the date)
SELECT usubjid, visit_number, COUNT(*) AS n
FROM silver.visit GROUP BY usubjid, visit_number HAVING COUNT(*) > 1;

-- DQ3. Orphan AEs (no matching subject)
SELECT ae.ae_sk FROM silver.adverse_event ae
LEFT JOIN silver.subject s ON s.subject_sk = ae.subject_sk
WHERE s.subject_sk IS NULL;

-- DQ4. AE end before start (the CHECK constraint already prevents this)
SELECT ae_sk, start_date, end_date FROM silver.adverse_event WHERE end_date < start_date;

-- DQ5. Partial AE start dates by precision (expected: DAY 1165, MONTH 15, YEAR 11)
SELECT start_date_precision, COUNT(*) AS n FROM silver.adverse_event GROUP BY ALL ORDER BY n DESC;

-- DQ7. One event recorded in several AE records (same subject, PT, start
--      and end date). Expected: 295 groups covering 604 records. Not an
--      error: the event was re-captured as outcome/severity changed.
SELECT COUNT(*) AS groups, SUM(n) AS records
FROM (SELECT usubjid, meddra_preferred_term, start_date_original, end_date_original, COUNT(*) AS n
      FROM silver.adverse_event GROUP BY ALL HAVING COUNT(*) > 1);

-- DQ8. Source study day inconsistent with the dates (expected: 1 row,
--      01-716-1063 AESEQ 1: starts on the first-dose day, so study day
--      should be 1, but source AESTDY = 366)
SELECT ae.usubjid, ae.ae_sequence, ae.start_date, s.reference_start_date, ae.start_study_day
FROM silver.adverse_event ae JOIN silver.subject s USING (subject_sk)
WHERE ae.start_date IS NOT NULL
  AND ae.start_study_day <> CASE WHEN ae.start_date >= s.reference_start_date
                                 THEN datediff(ae.start_date, s.reference_start_date) + 1
                                 ELSE datediff(ae.start_date, s.reference_start_date) END;

-- DQ6. Rows the bronze CSV parser could not fit (expected: 0).
--      Only if bronze.ds has a _rescued_data column (DESCRIBE bronze.ds).
SELECT COUNT(*) AS rescued_rows FROM bronze.ds WHERE _rescued_data IS NOT NULL;

-- ---------------------------------------------------------------------
-- GOVERNANCE: what Unity Catalog knows about the model
-- ---------------------------------------------------------------------

-- G1. Declared PK / FK constraints
SELECT table_schema, table_name, constraint_name, constraint_type
FROM workspace.information_schema.table_constraints
WHERE table_schema IN ('silver', 'silver_plus', 'gold')
ORDER BY table_schema, table_name, constraint_type;

-- G2. Tags on tables and columns
SELECT schema_name, table_name, tag_name, tag_value
FROM workspace.information_schema.table_tags
WHERE schema_name IN ('silver', 'silver_plus', 'gold') ORDER BY ALL;
SELECT schema_name, table_name, column_name, tag_name, tag_value
FROM workspace.information_schema.column_tags
WHERE schema_name IN ('silver', 'silver_plus', 'gold') ORDER BY ALL;

-- G3. Delta time travel: the subject table as first written
DESCRIBE HISTORY silver.subject;
SELECT COUNT(*) FROM silver.subject VERSION AS OF 0;
