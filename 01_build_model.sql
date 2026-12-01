-- =====================================================================
-- Clinical Trial Data Model on Databricks
-- Source: public CDISC SDTM pilot study (CDISCPILOT01) from PhUSE
-- Layers: bronze (raw SDTM) -> silver (canonical model) -> gold (star schema)
--
-- BEFORE RUNNING
-- 1. In Databricks Free Edition, open a SQL editor or notebook attached to
--    serverless compute.
-- 2. Run STEP 0 to create the schemas.
-- 3. Upload dm.csv, ae.csv, sv.csv, ex.csv, ds.csv with
--    "New > Add or upload data > Create or modify a table",
--    choosing catalog `workspace`, schema `bronze`, and table names
--    dm, ae, sv, ex, ds. Keep the header row and let it infer types.
-- 4. Run the rest of this file top to bottom.
-- =====================================================================

-- STEP 0: schemas (one per medallion layer)
CREATE SCHEMA IF NOT EXISTS workspace.bronze COMMENT 'Raw SDTM domains, loaded unchanged from source files';
CREATE SCHEMA IF NOT EXISTS workspace.silver COMMENT 'Canonical clinical trial model: study, site, subject, visit, exposure, adverse event, status history';
CREATE SCHEMA IF NOT EXISTS workspace.gold   COMMENT 'Dimensional data products for clinical operations and safety reporting';

USE CATALOG workspace;

-- =====================================================================
-- SILVER: canonical model
-- Surrogate keys are deterministic hashes of the natural keys (xxhash64),
-- so they stay stable across reloads and can be rebuilt anywhere.
-- =====================================================================

-- Study: one row per protocol
CREATE OR REPLACE TABLE silver.study
COMMENT 'One row per clinical study (protocol)'
AS
SELECT DISTINCT
  xxhash64(STUDYID)                         AS study_sk,
  STUDYID                                   AS study_id
FROM bronze.dm;

-- Site: one row per study site
CREATE OR REPLACE TABLE silver.site
COMMENT 'One row per study site; natural key = study_id + site_id'
AS
SELECT
  xxhash64(STUDYID, CAST(SITEID AS STRING)) AS site_sk,
  xxhash64(STUDYID)                         AS study_sk,
  CAST(SITEID AS STRING)                    AS site_id,
  MAX(COUNTRY)                              AS country_code
FROM bronze.dm
GROUP BY STUDYID, SITEID;

-- Subject: one row per trial subject
CREATE OR REPLACE TABLE silver.subject
COMMENT 'One row per trial subject; natural key = USUBJID'
AS
SELECT
  xxhash64(USUBJID)                                   AS subject_sk,
  USUBJID                                             AS usubjid,
  xxhash64(STUDYID)                                   AS study_sk,
  xxhash64(STUDYID, CAST(SITEID AS STRING))           AS site_sk,
  CAST(AGE AS INT)                                    AS age_years,
  SEX                                                 AS sex,
  RACE                                                AS race,
  ETHNIC                                              AS ethnicity,
  ARMCD                                               AS planned_arm_code,
  ARM                                                 AS planned_arm,
  ACTARM                                              AS actual_arm,
  try_to_date(substr(RFSTDTC, 1, 10))                 AS reference_start_date,
  try_to_date(substr(RFENDTC, 1, 10))                 AS reference_end_date,
  try_to_date(substr(RFXSTDTC, 1, 10))                AS first_exposure_date,
  try_to_date(substr(RFXENDTC, 1, 10))                AS last_exposure_date,
  CASE WHEN DTHFL = 'Y' THEN TRUE ELSE FALSE END      AS died_flag,
  'SDTM.DM'                                           AS source_domain,
  current_timestamp()                                 AS load_ts
FROM bronze.dm;

-- Visit: one row per actual subject visit
CREATE OR REPLACE TABLE silver.visit
COMMENT 'One row per actual subject visit; natural key = USUBJID + VISITNUM'
AS
SELECT
  xxhash64(USUBJID, CAST(VISITNUM AS STRING))         AS visit_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  CAST(VISITNUM AS DOUBLE)                            AS visit_number,
  VISIT                                               AS visit_name,
  CAST(VISITDY AS INT)                                AS planned_study_day,
  try_to_date(substr(SVSTDTC, 1, 10))                 AS visit_start_date,
  try_to_date(substr(SVENDTC, 1, 10))                 AS visit_end_date,
  CASE WHEN VISIT LIKE 'UNSCHEDULED%' THEN TRUE ELSE FALSE END AS is_unscheduled
