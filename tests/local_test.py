"""
Local test of the transformation logic, before running anything in Databricks.

What it does
  1. Loads the 5 CSVs into DuckDB as all-VARCHAR tables (same as bronze).
  2. Executes the REAL statements from sql/01..04 (CREATE TABLE / VIEW only).
  3. Runs data-quality checks and prints the key numbers.

How the Databricks SQL is made to run on DuckDB (kept deliberately small):
  - Databricks-only functions are provided as DuckDB macros:
      xxhash64(...)      -> DuckDB hash(...)   (different hash values, same
                                                determinism; uniqueness is
                                                tested on natural keys too)
      try_to_date(x)     -> TRY_CAST(x AS DATE)
      datediff(end, st)  -> end - st            (days)
  - Clauses DuckDB does not understand are stripped: COMMENT '...',
    ALTER TABLE (constraints, comments, tags), USE CATALOG, DROP, the
    YAML metric view. The CHECK constraint and the PK/FK rules are
    instead verified as queries below.
What this proves: the transformation LOGIC and the numbers.
What it cannot prove: Databricks-specific syntax (read_files, SET TAGS,
metric view YAML). That is checked when the files run in Databricks.

Usage:  python tests/local_test.py      (from the repo root)
"""
import re
import sys
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
SQL = ROOT / "sql"

con = duckdb.connect()
con.execute("ATTACH ':memory:' AS workspace")
con.execute("USE workspace")
for schema in ["bronze", "silver", "silver_plus", "gold", "platinum"]:
    con.execute(f"CREATE SCHEMA {schema}")

# Databricks function shims
con.execute("CREATE MACRO xxhash64(a) AS hash(a), (a, b) AS hash(a, b), (a, b, c) AS hash(a, b, c)")
con.execute("CREATE MACRO try_to_date(x) AS TRY_CAST(x AS DATE)")
con.execute("CREATE MACRO dbx_datediff(e, s) AS (e - s)")

# Bronze: every column as VARCHAR, RFC 4180 quoting ("" inside quotes)
for t in ["dm", "ae", "sv", "ex", "ds"]:
    con.execute(f"""CREATE TABLE bronze.{t} AS
        SELECT * FROM read_csv('{(DATA / f"{t}.csv").as_posix()}',
                               header = true, all_varchar = true, quote = '"', escape = '"')""")


def split_statements(text: str):
    """Split on ';' outside quotes, -- comments and $$ blocks."""
    out, buf, i, n = [], [], 0, len(text)
    in_str = in_dollar = False
    while i < n:
        c = text[i]
        if not in_str and not in_dollar and text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j == -1 else j
            continue
        if not in_str and text.startswith("$$", i):
            in_dollar = not in_dollar
            buf.append("$$"); i += 2
            continue
        if not in_dollar and c == "'":
            in_str = not in_str
        if c == ";" and not in_str and not in_dollar:
            out.append("".join(buf).strip()); buf = []
        else:
            buf.append(c)
        i += 1
    if "".join(buf).strip():
        out.append("".join(buf).strip())
    return [s for s in out if s]


def to_duckdb(stmt: str):
    s = stmt.strip()
    head = s.upper()
    if not head.startswith("CREATE OR REPLACE"):
        return None                      # ALTER / DROP / USE / SELECT: skipped
    if "WITH METRICS" in head:
        return None                      # metric view: Databricks only
    s = re.sub(r"\bCOMMENT\s+'(?:[^']|'')*'", "", s)   # table/view comments
    s = re.sub(r"\bdatediff\(", "dbx_datediff(", s)
    s = s.replace("current_timestamp()", "current_timestamp")
    s = s.replace("current_date()", "current_date")
    return s


for f in ["01_silver.sql", "02_silver_plus.sql", "03_gold.sql", "04_platinum.sql"]:
    for stmt in split_statements((SQL / f).read_text(encoding="utf-8")):
        q = to_duckdb(stmt)
        if q:
            try:
                con.execute(q)
            except Exception as e:
                print(f"\nFAILED in {f}:\n{q[:300]}...\n{e}")
                sys.exit(1)

# ---------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------
failures = []


def val(sql):
    return con.sql(sql).fetchall()[0][0]


def check(name, sql, expected):
    got = val(sql)
    ok = got == expected
    if not ok:
        failures.append(name)
    print(f"  [{'PASS' if ok else 'FAIL'}] {name}: {got}" + ("" if ok else f" (expected {expected})"))


def show(title, sql):
    print(f"\n{title}")
    rel = con.sql(sql)
    cols = rel.columns
    for row in rel.fetchall():
        print("   ", dict(zip(cols, row)))


