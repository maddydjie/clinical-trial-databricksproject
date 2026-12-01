-- =====================================================================
-- 01_silver.sql : canonical clinical trial model
-- Reads workspace.bronze (all STRING columns), writes workspace.silver.
--
-- Conventions
--   *_sk   surrogate key = xxhash64(natural key columns). Deterministic:
--          the same natural key always gives the same key, on any rerun,
--          in any workspace, with no sequence table to manage.
--   Natural keys (usubjid, site_id, ae_sequence ...) are kept beside
--   the surrogate keys for traceability back to SDTM.
--   Numeric codes arrive as text like '1.0', so they are normalised with
--   CAST(CAST(x AS DOUBLE) AS INT) before hashing: '1.0' and '1' must
--   produce the same key. KEY columns use strict CAST (a bad key fails
--   the load loudly). Descriptive numbers (age, study day, dose) use
--   try_cast (a bad value becomes NULL instead of stopping the load).
--   Dates use try_to_date(): it returns NULL instead of failing when the
--   text is not a complete date (partial dates are handled explicitly).
--
-- Rerunnable: tables are dropped child-first, so foreign keys never
-- block a rebuild. (Delta time-travel history restarts on each rebuild.)
-- =====================================================================

USE CATALOG workspace;

DROP TABLE IF EXISTS silver.adverse_event;
DROP TABLE IF EXISTS silver.exposure;
DROP TABLE IF EXISTS silver.visit;
DROP TABLE IF EXISTS silver.subject_status_history;
DROP TABLE IF EXISTS silver.subject;
DROP TABLE IF EXISTS silver.site;
DROP TABLE IF EXISTS silver.study;

-- ---------------------------------------------------------------------
-- study : one row per protocol
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.study
COMMENT 'One row per clinical study (protocol). Natural key: study_id (SDTM STUDYID)'
AS
SELECT DISTINCT
  xxhash64(STUDYID)                       AS study_sk,
  STUDYID                                 AS study_id,
  'SDTM.DM'                               AS source_domain
FROM bronze.dm;

-- ---------------------------------------------------------------------
-- site : one row per study site
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.site
COMMENT 'One row per study site. Natural key: study_id + site_id. Derived from DM because the pilot has no separate site master'
AS
SELECT
  xxhash64(STUDYID, SITEID)               AS site_sk,
  xxhash64(STUDYID)                       AS study_sk,
  STUDYID                                 AS study_id,
  SITEID                                  AS site_id,
  MAX(COUNTRY)                            AS country_code,
  'SDTM.DM'                               AS source_domain
FROM bronze.dm
GROUP BY STUDYID, SITEID;

-- ---------------------------------------------------------------------
-- subject : one row per trial subject (screened subjects included)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.subject
COMMENT 'One row per trial subject, including screen failures. Natural key: usubjid (SDTM USUBJID)'
AS
SELECT
  xxhash64(USUBJID)                                   AS subject_sk,
  USUBJID                                             AS usubjid,
  SUBJID                                              AS subject_id,
  xxhash64(STUDYID)                                   AS study_sk,
  xxhash64(STUDYID, SITEID)                           AS site_sk,
  STUDYID                                             AS study_id,
  SITEID                                              AS site_id,
  CAST(try_cast(AGE AS DOUBLE) AS INT)                    AS age_years,
  AGEU                                                AS age_unit,
  SEX                                                 AS sex,
  RACE                                                AS race,
  ETHNIC                                              AS ethnicity,
  ARMCD                                               AS planned_arm_code,
  ARM                                                 AS planned_arm,
  ACTARMCD                                            AS actual_arm_code,
  ACTARM                                              AS actual_arm,
  COALESCE(ARMCD = 'Scrnfail', FALSE)                 AS is_screen_failure,
  try_to_date(substr(RFSTDTC, 1, 10))                 AS reference_start_date,
  try_to_date(substr(RFENDTC, 1, 10))                 AS reference_end_date,
  try_to_date(substr(RFXSTDTC, 1, 10))                AS first_exposure_date,
  try_to_date(substr(RFXENDTC, 1, 10))                AS last_exposure_date,
  try_to_date(substr(RFPENDTC, 1, 10))                AS participation_end_date,
  COALESCE(DTHFL = 'Y', FALSE)                        AS died_flag,
  try_to_date(substr(DTHDTC, 1, 10))                  AS death_date,
  'SDTM.DM'                                           AS source_domain,
  current_timestamp()                                 AS load_ts
