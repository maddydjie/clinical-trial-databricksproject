-- =====================================================================
-- 03_gold.sql : star schema data products
--
--   dim_site              one row per site
--   dim_subject           one row per subject (+ subject-level flags)
--   dim_meddra_term       one row per MedDRA preferred term within SOC
--   fact_adverse_event    grain: one row per SDTM AE record (transaction fact)
--   fact_site_enrollment  grain: one row per site (accumulating snapshot)
--
-- Build order matters: dim_subject.has_teae is derived from
-- fact_adverse_event, so the AE fact is built before dim_subject.
-- =====================================================================

USE CATALOG workspace;

DROP TABLE IF EXISTS gold.fact_adverse_event;
DROP TABLE IF EXISTS gold.fact_site_enrollment;
DROP TABLE IF EXISTS gold.dim_subject;
DROP TABLE IF EXISTS gold.dim_meddra_term;
DROP TABLE IF EXISTS gold.dim_site;

-- ---------------------------------------------------------------------
-- dim_site
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gold.dim_site
COMMENT 'Site dimension: one row per study site'
AS
SELECT site_sk, study_id, site_id, country_code
FROM silver.site;

-- ---------------------------------------------------------------------
-- dim_meddra_term
-- Grain = preferred term within system organ class. LLT is NOT part of
-- this dimension because one PT has several LLTs (50 PTs in this data),
-- which would break the grain. The LLT stays on silver.adverse_event.
-- Verified: each PT + SOC has exactly one HLT and HLGT in this data.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gold.dim_meddra_term
COMMENT 'MedDRA dimension: one row per preferred term within system organ class (PT -> HLT -> HLGT -> SOC). HLT/HLGT are placeholder labels in this public pilot'
AS
SELECT DISTINCT
  xxhash64(meddra_preferred_term, meddra_system_organ_class) AS meddra_sk,
  meddra_preferred_term,
  meddra_high_level_term,
  meddra_high_level_group_term,
  meddra_system_organ_class
FROM silver.adverse_event;

-- ---------------------------------------------------------------------
-- fact_adverse_event : one row per SDTM AE record
-- Note: the same event can appear in several records (same AESPID, start
-- and end date, captured at different visits as outcome/severity
-- changed): 1,191 records, about 882 distinct events. Subject counts are
-- unaffected. SUM(ae_count) counts records, not distinct events.
--
-- Treatment-emergent (TEAE) rule used here:
--   AE starts on or after the subject's first dose date. No upper window
--   after last dose is applied (simplification, stated in README).
-- Partial start dates are compared at the precision actually known, and
-- resolved conservatively (counted as treatment-emergent when it cannot
-- be ruled out):
--   DAY    start_date >= first dose date
--   MONTH  start year-month >= first-dose year-month
--   YEAR   start year >= first-dose year
--   missing start date -> TRUE for dosed subjects (0 rows in this data)
--   never dosed (screen failure) -> FALSE
-- days_from_first_dose is only filled for complete dates, so imputed
-- dates never create a misleading day count.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gold.fact_adverse_event
COMMENT 'AE fact, grain = one row per SDTM AE record (an event can span several records). Includes treatment-emergent flag (start on/after first dose, partial dates resolved conservatively)'
AS
SELECT
  ae.ae_sk,
  ae.subject_sk,
  s.site_sk,
  xxhash64(ae.meddra_preferred_term, ae.meddra_system_organ_class) AS meddra_sk,
  ae.usubjid,
  ae.ae_sequence,
  ae.meddra_lowest_level_term,
  ae.start_date_imputed,
  ae.start_date_precision,
  ae.start_date_partial_flag,
  ae.end_date,
  ae.severity,
  ae.is_serious,
  ae.relationship_to_drug,
  ae.outcome,
  CASE
    WHEN s.first_exposure_date IS NULL       THEN FALSE
    WHEN ae.start_date_imputed IS NULL       THEN TRUE
    WHEN ae.start_date_precision = 'DAY'     THEN ae.start_date >= s.first_exposure_date
    WHEN ae.start_date_precision = 'MONTH'   THEN year(ae.start_date_imputed) * 100 + month(ae.start_date_imputed)
                                                  >= year(s.first_exposure_date) * 100 + month(s.first_exposure_date)
    WHEN ae.start_date_precision = 'YEAR'    THEN year(ae.start_date_imputed) >= year(s.first_exposure_date)
    ELSE TRUE
  END                                                              AS is_treatment_emergent,
  CASE WHEN ae.start_date_precision = 'DAY'
       THEN datediff(ae.start_date, s.first_exposure_date) END     AS days_from_first_dose,
  1                                                                AS ae_count
FROM silver.adverse_event ae
JOIN silver.subject s ON s.subject_sk = ae.subject_sk;