print("\n== Row counts: bronze -> silver -> gold")
for t, exp in [("bronze.dm", 306), ("bronze.ae", 1191), ("bronze.sv", 3559), ("bronze.ex", 591), ("bronze.ds", 596),
               ("silver.study", 1), ("silver.site", 17), ("silver.subject", 306), ("silver.visit", 3559),
               ("silver.exposure", 591), ("silver.adverse_event", 1191),
               ("gold.dim_site", 17), ("gold.dim_subject", 306), ("gold.fact_adverse_event", 1191),
               ("gold.fact_site_enrollment", 17)]:
    check(t, f"SELECT COUNT(*) FROM {t}", exp)

print("\n== Bronze parsing (RFC 4180 doubled quotes)")
check("DS verbatim with embedded quotes parsed intact",
      "SELECT COUNT(*) FROM bronze.ds WHERE DSTERM = 'PT FINDS PATCHES\"INCONVENIENT & ITCHY;PT PREFERS''PILLS''\"'", 1)
check("no row has a shifted DSCAT value",
      "SELECT COUNT(*) FROM bronze.ds WHERE DSCAT NOT IN ('DISPOSITION EVENT','OTHER EVENT')", 0)

print("\n== Surrogate keys unique (PKs are informational, so we test them)")
for t, k in [("silver.study", "study_sk"), ("silver.site", "site_sk"), ("silver.subject", "subject_sk"),
             ("silver.visit", "visit_sk"), ("silver.exposure", "exposure_sk"), ("silver.adverse_event", "ae_sk"),
             ("silver.subject_status_history", "status_event_sk"),
             ("gold.dim_meddra_term", "meddra_sk"), ("gold.dim_subject", "subject_sk"),
             ("gold.fact_adverse_event", "ae_sk"), ("gold.fact_site_enrollment", "site_sk")]:
    check(f"{t}.{k} duplicates", f"SELECT COUNT(*) - COUNT(DISTINCT {k}) FROM {t}", 0)
    check(f"{t}.{k} nulls", f"SELECT COUNT(*) FROM {t} WHERE {k} IS NULL", 0)
check("silver_plus xref (source_system, source_subject_id) duplicates",
      "SELECT COUNT(*) - COUNT(DISTINCT (source_system, source_subject_id)) FROM silver_plus.subject_enterprise_xref", 0)

print("\n== Natural keys unique")
check("subject: usubjid", "SELECT COUNT(*) - COUNT(DISTINCT usubjid) FROM silver.subject", 0)
check("adverse_event: usubjid + ae_sequence",
      "SELECT COUNT(*) - COUNT(DISTINCT (usubjid, ae_sequence)) FROM silver.adverse_event", 0)
check("visit: usubjid + visit_number + visit_start_date",
      "SELECT COUNT(*) - COUNT(DISTINCT (usubjid, visit_number, visit_start_date)) FROM silver.visit", 0)
check("visit: usubjid + visit_number alone is NOT unique (known source quirk)",
      "SELECT COUNT(*) - COUNT(DISTINCT (usubjid, visit_number)) FROM silver.visit", 1)
check("site has a single country", "SELECT COUNT(*) FROM (SELECT SITEID FROM bronze.dm GROUP BY SITEID HAVING COUNT(DISTINCT COUNTRY) > 1)", 0)
check("dim_meddra_term: PT+SOC has one HLT/HLGT",
      "SELECT COUNT(*) FROM (SELECT meddra_preferred_term, meddra_system_organ_class FROM gold.dim_meddra_term GROUP BY ALL HAVING COUNT(*) > 1)", 0)

print("\n== Orphans (FKs are informational, so we test them)")
for child, parent, k in [("silver.site", "silver.study", "study_sk"), ("silver.subject", "silver.site", "site_sk"),
                         ("silver.visit", "silver.subject", "subject_sk"), ("silver.exposure", "silver.subject", "subject_sk"),
                         ("silver.adverse_event", "silver.subject", "subject_sk"),
                         ("silver.subject_status_history", "silver.subject", "subject_sk"),
                         ("silver_plus.subject_enterprise_xref", "silver.subject", "subject_sk"),
                         ("gold.fact_adverse_event", "gold.dim_subject", "subject_sk"),
                         ("gold.fact_adverse_event", "gold.dim_meddra_term", "meddra_sk"),
                         ("gold.fact_adverse_event", "gold.dim_site", "site_sk"),
                         ("gold.dim_subject", "gold.dim_site", "site_sk")]:
    check(f"{child} -> {parent}",
          f"SELECT COUNT(*) FROM {child} c WHERE NOT EXISTS (SELECT 1 FROM {parent} p WHERE p.{k} = c.{k})", 0)