FROM bronze.dm;

-- ---------------------------------------------------------------------
-- visit : one row per actual subject visit
-- Natural key = usubjid + visit_number + visit_start_date. Visit number
-- alone is NOT unique: subject 01-711-1143 has two 'UNSCHEDULED 9.2'
-- visits on different dates in the source.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.visit
COMMENT 'One row per actual subject visit. Natural key: usubjid + visit_number + visit_start_date (visit_number alone repeats for one unscheduled visit in the source)'
AS
SELECT
  xxhash64(USUBJID, CAST(VISITNUM AS DECIMAL(6,2)), SVSTDTC) AS visit_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  USUBJID                                             AS usubjid,
  CAST(VISITNUM AS DECIMAL(6,2))                      AS visit_number,
  VISIT                                               AS visit_name,
  CAST(try_cast(VISITDY AS DOUBLE) AS INT)                AS planned_study_day,
  try_to_date(substr(SVSTDTC, 1, 10))                 AS visit_start_date,
  try_to_date(substr(SVENDTC, 1, 10))                 AS visit_end_date,
  COALESCE(VISIT LIKE 'UNSCHEDULED%', FALSE)          AS is_unscheduled,
  'SDTM.SV'                                           AS source_domain
FROM bronze.sv;

-- ---------------------------------------------------------------------
-- exposure : one row per constant-dosing interval
-- dose_original keeps the source text. dose is rounded to 4 decimals:
-- placebo EXDOSE arrives as 5.397605346934028e-79, a floating-point
-- artifact of the SAS XPT to CSV conversion, which rounds to 0.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.exposure
COMMENT 'One row per study treatment exposure interval (SDTM EX)'
AS
SELECT
  xxhash64(USUBJID, CAST(CAST(EXSEQ AS DOUBLE) AS INT)) AS exposure_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  USUBJID                                             AS usubjid,
  CAST(CAST(EXSEQ AS DOUBLE) AS INT)                  AS exposure_sequence,
  EXTRT                                               AS treatment,
  EXDOSE                                              AS dose_original,
  ROUND(try_cast(EXDOSE AS DOUBLE), 4)                    AS dose,
  EXDOSU                                              AS dose_unit,
  EXDOSFRM                                            AS dose_form,
  EXDOSFRQ                                            AS dose_frequency,
  EXROUTE                                             AS route,
  CAST(VISITNUM AS DECIMAL(6,2))                      AS visit_number,
  try_to_date(substr(EXSTDTC, 1, 10))                 AS start_date,
  try_to_date(substr(EXENDTC, 1, 10))                 AS end_date,
  'SDTM.EX'                                           AS source_domain
FROM bronze.ex;

-- ---------------------------------------------------------------------
-- adverse_event : one row per reported AE
-- MedDRA hierarchy kept as delivered: LLT -> PT -> HLT -> HLGT -> SOC.
-- (In this public pilot the MedDRA code columns are empty and HLT/HLGT
--  are placeholder labels such as 'HLT_0617'. LLT, PT and SOC are text.)
-- Partial start dates: original text + complete date (only when the
-- source is a full date) + imputed date (first day of the month/year)
-- + precision + flag. Nothing is lost and nothing is silently guessed.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.adverse_event
COMMENT 'One row per SDTM AE record (one event can span several records): verbatim term, MedDRA hierarchy, severity, seriousness, causality, and partial-date handling'
AS
SELECT
  xxhash64(USUBJID, CAST(CAST(AESEQ AS DOUBLE) AS INT)) AS ae_sk,
  xxhash64(USUBJID)                                   AS subject_sk,
  USUBJID                                             AS usubjid,
  CAST(CAST(AESEQ AS DOUBLE) AS INT)                  AS ae_sequence,
  AESPID                                              AS sponsor_ae_id,
  AETERM                                              AS verbatim_term,
  AELLT                                               AS meddra_lowest_level_term,
  AEDECOD                                             AS meddra_preferred_term,
  AEHLT                                               AS meddra_high_level_term,
  AEHLGT                                              AS meddra_high_level_group_term,
  AESOC                                               AS meddra_system_organ_class,
  AESEV                                               AS severity,
  COALESCE(AESER = 'Y', FALSE)                        AS is_serious,
  AEREL                                               AS relationship_to_drug,
  AEOUT                                               AS outcome,
  AESTDTC                                             AS start_date_original,
  CASE WHEN length(AESTDTC) >= 10 THEN try_to_date(substr(AESTDTC, 1, 10)) END AS start_date,
  CASE
    WHEN length(AESTDTC) >= 10 THEN try_to_date(substr(AESTDTC, 1, 10))
    WHEN length(AESTDTC) = 7   THEN try_to_date(concat(AESTDTC, '-01'))
    WHEN length(AESTDTC) = 4   THEN try_to_date(concat(AESTDTC, '-01-01'))
  END                                                 AS start_date_imputed,
  CASE
    WHEN AESTDTC IS NULL       THEN NULL
    WHEN length(AESTDTC) >= 10 THEN 'DAY'
    WHEN length(AESTDTC) = 7   THEN 'MONTH'
    WHEN length(AESTDTC) = 4   THEN 'YEAR'
    ELSE 'UNKNOWN'
  END                                                 AS start_date_precision,
  COALESCE(length(AESTDTC) < 10, FALSE)               AS start_date_partial_flag,
  AEENDTC                                             AS end_date_original,
  CASE WHEN length(AEENDTC) >= 10 THEN try_to_date(substr(AEENDTC, 1, 10)) END AS end_date,
  CAST(try_cast(AESTDY AS DOUBLE) AS INT)                 AS start_study_day,
  'SDTM.AE'                                           AS source_domain
