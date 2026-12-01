-- =====================================================================
-- 00_bronze.sql : schemas + raw landing of the 5 SDTM domains
-- Target: Databricks Free Edition, catalog `workspace`, serverless compute
--
-- Prerequisite (one-time, in the UI, see docs/databricks_runbook.md):
--   upload dm.csv, ae.csv, sv.csv, ex.csv, ds.csv into the volume
--   /Volumes/workspace/bronze/raw_files/  (created by this script)
--
-- Bronze rule: data is loaded UNCHANGED. Every source column is kept as
-- STRING (inferColumnTypes => false) so that partial ISO 8601 dates such
-- as '2012-02' and sequence numbers such as '1.0' survive exactly as
-- delivered. Typing and cleaning happen in silver, never here.
-- =====================================================================

-- One schema per medallion layer
CREATE SCHEMA IF NOT EXISTS workspace.bronze
  COMMENT 'Bronze: raw SDTM domains (CDISCPILOT01), loaded unchanged as strings from source CSV files';
CREATE SCHEMA IF NOT EXISTS workspace.silver
  COMMENT 'Silver: canonical clinical trial model (study, site, subject, visit, exposure, adverse_event, subject_status_history)';
CREATE SCHEMA IF NOT EXISTS workspace.silver_plus
  COMMENT 'Silver+: conformed cross-source entities (enterprise subject crosswalk). Contains SYNTHETIC source IDs for demonstration';
CREATE SCHEMA IF NOT EXISTS workspace.gold
  COMMENT 'Gold: dimensional data products (star schema) for safety and clinical operations reporting';
CREATE SCHEMA IF NOT EXISTS workspace.platinum
  COMMENT 'Platinum: governed semantic layer (metric definitions) for BI, Genie and AI consumers';

-- Landing zone for the source files (a Unity Catalog managed volume)
CREATE VOLUME IF NOT EXISTS workspace.bronze.raw_files
  COMMENT 'Landing zone for source SDTM CSV files from the public PhUSE CDISCPILOT01 pilot study';

-- ---------------------------------------------------------------------
-- STOP HERE the first time: upload the 5 CSVs into the volume, then run
-- the rest of the file.
-- ---------------------------------------------------------------------

-- read_files options used for every domain:
--   header => true              first line holds the SDTM variable names
--   inferColumnTypes => false   keep every column as STRING (bronze = unchanged)
--   escape => '"'               the files use RFC 4180 quoting ("" inside a quoted
--                               field). Spark's default escape is a backslash, which
--                               would mis-parse e.g. the DS row for 01-702-1082.
-- _metadata.file_name records which file each row came from (audit trail).
-- read_files may add a `_rescued_data` column; it is NULL unless a value
-- could not be parsed, which makes it a useful data quality signal.

CREATE OR REPLACE TABLE workspace.bronze.dm
COMMENT 'SDTM DM (Demographics), one row per subject, as delivered'
AS SELECT *, _metadata.file_name AS _source_file, current_timestamp() AS _ingested_at
FROM read_files('/Volumes/workspace/bronze/raw_files/dm.csv',
  format => 'csv', header => true, inferColumnTypes => false, escape => '"');

CREATE OR REPLACE TABLE workspace.bronze.ae
COMMENT 'SDTM AE (Adverse Events), one row per subject per AE, as delivered'
AS SELECT *, _metadata.file_name AS _source_file, current_timestamp() AS _ingested_at
FROM read_files('/Volumes/workspace/bronze/raw_files/ae.csv',
  format => 'csv', header => true, inferColumnTypes => false, escape => '"');

CREATE OR REPLACE TABLE workspace.bronze.sv
COMMENT 'SDTM SV (Subject Visits), one row per subject per actual visit, as delivered'
AS SELECT *, _metadata.file_name AS _source_file, current_timestamp() AS _ingested_at
FROM read_files('/Volumes/workspace/bronze/raw_files/sv.csv',
  format => 'csv', header => true, inferColumnTypes => false, escape => '"');

CREATE OR REPLACE TABLE workspace.bronze.ex
COMMENT 'SDTM EX (Exposure), one row per constant-dosing interval, as delivered'
AS SELECT *, _metadata.file_name AS _source_file, current_timestamp() AS _ingested_at
FROM read_files('/Volumes/workspace/bronze/raw_files/ex.csv',
  format => 'csv', header => true, inferColumnTypes => false, escape => '"');

CREATE OR REPLACE TABLE workspace.bronze.ds
COMMENT 'SDTM DS (Disposition), one row per disposition or milestone event, as delivered'
AS SELECT *, _metadata.file_name AS _source_file, current_timestamp() AS _ingested_at
FROM read_files('/Volumes/workspace/bronze/raw_files/ds.csv',
  format => 'csv', header => true, inferColumnTypes => false, escape => '"');

ALTER TABLE workspace.bronze.dm SET TAGS ('layer' = 'bronze', 'source_standard' = 'SDTM', 'contains_personal_data' = 'true');
ALTER TABLE workspace.bronze.ae SET TAGS ('layer' = 'bronze', 'source_standard' = 'SDTM');
ALTER TABLE workspace.bronze.sv SET TAGS ('layer' = 'bronze', 'source_standard' = 'SDTM');
ALTER TABLE workspace.bronze.ex SET TAGS ('layer' = 'bronze', 'source_standard' = 'SDTM');
ALTER TABLE workspace.bronze.ds SET TAGS ('layer' = 'bronze', 'source_standard' = 'SDTM');

-- Expected row counts: dm 306, ae 1191, sv 3559, ex 591, ds 596
SELECT 'dm' AS domain, COUNT(*) AS n_rows FROM workspace.bronze.dm UNION ALL
SELECT 'ae', COUNT(*) FROM workspace.bronze.ae UNION ALL
SELECT 'sv', COUNT(*) FROM workspace.bronze.sv UNION ALL
SELECT 'ex', COUNT(*) FROM workspace.bronze.ex UNION ALL
SELECT 'ds', COUNT(*) FROM workspace.bronze.ds;