print("\n== Dates")
check("CHECK rule: AE end before start (complete dates)",
      "SELECT COUNT(*) FROM silver.adverse_event WHERE end_date < start_date", 0)
check("AE partial start dates (flag)", "SELECT COUNT(*) FROM silver.adverse_event WHERE start_date_partial_flag", 26)
check("  of which precision MONTH", "SELECT COUNT(*) FROM silver.adverse_event WHERE start_date_precision = 'MONTH'", 15)
check("  of which precision YEAR", "SELECT COUNT(*) FROM silver.adverse_event WHERE start_date_precision = 'YEAR'", 11)
check("every AE has an imputed start date", "SELECT COUNT(*) FROM silver.adverse_event WHERE start_date_imputed IS NULL", 0)
check("complete start_date NULL exactly when partial",
      "SELECT COUNT(*) FROM silver.adverse_event WHERE (start_date IS NULL) <> start_date_partial_flag", 0)
check("AE without end date (ongoing / not recorded)", "SELECT COUNT(*) FROM silver.adverse_event WHERE end_date IS NULL", 473)
check("subjects whose reference start <> first dose",
      "SELECT COUNT(*) FROM silver.subject WHERE reference_start_date IS DISTINCT FROM first_exposure_date", 0)
check("screen failure <=> no first dose",
      "SELECT COUNT(*) FROM silver.subject WHERE is_screen_failure <> (first_exposure_date IS NULL)", 0)
check("placebo dose after rounding is 0",
      "SELECT COUNT(*) FROM silver.exposure WHERE treatment = 'PLACEBO' AND dose <> 0", 0)

print("\n== Subject lifecycle (status history)")
check("every subject has a SCREENED row",
      "SELECT COUNT(DISTINCT subject_sk) FROM silver.subject_status_history WHERE lifecycle_status = 'SCREENED'", 306)
check("every subject has exactly one final status",
      "SELECT COUNT(*) FROM (SELECT subject_sk FROM silver.subject_status_history WHERE status_order = 3 GROUP BY 1 HAVING COUNT(*) = 1)", 306)
check("exactly one current status per subject",
      "SELECT COUNT(*) FROM (SELECT subject_sk FROM silver.subject_status_history WHERE is_current GROUP BY 1 HAVING COUNT(*) = 1)", 306)
check("valid_to never before valid_from",
      "SELECT COUNT(*) FROM silver.subject_status_history WHERE valid_to_date < valid_from_date", 0)
check("current status is the final (order 3) status",
      "SELECT COUNT(*) FROM silver.subject_status_history WHERE is_current AND status_order <> 3", 0)

print("\n== Treatment-emergent rule")

show("TEAE by start date precision",
     "SELECT start_date_precision, COUNT(*) AS aes, COUNT(*) FILTER (WHERE is_treatment_emergent) AS teae "
     "FROM gold.fact_adverse_event GROUP BY ALL ORDER BY aes DESC")
show("Partial-date AEs where conservative rule and naive first-of-period imputation DISAGREE",
     "SELECT f.usubjid, f.ae_sequence, a.start_date_original, s.first_exposure_date, f.is_treatment_emergent AS conservative, "
     "(f.start_date_imputed >= s.first_exposure_date) AS naive_imputed "
     "FROM gold.fact_adverse_event f JOIN silver.subject s USING (subject_sk) JOIN silver.adverse_event a USING (ae_sk) "
     "WHERE f.start_date_partial_flag AND f.is_treatment_emergent <> (f.start_date_imputed >= s.first_exposure_date)")
check("AEs in never-dosed subjects flagged TEAE",
      "SELECT COUNT(*) FROM gold.fact_adverse_event f JOIN gold.dim_subject d USING (subject_sk) "
      "WHERE NOT d.is_treated AND f.is_treatment_emergent", 0)
check("complete-date TEAEs with negative days_from_first_dose",
      "SELECT COUNT(*) FROM gold.fact_adverse_event WHERE is_treatment_emergent AND days_from_first_dose < 0", 0)