FROM bronze.ae;

-- ---------------------------------------------------------------------
-- subject_status_history : subject lifecycle as dated status intervals
-- One row per subject per status, with valid_from / valid_to (SCD type 2
-- style), built from three real sources:
--   SCREENED      first SCREENING visit date   (SDTM SV)
--   ON_TREATMENT  first study drug date        (SDTM DM.RFXSTDTC)
--   COMPLETED / DISCONTINUED / SCREEN_FAILED   (SDTM DS disposition event,
--                 with DSDECOD as the standardised reason)
-- DS rows with DSCAT = 'OTHER EVENT' (final lab / retrieval visits) are
-- milestones, not status changes, so they stay in bronze only.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TABLE silver.subject_status_history
COMMENT 'Subject lifecycle: one row per subject per status (SCREENED, ON_TREATMENT, then COMPLETED, DISCONTINUED or SCREEN_FAILED) with valid_from/valid_to dates'
AS
WITH events AS (
  SELECT USUBJID AS usubjid, 'SCREENED' AS lifecycle_status, 1 AS status_order,
         CAST(NULL AS STRING) AS status_reason, CAST(NULL AS STRING) AS status_reason_verbatim,
         MIN(try_to_date(substr(SVSTDTC, 1, 10))) AS valid_from_date, 'SDTM.SV' AS source_domain
  FROM bronze.sv
  WHERE VISIT LIKE 'SCREENING%'
  GROUP BY USUBJID
  UNION ALL
  SELECT USUBJID, 'ON_TREATMENT', 2, CAST(NULL AS STRING), CAST(NULL AS STRING),
         try_to_date(substr(RFXSTDTC, 1, 10)), 'SDTM.DM'
  FROM bronze.dm
  WHERE RFXSTDTC IS NOT NULL
  UNION ALL
  SELECT USUBJID,
         CASE DSDECOD WHEN 'COMPLETED'      THEN 'COMPLETED'
                      WHEN 'SCREEN FAILURE' THEN 'SCREEN_FAILED'
                      ELSE 'DISCONTINUED' END,
         3, DSDECOD, DSTERM,
         try_to_date(substr(DSSTDTC, 1, 10)), 'SDTM.DS'
  FROM bronze.ds
  WHERE DSCAT = 'DISPOSITION EVENT'
)
SELECT
  xxhash64(usubjid, lifecycle_status)                 AS status_event_sk,
  xxhash64(usubjid)                                   AS subject_sk,
  usubjid,
  lifecycle_status,
  status_order,
  status_reason,
  status_reason_verbatim,
  valid_from_date,
  LEAD(valid_from_date) OVER (PARTITION BY usubjid ORDER BY valid_from_date, status_order) AS valid_to_date,
  LEAD(valid_from_date) OVER (PARTITION BY usubjid ORDER BY valid_from_date, status_order) IS NULL AS is_current,
  source_domain
