USE CATALOG workspace;

-- Q1. Clinical operations: enrollment by site, slowest-starting sites first
SELECT d.site_id, f.subjects_enrolled, f.first_subject_in_date, f.last_subject_in_date
FROM gold.fact_site_enrollment f
JOIN gold.dim_site d ON d.site_sk = f.site_sk
ORDER BY f.first_subject_in_date DESC;

-- Q2. Safety: treatment-emergent serious AEs by system organ class and arm
SELECT m.meddra_system_organ_class, s.actual_arm, COUNT(*) AS serious_teaes
FROM gold.fact_adverse_event f
JOIN gold.dim_meddra_term m ON m.meddra_sk = f.meddra_sk
JOIN gold.dim_subject s     ON s.subject_sk = f.subject_sk
WHERE f.is_serious AND f.is_treatment_emergent
GROUP BY m.meddra_system_organ_class, s.actual_arm
ORDER BY serious_teaes DESC;

-- Q3. Safety: share of subjects with at least one treatment-emergent AE, by arm
SELECT s.actual_arm,
       COUNT(DISTINCT s.subject_sk)                                           AS subjects,
       COUNT(DISTINCT CASE WHEN f.is_treatment_emergent THEN f.subject_sk END) AS subjects_with_teae,
       ROUND(100.0 * COUNT(DISTINCT CASE WHEN f.is_treatment_emergent THEN f.subject_sk END)
             / COUNT(DISTINCT s.subject_sk), 1)                               AS pct_with_teae
FROM gold.dim_subject s
LEFT JOIN gold.fact_adverse_event f ON f.subject_sk = s.subject_sk
GROUP BY s.actual_arm;

-- Q4. Data quality: AEs whose end date is before the start date (should return 0 rows)
SELECT ae_sk, subject_sk, start_date, end_date
FROM silver.adverse_event
WHERE end_date < start_date;

-- Q5. Data quality: duplicate visits for the same subject and visit number
SELECT subject_sk, visit_number, COUNT(*) AS n
FROM silver.visit
GROUP BY subject_sk, visit_number
HAVING COUNT(*) > 1;

-- Q6. Data quality: orphan AEs with no matching subject (foreign keys are not enforced)
SELECT ae.ae_sk
FROM silver.adverse_event ae
LEFT JOIN silver.subject s ON s.subject_sk = ae.subject_sk
WHERE s.subject_sk IS NULL;

-- Q7. Data quality: how many AE start dates were partial and imputed
SELECT start_date_partial_flag, COUNT(*) AS n
FROM silver.adverse_event
GROUP BY start_date_partial_flag;

-- Q8. Lifecycle: subject disposition (completed vs. discontinued and why)
SELECT status, COUNT(*) AS subjects
FROM silver.subject_status_history
WHERE event_category = 'DISPOSITION EVENT'
GROUP BY status
ORDER BY subjects DESC;

-- Q9. Window function: time from first dose to each subject's first treatment-emergent AE
WITH ranked AS (
  SELECT subject_sk, days_from_first_dose,
         ROW_NUMBER() OVER (PARTITION BY subject_sk ORDER BY start_date) AS rn
  FROM gold.fact_adverse_event
  WHERE is_treatment_emergent
)
SELECT ROUND(AVG(days_from_first_dose), 1) AS avg_days_to_first_teae
FROM ranked WHERE rn = 1;

-- Q10. Time travel: see the subject table as it was at its first version
SELECT COUNT(*) FROM silver.subject VERSION AS OF 0;
