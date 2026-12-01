-- =====================================================================
-- 02_silver_plus.sql : conformed, cross-source entities
--
-- Silver is modelled per source (here: one EDC/SDTM feed). Silver+ is
-- where the same real-world entity, known by different IDs in different
-- systems, is conformed to ONE enterprise ID.
--
-- subject_enterprise_xref: one row per (source system, source subject ID)
-- mapped to one enterprise_subject_id.
--
--   EDC     source ID = USUBJID from the SDTM data           -> REAL
--   CTMS    source ID = 'CTMS-<site>-<subject>'              -> SYNTHETIC
--   SAFETY  source ID = 'SAF-<subject>', only for subjects
--           with at least one serious AE (a safety database
--           holds cases, not every enrolled subject)          -> SYNTHETIC
--
-- *** The CTMS and SAFETY IDs are SYNTHETIC. They do not exist in the
-- *** CDISC pilot. They are generated here only to demonstrate the
-- *** crosswalk pattern, and every such row has is_synthetic = TRUE.
--
-- In production the enterprise ID would be minted by an MDM / matching
-- process (e.g. matching on study, site, screening number, birth year)
-- and the crosswalk would carry match method and confidence. Here the
-- enterprise ID is derived deterministically from the EDC USUBJID,
-- because EDC is the only real source available.
-- =====================================================================

USE CATALOG workspace;

DROP TABLE IF EXISTS silver_plus.subject_enterprise_xref;

CREATE OR REPLACE TABLE silver_plus.subject_enterprise_xref
COMMENT 'Enterprise subject crosswalk: maps each source-system subject ID to one enterprise_subject_id. EDC IDs are real (SDTM USUBJID). CTMS and SAFETY IDs are SYNTHETIC, generated for demonstration (is_synthetic = TRUE)'
AS
WITH subj AS (
  SELECT subject_sk, usubjid, subject_id, site_id,
         concat('ENT-', lpad(hex(subject_sk), 16, '0')) AS enterprise_subject_id
  FROM silver.subject
),
sae_subjects AS (
  SELECT DISTINCT subject_sk FROM silver.adverse_event WHERE is_serious
)
SELECT enterprise_subject_id, subject_sk,
       'EDC'      AS source_system,
       usubjid    AS source_subject_id,
       FALSE      AS is_synthetic,
       'Real: SDTM DM.USUBJID from the CDISCPILOT01 pilot' AS id_provenance
FROM subj
UNION ALL
SELECT enterprise_subject_id, subject_sk,
       'CTMS',
       concat('CTMS-', site_id, '-', subject_id),
       TRUE,
       'SYNTHETIC: generated for demonstration, not from any real CTMS'
FROM subj
UNION ALL
SELECT s.enterprise_subject_id, s.subject_sk,
       'SAFETY',
       concat('SAF-', s.subject_id),
       TRUE,
       'SYNTHETIC: generated for demonstration, not from any real safety database'
FROM subj s
JOIN sae_subjects x ON x.subject_sk = s.subject_sk;

-- Business key: a source ID in a source system maps to exactly one
-- enterprise subject (composite informational primary key).
ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN source_system     SET NOT NULL;
ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN source_subject_id SET NOT NULL;
ALTER TABLE silver_plus.subject_enterprise_xref
  ADD CONSTRAINT pk_subject_enterprise_xref PRIMARY KEY (source_system, source_subject_id);
ALTER TABLE silver_plus.subject_enterprise_xref
  ADD CONSTRAINT fk_xref_subject FOREIGN KEY (subject_sk) REFERENCES silver.subject (subject_sk);

ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN enterprise_subject_id COMMENT 'Enterprise-wide subject ID, one per real person in this study. Derived from xxhash64(USUBJID) for this demo';
ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN source_system         COMMENT 'Source system the ID comes from: EDC (real), CTMS (synthetic), SAFETY (synthetic)';
ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN source_subject_id     COMMENT 'Subject ID as known in the source system. SYNTHETIC unless source_system = EDC';
ALTER TABLE silver_plus.subject_enterprise_xref ALTER COLUMN is_synthetic          COMMENT 'TRUE when source_subject_id was generated for demonstration and does not exist in any real system';

ALTER TABLE silver_plus.subject_enterprise_xref SET TAGS ('layer' = 'silver_plus', 'domain' = 'master_data', 'contains_synthetic_data' = 'true');