FROM events;

-- =====================================================================
-- Constraints
-- PRIMARY KEY / FOREIGN KEY are INFORMATIONAL in Unity Catalog: they are
-- not enforced, but they document the model, drive the ER view in
-- Catalog Explorer, and help BI tools and Genie understand joins.
-- Key columns must be NOT NULL before a PRIMARY KEY can be added
-- (NOT NULL itself IS enforced on later writes).
-- Uniqueness and orphans are therefore checked by queries (05_queries.sql)
-- and by tests/local_test.py.
-- =====================================================================
ALTER TABLE silver.study                  ALTER COLUMN study_sk        SET NOT NULL;
ALTER TABLE silver.site                   ALTER COLUMN site_sk         SET NOT NULL;
ALTER TABLE silver.subject                ALTER COLUMN subject_sk      SET NOT NULL;
ALTER TABLE silver.visit                  ALTER COLUMN visit_sk        SET NOT NULL;
ALTER TABLE silver.exposure               ALTER COLUMN exposure_sk     SET NOT NULL;
ALTER TABLE silver.adverse_event          ALTER COLUMN ae_sk           SET NOT NULL;
ALTER TABLE silver.subject_status_history ALTER COLUMN status_event_sk SET NOT NULL;

ALTER TABLE silver.study                  ADD CONSTRAINT pk_study                  PRIMARY KEY (study_sk);
ALTER TABLE silver.site                   ADD CONSTRAINT pk_site                   PRIMARY KEY (site_sk);
ALTER TABLE silver.subject                ADD CONSTRAINT pk_subject                PRIMARY KEY (subject_sk);
ALTER TABLE silver.visit                  ADD CONSTRAINT pk_visit                  PRIMARY KEY (visit_sk);
ALTER TABLE silver.exposure               ADD CONSTRAINT pk_exposure               PRIMARY KEY (exposure_sk);
ALTER TABLE silver.adverse_event          ADD CONSTRAINT pk_adverse_event          PRIMARY KEY (ae_sk);
ALTER TABLE silver.subject_status_history ADD CONSTRAINT pk_subject_status_history PRIMARY KEY (status_event_sk);

ALTER TABLE silver.site                   ADD CONSTRAINT fk_site_study    FOREIGN KEY (study_sk)   REFERENCES silver.study (study_sk);
ALTER TABLE silver.subject                ADD CONSTRAINT fk_subject_study FOREIGN KEY (study_sk)   REFERENCES silver.study (study_sk);
ALTER TABLE silver.subject                ADD CONSTRAINT fk_subject_site  FOREIGN KEY (site_sk)    REFERENCES silver.site (site_sk);
ALTER TABLE silver.visit                  ADD CONSTRAINT fk_visit_subject FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);
ALTER TABLE silver.exposure               ADD CONSTRAINT fk_ex_subject    FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);
ALTER TABLE silver.adverse_event          ADD CONSTRAINT fk_ae_subject    FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);
ALTER TABLE silver.subject_status_history ADD CONSTRAINT fk_ssh_subject   FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);

-- ENFORCED business rule (CHECK constraints are enforced by Delta):
-- an AE cannot end before it starts. Checked only when both dates are
-- complete. Adding it fails if any existing row breaks it (verified: 0),
-- and any future write that breaks it is rejected.
ALTER TABLE silver.adverse_event ADD CONSTRAINT chk_ae_end_not_before_start
  CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date);

-- =====================================================================
-- Metadata in Unity Catalog: column comments and tags.
-- Comments are what analysts, Genie and AI agents read to understand a
-- column. Tags classify data (domain, personal data) for governance.
-- =====================================================================
ALTER TABLE silver.subject ALTER COLUMN subject_sk           COMMENT 'Surrogate key: xxhash64(usubjid)';
ALTER TABLE silver.subject ALTER COLUMN usubjid              COMMENT 'Unique subject identifier (SDTM USUBJID): study + site + subject number';
ALTER TABLE silver.subject ALTER COLUMN age_years            COMMENT 'Age in years as collected in DM (personal data)';
ALTER TABLE silver.subject ALTER COLUMN planned_arm          COMMENT 'Arm the subject was randomised to (DM.ARM)';
ALTER TABLE silver.subject ALTER COLUMN actual_arm           COMMENT 'Arm the subject actually received (DM.ACTARM). Use for safety analyses';
ALTER TABLE silver.subject ALTER COLUMN is_screen_failure    COMMENT 'TRUE when the subject failed screening and was never randomised (ARMCD = Scrnfail)';
ALTER TABLE silver.subject ALTER COLUMN reference_start_date COMMENT 'Subject reference start date (DM.RFSTDTC). In this study it equals the first dose date. NULL for screen failures';
ALTER TABLE silver.subject ALTER COLUMN first_exposure_date  COMMENT 'Date of first dose of study treatment (DM.RFXSTDTC). NULL when never dosed';