FROM bronze.sv;

-- Exposure: one row per study drug exposure record
CREATE OR REPLACE TABLE silver.exposure
COMMENT 'One row per study treatment exposure record'
AS
SELECT
  xxhash64(USUBJID, CAST(EXSEQ AS STRING))            AS exposure_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  EXTRT                                               AS treatment,
  CAST(EXDOSE AS DOUBLE)                              AS dose,
  EXDOSU                                              AS dose_unit,
  EXROUTE                                             AS route,
  try_to_date(substr(EXSTDTC, 1, 10))                 AS start_date,
  try_to_date(substr(EXENDTC, 1, 10))                 AS end_date
FROM bronze.ex;

-- Adverse event: one row per reported AE, with full MedDRA hierarchy
-- Partial dates are kept as original text plus a standardized date and a flag.
CREATE OR REPLACE TABLE silver.adverse_event
COMMENT 'One row per adverse event; verbatim term, MedDRA coding and seriousness'
AS
SELECT
  xxhash64(USUBJID, CAST(AESEQ AS STRING))            AS ae_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  CAST(AESEQ AS INT)                                  AS ae_sequence,
  AETERM                                              AS verbatim_term,
  AELLT                                               AS meddra_lowest_level_term,
  AEDECOD                                             AS meddra_preferred_term,
  AEHLT                                               AS meddra_high_level_term,
  AEHLGT                                              AS meddra_high_level_group_term,
  AESOC                                               AS meddra_system_organ_class,
  AESEV                                               AS severity,
  CASE WHEN AESER = 'Y' THEN TRUE ELSE FALSE END      AS is_serious,
  AEREL                                               AS relationship_to_drug,
  AEOUT                                               AS outcome,
  AESTDTC                                             AS start_date_original,
  CASE WHEN length(AESTDTC) >= 10 THEN try_to_date(substr(AESTDTC, 1, 10)) END AS start_date,
  CASE
    WHEN length(AESTDTC) >= 10 THEN try_to_date(substr(AESTDTC, 1, 10))
    WHEN length(AESTDTC) = 7  THEN try_to_date(concat(AESTDTC, '-01'))
    WHEN length(AESTDTC) = 4  THEN try_to_date(concat(AESTDTC, '-01-01'))
  END                                                 AS start_date_imputed,
  CASE WHEN AESTDTC IS NOT NULL AND length(AESTDTC) < 10 THEN TRUE ELSE FALSE END AS start_date_partial_flag,
  try_to_date(substr(AEENDTC, 1, 10))                 AS end_date
FROM bronze.ae;

-- Subject status history: disposition events as a lifecycle
CREATE OR REPLACE TABLE silver.subject_status_history
COMMENT 'Subject lifecycle events from disposition (DS): informed consent, randomization, completion, discontinuation'
AS
SELECT
  xxhash64(USUBJID, CAST(DSSEQ AS STRING))            AS status_event_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  DSCAT                                               AS event_category,
  DSDECOD                                             AS status,
  DSTERM                                              AS status_reason_verbatim,
  try_to_date(substr(DSSTDTC, 1, 10))                 AS effective_date
FROM bronze.ds;

-- Informational primary and foreign keys (documented, not enforced in Unity Catalog)
ALTER TABLE silver.study   ALTER COLUMN study_sk   SET NOT NULL;
ALTER TABLE silver.site    ALTER COLUMN site_sk    SET NOT NULL;
ALTER TABLE silver.subject ALTER COLUMN subject_sk SET NOT NULL;
ALTER TABLE silver.study   ADD CONSTRAINT pk_study   PRIMARY KEY (study_sk);
ALTER TABLE silver.site    ADD CONSTRAINT pk_site    PRIMARY KEY (site_sk);
ALTER TABLE silver.subject ADD CONSTRAINT pk_subject PRIMARY KEY (subject_sk);
ALTER TABLE silver.site    ADD CONSTRAINT fk_site_study      FOREIGN KEY (study_sk)   REFERENCES silver.study (study_sk);
ALTER TABLE silver.subject ADD CONSTRAINT fk_subject_site    FOREIGN KEY (site_sk)    REFERENCES silver.site (site_sk);
ALTER TABLE silver.adverse_event ADD CONSTRAINT fk_ae_subject FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);