print("\n== Silver+ crosswalk")
show("rows per source system", "SELECT source_system, is_synthetic, COUNT(*) AS n FROM silver_plus.subject_enterprise_xref GROUP BY ALL ORDER BY 1")
check("EDC rows never synthetic", "SELECT COUNT(*) FROM silver_plus.subject_enterprise_xref WHERE source_system = 'EDC' AND is_synthetic", 0)
check("non-EDC rows always synthetic", "SELECT COUNT(*) FROM silver_plus.subject_enterprise_xref WHERE source_system <> 'EDC' AND NOT is_synthetic", 0)
check("one enterprise ID per subject",
      "SELECT COUNT(*) FROM (SELECT subject_sk FROM silver_plus.subject_enterprise_xref GROUP BY 1 HAVING COUNT(DISTINCT enterprise_subject_id) <> 1)", 0)

print("\n== Gold results")
show("Population", "SELECT COUNT(*) AS subjects, COUNT(*) FILTER (WHERE is_screen_failure) AS screen_failures, "
     "COUNT(*) FILTER (WHERE is_enrolled) AS enrolled, COUNT(*) FILTER (WHERE is_treated) AS treated FROM gold.dim_subject")
show("Planned vs actual arm (safety uses actual)", "SELECT planned_arm, actual_arm, COUNT(*) AS n FROM gold.dim_subject GROUP BY ALL ORDER BY ALL")
show("Disposition", "SELECT disposition_status, COUNT(*) AS n FROM gold.dim_subject GROUP BY ALL ORDER BY n DESC")
show("Metric 1: % treated subjects with >= 1 TEAE, by actual arm",
     "SELECT actual_arm, SUM(subjects_treated) AS treated, SUM(subjects_with_teae) AS with_teae, "
     "ROUND(100.0 * SUM(subjects_with_teae) / SUM(subjects_treated), 1) AS pct "
     "FROM platinum.v_trial_metrics_by_site_arm WHERE subjects_treated > 0 GROUP BY ALL ORDER BY 1")
show("Metric 1: study level",
     "SELECT SUM(subjects_treated) AS treated, SUM(subjects_with_teae) AS with_teae, "
     "ROUND(100.0 * SUM(subjects_with_teae) / SUM(subjects_treated), 1) AS pct FROM platinum.v_trial_metrics_by_site_arm")
show("Why ratios need a metric view: averaging site-level % gives a different (wrong) answer",
     "SELECT ROUND(AVG(pct), 1) AS avg_of_site_pcts FROM (SELECT site_id, 100.0 * SUM(subjects_with_teae) / SUM(subjects_treated) AS pct "
     "FROM platinum.v_trial_metrics_by_site_arm GROUP BY site_id HAVING SUM(subjects_treated) > 0)")
show("Metric 2: enrollment per site",
     "SELECT d.site_id, f.subjects_screened, f.subjects_enrolled, f.subjects_completed, f.subjects_discontinued, "
     "f.first_subject_in_date, f.last_subject_in_date FROM gold.fact_site_enrollment f JOIN gold.dim_site d USING (site_sk) "
     "ORDER BY f.subjects_enrolled DESC")
show("Metric 2: study level",
     "SELECT SUM(subjects_enrolled) AS enrolled, COUNT(*) FILTER (WHERE subjects_enrolled > 0) AS active_sites, "
     "ROUND(SUM(subjects_enrolled) / COUNT(*) FILTER (WHERE subjects_enrolled > 0), 1) AS avg_enrolled_per_active_site "
     "FROM gold.fact_site_enrollment")
check("enrollment snapshot reconciles to dim_subject",
      "SELECT (SELECT SUM(subjects_enrolled) FROM gold.fact_site_enrollment) - (SELECT COUNT(*) FROM gold.dim_subject WHERE is_enrolled)", 0)
check("screened = enrolled + screen failed (every site)",
      "SELECT COUNT(*) FROM gold.fact_site_enrollment WHERE subjects_screened <> subjects_enrolled + subjects_screen_failed", 0)

print("\n== sql/05_queries.sql: portable queries executed locally")
SKIP = ("MEASURE(", "information_schema", "_rescued_data", "DESCRIBE", "VERSION AS OF")
for i, stmt in enumerate(split_statements((SQL / "05_queries.sql").read_text(encoding="utf-8")), 1):
    head = stmt.lstrip().upper()
    if not (head.startswith("SELECT") or head.startswith("WITH")) or any(k in stmt for k in SKIP):
        continue
    try:
        rows = con.sql(stmt.replace("datediff(", "dbx_datediff(")).fetchall()
        print(f"  [RAN ] statement {i:>2}: {len(rows)} row(s); first: {rows[0] if rows else None}")
    except Exception as e:
        failures.append(f"05_queries statement {i}")
        print(f"  [FAIL] statement {i}: {e}")

print("\n" + ("ALL CHECKS PASSED" if not failures else f"{len(failures)} CHECK(S) FAILED: {failures}"))
sys.exit(1 if failures else 0)