ALTER TABLE silver.visit ALTER COLUMN visit_number           COMMENT 'Protocol visit number (SV.VISITNUM). Decimals denote unscheduled visits';

ALTER TABLE silver.exposure ALTER COLUMN dose_original       COMMENT 'Dose exactly as delivered (EX.EXDOSE text)';
ALTER TABLE silver.exposure ALTER COLUMN dose                COMMENT 'Dose rounded to 4 decimals. Placebo source value 5.4e-79 is a float conversion artifact and becomes 0';

ALTER TABLE silver.adverse_event ALTER COLUMN verbatim_term                COMMENT 'AE as reported by the investigator (AE.AETERM), before coding';
ALTER TABLE silver.adverse_event ALTER COLUMN meddra_preferred_term        COMMENT 'MedDRA preferred term (AE.AEDECOD) coded from the verbatim term';
ALTER TABLE silver.adverse_event ALTER COLUMN meddra_high_level_term       COMMENT 'MedDRA HLT as delivered. In this public pilot it is a placeholder label (e.g. HLT_0617), not a real MedDRA name';
ALTER TABLE silver.adverse_event ALTER COLUMN meddra_high_level_group_term COMMENT 'MedDRA HLGT as delivered. In this public pilot it is a placeholder label, not a real MedDRA name';
ALTER TABLE silver.adverse_event ALTER COLUMN meddra_system_organ_class    COMMENT 'MedDRA system organ class (AE.AESOC)';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_original          COMMENT 'AE start date exactly as reported (ISO 8601 text, may be partial: YYYY or YYYY-MM)';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date                   COMMENT 'AE start date only when the source date is complete, else NULL';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_imputed           COMMENT 'AE start date with partial dates imputed to the first day of the month (YYYY-MM) or year (YYYY). Always read with start_date_precision';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_precision         COMMENT 'Precision of the source start date: DAY, MONTH or YEAR';
ALTER TABLE silver.adverse_event ALTER COLUMN start_date_partial_flag      COMMENT 'TRUE when the source start date was partial (year or year-month only)';

ALTER TABLE silver.subject_status_history ALTER COLUMN valid_to_date COMMENT 'Date the next status began. NULL for the current status';

ALTER TABLE silver.study                  SET TAGS ('layer' = 'silver', 'domain' = 'clinical_development');
ALTER TABLE silver.site                   SET TAGS ('layer' = 'silver', 'domain' = 'clinical_operations');
ALTER TABLE silver.subject                SET TAGS ('layer' = 'silver', 'domain' = 'clinical_development', 'contains_personal_data' = 'true');
ALTER TABLE silver.visit                  SET TAGS ('layer' = 'silver', 'domain' = 'clinical_operations');
ALTER TABLE silver.exposure               SET TAGS ('layer' = 'silver', 'domain' = 'clinical_development');
ALTER TABLE silver.adverse_event          SET TAGS ('layer' = 'silver', 'domain' = 'safety');
ALTER TABLE silver.subject_status_history SET TAGS ('layer' = 'silver', 'domain' = 'clinical_operations');

ALTER TABLE silver.subject ALTER COLUMN usubjid    SET TAGS ('personal_data' = 'pseudonymised_identifier');
ALTER TABLE silver.subject ALTER COLUMN age_years  SET TAGS ('personal_data' = 'true');
ALTER TABLE silver.subject ALTER COLUMN sex        SET TAGS ('personal_data' = 'true');
ALTER TABLE silver.subject ALTER COLUMN race       SET TAGS ('personal_data' = 'special_category');
ALTER TABLE silver.subject ALTER COLUMN ethnicity  SET TAGS ('personal_data' = 'special_category');
ALTER TABLE silver.subject ALTER COLUMN death_date SET TAGS ('personal_data' = 'true');