-- Enforced business rule: AE end date cannot be before start date
-- (if this fails, some source rows break the rule: find them with query Q4 in 02_queries.sql)
ALTER TABLE silver.adverse_event ADD CONSTRAINT ae_dates_valid
  CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date);

-- Metadata: column comments and tags (read by analysts, Genie and AI agents)
ALTER TABLE silver.subject ALTER COLUMN usubjid COMMENT 'Unique subject identifier across all studies (SDTM USUBJID)';
ALTER TABLE silver.subject ALTER COLUMN age_years COMMENT 'Age in years at reference start';
ALTER TABLE silver.subject ALTER COLUMN first_exposure_date COMMENT 'Date of first dose of study treatment';
ALTER TABLE silver.adverse_event ALTER COLUMN meddra_preferred_term COMMENT 'MedDRA preferred term coded from the verbatim term';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_partial_flag COMMENT 'TRUE when the source start date was partial (year or year-month only)';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_imputed COMMENT 'Start date with partial dates imputed to the first day of the month or year; use with start_date_partial_flag';
ALTER TABLE silver.subject SET TAGS ('domain' = 'clinical_development', 'contains_personal_data' = 'true');
ALTER TABLE silver.subject ALTER COLUMN age_years SET TAGS ('personal_data' = 'true');
ALTER TABLE silver.adverse_event SET TAGS ('domain' = 'safety');

-- =====================================================================
-- GOLD: star schema for safety and clinical operations reporting
-- =====================================================================

CREATE OR REPLACE TABLE gold.dim_site
COMMENT 'Site dimension, one row per site'
AS SELECT site_sk, site_id, country_code, study_sk FROM silver.site;

CREATE OR REPLACE TABLE gold.dim_subject
COMMENT 'Subject dimension, one row per subject'
AS
SELECT subject_sk, usubjid, site_sk, age_years, sex, race, actual_arm,
       first_exposure_date, reference_end_date
FROM silver.subject;

CREATE OR REPLACE TABLE gold.dim_meddra_term
COMMENT 'MedDRA term dimension: preferred term up to system organ class'
AS
SELECT DISTINCT
  xxhash64(meddra_preferred_term, meddra_system_organ_class) AS meddra_sk,
  meddra_preferred_term, meddra_high_level_term,
  meddra_high_level_group_term, meddra_system_organ_class
FROM silver.adverse_event;

-- Grain: one row per adverse event
CREATE OR REPLACE TABLE gold.fact_adverse_event
COMMENT 'Fact table, grain = one row per adverse event; includes treatment-emergent flag'
AS
SELECT
  ae.ae_sk,
  ae.subject_sk,
  s.site_sk,
  xxhash64(ae.meddra_preferred_term, ae.meddra_system_organ_class) AS meddra_sk,
  ae.start_date_imputed                                                          AS start_date,
  ae.start_date_partial_flag,
  ae.severity,
  ae.is_serious,
  ae.relationship_to_drug,
  CASE WHEN ae.start_date_imputed >= s.first_exposure_date THEN TRUE ELSE FALSE END AS is_treatment_emergent,
  datediff(ae.start_date_imputed, s.first_exposure_date)                         AS days_from_first_dose
FROM silver.adverse_event ae
JOIN silver.subject s ON s.subject_sk = ae.subject_sk;

-- Accumulating snapshot: one row per site with enrollment milestones
CREATE OR REPLACE TABLE gold.fact_site_enrollment
COMMENT 'Accumulating snapshot, grain = one row per site: first and last subject in, subjects enrolled'
AS
SELECT
  site_sk,
  MIN(reference_start_date) AS first_subject_in_date,
  MAX(reference_start_date) AS last_subject_in_date,
  COUNT(*)                  AS subjects_enrolled
FROM silver.subject
GROUP BY site_sk;