-- ---------------------------------------------------------------------
-- dim_subject : one row per subject, with subject-level flags
-- (comparable to a subject-level analysis table). Safety population here
-- = subjects with a first dose date (is_treated).
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gold.dim_subject
COMMENT 'Subject dimension: one row per subject (incl. screen failures) with enrollment, treatment, disposition and TEAE flags'
AS
WITH teae AS (
  SELECT subject_sk,
         MAX(CASE WHEN is_treatment_emergent THEN 1 ELSE 0 END) = 1                 AS has_teae,
         MAX(CASE WHEN is_treatment_emergent AND is_serious THEN 1 ELSE 0 END) = 1  AS has_serious_teae
  FROM gold.fact_adverse_event
  GROUP BY subject_sk
),
final_status AS (
  SELECT subject_sk, lifecycle_status AS disposition_status, status_reason AS disposition_reason,
         valid_from_date AS disposition_date
  FROM silver.subject_status_history
  WHERE status_order = 3
)
SELECT
  s.subject_sk,
  x.enterprise_subject_id,
  s.usubjid,
  s.subject_id,
  s.site_sk,
  s.site_id,
  s.age_years,
  s.sex,
  s.race,
  s.ethnicity,
  s.planned_arm,
  s.actual_arm,
  s.is_screen_failure,
  NOT s.is_screen_failure                         AS is_enrolled,
  s.first_exposure_date IS NOT NULL               AS is_treated,
  s.reference_start_date,
  s.first_exposure_date,
  s.last_exposure_date,
  f.disposition_status,
  f.disposition_reason,
  f.disposition_date,
  s.died_flag,
  COALESCE(t.has_teae, FALSE)                     AS has_teae,
  COALESCE(t.has_serious_teae, FALSE)             AS has_serious_teae
FROM silver.subject s
LEFT JOIN silver_plus.subject_enterprise_xref x
       ON x.subject_sk = s.subject_sk AND x.source_system = 'EDC'
LEFT JOIN final_status f ON f.subject_sk = s.subject_sk
LEFT JOIN teae t         ON t.subject_sk = s.subject_sk;

-- ---------------------------------------------------------------------
-- fact_site_enrollment : accumulating snapshot, one row per site.
-- Milestone dates fill in as the study progresses and the row is
-- rebuilt on every load (snapshot_date says when).
-- "Subject in" uses reference_start_date (DM.RFSTDTC). The pilot data
-- has no randomisation date, and RFSTDTC equals first dose here.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE gold.fact_site_enrollment
COMMENT 'Accumulating snapshot, grain = one row per site: screening, enrollment and disposition counts plus milestone dates (first screened, first/last subject in, last subject out)'
AS
WITH screened AS (
  SELECT subject_sk, valid_from_date AS screened_date
  FROM silver.subject_status_history
  WHERE lifecycle_status = 'SCREENED'
)
SELECT
  d.site_sk,
  COUNT(*)                                                                   AS subjects_screened,
  COUNT(*) FILTER (WHERE d.is_screen_failure)                                AS subjects_screen_failed,
  COUNT(*) FILTER (WHERE d.is_enrolled)                                      AS subjects_enrolled,
  COUNT(*) FILTER (WHERE d.is_treated)                                       AS subjects_treated,
  COUNT(*) FILTER (WHERE d.disposition_status = 'COMPLETED')                 AS subjects_completed,
  COUNT(*) FILTER (WHERE d.disposition_status = 'DISCONTINUED')              AS subjects_discontinued,
  COUNT(*) FILTER (WHERE d.is_enrolled AND d.disposition_status IS NULL)     AS subjects_ongoing,
  MIN(sc.screened_date)                                                      AS first_subject_screened_date,
  MIN(d.reference_start_date) FILTER (WHERE d.is_enrolled)                   AS first_subject_in_date,
  MAX(d.reference_start_date) FILTER (WHERE d.is_enrolled)                   AS last_subject_in_date,
  MAX(d.disposition_date) FILTER (WHERE d.disposition_status IN ('COMPLETED', 'DISCONTINUED')) AS last_subject_out_date,
  current_date()                                                             AS snapshot_date
FROM gold.dim_subject d
LEFT JOIN screened sc ON sc.subject_sk = d.subject_sk
GROUP BY d.site_sk;

-- ---------------------------------------------------------------------
-- Constraints (informational PK/FK) and metadata
-- ---------------------------------------------------------------------
ALTER TABLE gold.dim_site             ALTER COLUMN site_sk    SET NOT NULL;
ALTER TABLE gold.dim_subject          ALTER COLUMN subject_sk SET NOT NULL;
ALTER TABLE gold.dim_meddra_term      ALTER COLUMN meddra_sk  SET NOT NULL;
ALTER TABLE gold.fact_adverse_event   ALTER COLUMN ae_sk      SET NOT NULL;
ALTER TABLE gold.fact_site_enrollment ALTER COLUMN site_sk    SET NOT NULL;

