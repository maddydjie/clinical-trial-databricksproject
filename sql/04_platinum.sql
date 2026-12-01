-- =====================================================================
-- 04_platinum.sql : semantic layer (governed metric definitions)
--
-- Two metrics, each defined ONCE so every consumer (dashboard, Genie,
-- notebook, AI agent) gets the same number:
--
--   1. pct_treated_subjects_with_teae
--      = treated subjects with >= 1 treatment-emergent AE
--        / treated subjects (safety population) x 100
--   2. subjects_enrolled  (and avg_enrolled_per_active_site)
--      = randomised subjects, sliced by site; average over sites that
--        enrolled at least one subject
--
-- Why a metric view: a percentage is NOT additive. If you precompute it
-- per site and then average the site percentages you get the wrong
-- study-level number. A metric view stores the formula (numerator and
-- denominator) and computes it at whatever grain the query asks for.
--
-- Part A (plain view) always works. Part B (metric view) needs a SQL
-- warehouse / serverless compute on Databricks Runtime 17.3+. If Part B
-- errors in your workspace, Part A plus this documentation is the
-- fallback semantic definition.
-- =====================================================================

USE CATALOG workspace;

-- ---------------------------------------------------------------------
-- Part A: plain view at site x arm grain (counts are additive, the
-- percentage is only valid at this exact grain)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW platinum.v_trial_metrics_by_site_arm
COMMENT 'Fallback semantic view at site x actual-arm grain. Counts can be summed, pct_treated_subjects_with_teae must NOT be averaged across rows: recompute it from the counts'
AS
SELECT
  site_id,
  actual_arm,
  COUNT(*) FILTER (WHERE is_enrolled)                                         AS subjects_enrolled,
  COUNT(*) FILTER (WHERE is_treated)                                          AS subjects_treated,
  COUNT(*) FILTER (WHERE is_treated AND has_teae)                             AS subjects_with_teae,
  ROUND(100.0 * COUNT(*) FILTER (WHERE is_treated AND has_teae)
        / NULLIF(COUNT(*) FILTER (WHERE is_treated), 0), 1)                   AS pct_treated_subjects_with_teae
FROM gold.dim_subject
GROUP BY site_id, actual_arm;

-- ---------------------------------------------------------------------
-- Part B: Unity Catalog metric view (YAML spec version 1.1)
-- Query with MEASURE(), e.g.
--   SELECT actual_arm, MEASURE(pct_treated_subjects_with_teae)
--   FROM workspace.platinum.trial_metrics GROUP BY ALL;
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW platinum.trial_metrics
WITH METRICS
LANGUAGE YAML
AS $$
version: 1.1
comment: "Clinical trial metrics for CDISCPILOT01. Source grain: one row per subject (gold.dim_subject). Safety population = treated subjects (at least one dose)."
source: workspace.gold.dim_subject
dimensions:
  - name: site_id
    expr: site_id
  - name: actual_arm
    expr: actual_arm
  - name: sex
    expr: sex
measures:
  - name: subjects_enrolled
    expr: COUNT(1) FILTER (WHERE is_enrolled)
  - name: subjects_treated
    expr: COUNT(1) FILTER (WHERE is_treated)
  - name: subjects_with_teae
    expr: COUNT(1) FILTER (WHERE is_treated AND has_teae)
  - name: pct_treated_subjects_with_teae
    expr: ROUND(100.0 * COUNT(1) FILTER (WHERE is_treated AND has_teae) / NULLIF(COUNT(1) FILTER (WHERE is_treated), 0), 1)
  - name: avg_enrolled_per_active_site
    expr: ROUND(COUNT(1) FILTER (WHERE is_enrolled) / NULLIF(COUNT(DISTINCT site_id) FILTER (WHERE is_enrolled), 0), 1)
$$;