ALTER TABLE gold.dim_site             ADD CONSTRAINT pk_dim_site             PRIMARY KEY (site_sk);
ALTER TABLE gold.dim_subject          ADD CONSTRAINT pk_dim_subject          PRIMARY KEY (subject_sk);
ALTER TABLE gold.dim_meddra_term      ADD CONSTRAINT pk_dim_meddra_term      PRIMARY KEY (meddra_sk);
ALTER TABLE gold.fact_adverse_event   ADD CONSTRAINT pk_fact_adverse_event   PRIMARY KEY (ae_sk);
ALTER TABLE gold.fact_site_enrollment ADD CONSTRAINT pk_fact_site_enrollment PRIMARY KEY (site_sk);

ALTER TABLE gold.dim_subject          ADD CONSTRAINT fk_dim_subject_site FOREIGN KEY (site_sk)    REFERENCES gold.dim_site (site_sk);
ALTER TABLE gold.fact_adverse_event   ADD CONSTRAINT fk_fae_subject      FOREIGN KEY (subject_sk) REFERENCES gold.dim_subject (subject_sk);
ALTER TABLE gold.fact_adverse_event   ADD CONSTRAINT fk_fae_site         FOREIGN KEY (site_sk)    REFERENCES gold.dim_site (site_sk);
ALTER TABLE gold.fact_adverse_event   ADD CONSTRAINT fk_fae_meddra       FOREIGN KEY (meddra_sk)  REFERENCES gold.dim_meddra_term (meddra_sk);
ALTER TABLE gold.fact_site_enrollment ADD CONSTRAINT fk_fse_site         FOREIGN KEY (site_sk)    REFERENCES gold.dim_site (site_sk);

ALTER TABLE gold.fact_adverse_event ALTER COLUMN is_treatment_emergent COMMENT 'TRUE when the AE started on or after the first dose. Partial dates compared at known precision and resolved conservatively (TRUE if it cannot be ruled out)';
ALTER TABLE gold.fact_adverse_event ALTER COLUMN days_from_first_dose  COMMENT 'AE start date minus first dose date, in days (0 = day of first dose). NULL for partial start dates';
ALTER TABLE gold.fact_adverse_event ALTER COLUMN ae_count              COMMENT 'Always 1. Additive measure: SUM(ae_count) = number of AE records (not distinct events)';
ALTER TABLE gold.dim_subject ALTER COLUMN is_enrolled      COMMENT 'TRUE when the subject passed screening and was randomised (not a screen failure)';
ALTER TABLE gold.dim_subject ALTER COLUMN is_treated       COMMENT 'TRUE when the subject received at least one dose. Defines the safety population used for TEAE rates';
ALTER TABLE gold.dim_subject ALTER COLUMN actual_arm       COMMENT 'Treatment actually received. Safety metrics are reported by actual arm';
ALTER TABLE gold.dim_subject ALTER COLUMN has_teae         COMMENT 'TRUE when the subject has at least one treatment-emergent adverse event';
ALTER TABLE gold.dim_subject ALTER COLUMN disposition_status COMMENT 'Final status: COMPLETED, DISCONTINUED or SCREEN_FAILED (NULL while ongoing)';
ALTER TABLE gold.dim_subject ALTER COLUMN enterprise_subject_id COMMENT 'Enterprise subject ID from silver_plus.subject_enterprise_xref';
ALTER TABLE gold.fact_site_enrollment ALTER COLUMN subjects_enrolled COMMENT 'Randomised subjects at the site (screen failures excluded)';
ALTER TABLE gold.fact_site_enrollment ALTER COLUMN first_subject_in_date COMMENT 'Earliest reference start date (DM.RFSTDTC) among enrolled subjects at the site';

ALTER TABLE gold.dim_site             SET TAGS ('layer' = 'gold', 'domain' = 'clinical_operations', 'model_role' = 'dimension');
ALTER TABLE gold.dim_subject          SET TAGS ('layer' = 'gold', 'domain' = 'clinical_development', 'model_role' = 'dimension', 'contains_personal_data' = 'true');
ALTER TABLE gold.dim_meddra_term      SET TAGS ('layer' = 'gold', 'domain' = 'safety', 'model_role' = 'dimension');
ALTER TABLE gold.fact_adverse_event   SET TAGS ('layer' = 'gold', 'domain' = 'safety', 'model_role' = 'fact');
ALTER TABLE gold.fact_site_enrollment SET TAGS ('layer' = 'gold', 'domain' = 'clinical_operations', 'model_role' = 'fact');
ALTER TABLE gold.dim_subject ALTER COLUMN age_years SET TAGS ('personal_data' = 'true');
ALTER TABLE gold.dim_subject ALTER COLUMN race      SET TAGS ('personal_data' = 'special_category');
ALTER TABLE gold.dim_subject ALTER COLUMN ethnicity SET TAGS ('personal_data' = 'special_category');
