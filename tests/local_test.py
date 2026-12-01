"""
Local validation of the clinical data model, before anything runs in Databricks.

Steps
  1. Load the 5 SDTM CSVs into DuckDB as all-VARCHAR tables (same as bronze).
  2. Execute the REAL CREATE statements from sql/01..04.
  3. Run four kinds of checks and write an explained report to
     docs/validation_report.md.

Check kinds
  INDEPENDENT  The expected value is recomputed in plain Python straight from
               the raw CSVs (csv module, no SQL, no DuckDB). If the SQL model and
               this second, separate implementation agree, a shared bug is
               unlikely. Some checks use the data provider's own derived
               variables (AESTDY) as a third source of truth.
  STRUCTURAL   Rules any correct model must satisfy: unique keys, no orphans,
               grain preserved, valid date order. Unity Catalog does not
               enforce PK/FK, so these checks ARE the enforcement.
  NEGATIVE     Bad data is deliberately injected into a copy of the tables and
               the real check / real SQL must catch it. Proves the checks can
               fail (a check that can never fail proves nothing).
  FINDING      Source data issues discovered while testing. They are reported
               with exact counts and do not fail the run, because the model
               keeps source data as delivered and flags it.

How the Databricks SQL runs on DuckDB (small, explicit shims):
  xxhash64(...) -> DuckDB hash(...)    same determinism, different values
  try_to_date(x) -> TRY_CAST(x AS DATE)
  datediff(end, start) -> end - start (days)
  COMMENT '...' clauses, ALTER/DROP/USE statements and the YAML metric view
  are skipped. Databricks-only syntax (read_files, SET TAGS, metric view) is
  NOT proven here; it is proven by running sql/ in Databricks.

Usage:  python tests/local_test.py      (from the repo root)
"""
import csv
import datetime as dt
import re
import sys
from collections import Counter, defaultdict
from pathlib import Path

import duckdb

ROOT = Path(__file__).resolve().parent.parent
DATA = ROOT / "data"
SQL = ROOT / "sql"
REPORT = ROOT / "docs" / "validation_report.md"
DOMAINS = ["dm", "ae", "sv", "ex", "ds"]

# =====================================================================
# 1. Build the model in DuckDB from the real SQL files
# =====================================================================
con = duckdb.connect()
con.execute("ATTACH ':memory:' AS workspace")
con.execute("USE workspace")
for schema in ["bronze", "silver", "silver_plus", "gold", "platinum", "neg"]:
    con.execute(f"CREATE SCHEMA {schema}")
con.execute("CREATE MACRO xxhash64(a) AS hash(a), (a, b) AS hash(a, b), (a, b, c) AS hash(a, b, c)")
con.execute("CREATE MACRO try_to_date(x) AS TRY_CAST(x AS DATE)")
con.execute("CREATE MACRO dbx_datediff(e, s) AS (e - s)")

for t in DOMAINS:
    con.execute(f"""CREATE TABLE bronze.{t} AS
        SELECT * FROM read_csv('{(DATA / f"{t}.csv").as_posix()}',
                               header = true, all_varchar = true, quote = '"', escape = '"')""")


def split_statements(text: str):
    """Split SQL on ';' outside quotes, -- comments and $$ blocks."""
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
    if not head.startswith("CREATE OR REPLACE") or "WITH METRICS" in head:
        return None
    s = re.sub(r"\bCOMMENT\s+'(?:[^']|'')*'", "", s)
    s = re.sub(r"\bdatediff\(", "dbx_datediff(", s)
    return s.replace("current_timestamp()", "current_timestamp").replace("current_date()", "current_date")


BUILD = {}   # file -> list of runnable statements (reused by negative tests)
for f in ["01_silver.sql", "02_silver_plus.sql", "03_gold.sql", "04_platinum.sql"]:
    BUILD[f] = [q for q in (to_duckdb(s) for s in split_statements((SQL / f).read_text(encoding="utf-8"))) if q]
    for q in BUILD[f]:
        try:
            con.execute(q)
        except Exception as e:
            print(f"BUILD FAILED in {f}:\n{q[:300]}\n{e}")
            sys.exit(1)
QUERIES = split_statements((SQL / "05_queries.sql").read_text(encoding="utf-8"))


def one(sql):
    return con.sql(sql).fetchall()[0][0]


def rows(sql):
    return con.sql(sql).fetchall()


# =====================================================================
# 2. Independent reference: the raw CSVs read with Python's csv module
# =====================================================================
RAW = {t: list(csv.DictReader(open(DATA / f"{t}.csv", encoding="utf-8", newline=""))) for t in DOMAINS}
DM = {r["USUBJID"]: r for r in RAW["dm"]}
d = lambda s: dt.date.fromisoformat(s[:10]) if s and len(s) >= 10 else None
first_dose = {u: d(r["RFXSTDTC"]) for u, r in DM.items()}
screen_fail = {u for u, r in DM.items() if r["ARMCD"] == "Scrnfail"}


def py_teae(r):
    """Same business rule, written separately in plain Python."""
    fd, s = first_dose[r["USUBJID"]], r["AESTDTC"]
    if fd is None:
        return False
    if len(s) >= 10:
        return d(s) >= fd
    if len(s) == 7:
        return (int(s[:4]), int(s[5:7])) >= (fd.year, fd.month)
    if len(s) == 4:
        return int(s) >= fd.year
    return True


# =====================================================================
# 3. Check machinery
# =====================================================================
RESULTS = []


def record(cid, kind, what, why, expected, got, ok=None):
    ok = (expected == got) if ok is None else ok
    RESULTS.append(dict(id=cid, kind=kind, what=what, why=why, expected=expected, got=got, ok=ok))
    tag = "INFO" if kind == "FINDING" else ("PASS" if ok else "FAIL")
    print(f"  [{tag}] {cid:<4} {what}: got {got}" + ("" if ok or kind == "FINDING" else f"  (expected {expected})"))


def section(title):
    RESULTS.append(dict(section=title))
    print(f"\n== {title}")


# ---------------------------------------------------------------------
section("1. Bronze: data loaded unchanged")
# ---------------------------------------------------------------------
for t in DOMAINS:
    record(f"B1.{t}", "INDEPENDENT", f"bronze.{t} row count = rows in {t}.csv",
           "No rows lost or duplicated on load. Expected value counted by Python, not SQL.",
           len(RAW[t]), one(f"SELECT COUNT(*) FROM bronze.{t}"))
diff_cells = total_cells = 0
for t in DOMAINS:
    header = list(RAW[t][0].keys())
    py_rows = Counter(tuple(r[c] for c in header) for r in RAW[t])
    db_rows = Counter(tuple("" if v is None else v for v in row)
                      for row in rows(f"SELECT {', '.join(header)} FROM bronze.{t}"))
    total_cells += sum(py_rows.values()) * len(header)
    diff_cells += sum((py_rows - db_rows).values()) + sum((db_rows - py_rows).values())
record("B2", "INDEPENDENT", f"rows differing between bronze and the raw CSVs (all {total_cells:,} cells compared)",
       "Proves bronze is byte-for-byte the source text, incl. partial dates like '2012-02' and the DS verbatim "
       "with doubled quotes (\"\"), which a wrong CSV escape setting would split or shift.",
       0, diff_cells)

# ---------------------------------------------------------------------
section("2. Silver: keys and grain")
# ---------------------------------------------------------------------
KEYS = [("silver.study", "study_sk", "study_id"),
        ("silver.site", "site_sk", "study_id, site_id"),
        ("silver.subject", "subject_sk", "usubjid"),
        ("silver.visit", "visit_sk", "usubjid, visit_number, visit_start_date"),
        ("silver.exposure", "exposure_sk", "usubjid, exposure_sequence"),
        ("silver.adverse_event", "ae_sk", "usubjid, ae_sequence"),
        ("silver.subject_status_history", "status_event_sk", "usubjid, lifecycle_status")]
for t, sk, nk in KEYS:
    n, n_sk, n_nk, n_null = rows(f"SELECT COUNT(*), COUNT(DISTINCT {sk}), COUNT(DISTINCT ({nk})), "
                                 f"COUNT(*) FILTER (WHERE {sk} IS NULL) FROM {t}")[0]
    record(f"S1.{t.split('.')[1][:7]}", "STRUCTURAL",
           f"{t}: rows / distinct surrogate key / distinct natural key ({nk}) / null keys",
           "Primary key is not enforced in Unity Catalog, so uniqueness is tested. Surrogate count = natural key "
           "count = row count also proves the hash produced no collisions.",
           (n, n, n, 0), (n, n_sk, n_nk, n_null))
record("S2", "INDEPENDENT", "subject/visit-number pairs that repeat in sv.csv",
       "Visit number alone is not a valid key. Counted in Python. This is why visit_sk includes the visit date.",
       [("01-711-1143", "9.2")],
       sorted(k for k, v in Counter((r["USUBJID"], r["VISITNUM"]) for r in RAW["sv"]).items() if v > 1))
sites = defaultdict(set)
for r in RAW["dm"]:
    sites[r["SITEID"]].add(r["COUNTRY"])
record("S3", "INDEPENDENT", "sites with more than one country in dm.csv",
       "site.country_code uses MAX(COUNTRY); that is only safe if each site has one country.",
       0, sum(1 for v in sites.values() if len(v) > 1))
hier = defaultdict(set)
for r in RAW["ae"]:
    hier[(r["AEDECOD"], r["AESOC"])].add((r["AEHLT"], r["AEHLGT"]))
record("S4", "INDEPENDENT", "PT+SOC combinations with more than one HLT/HLGT in ae.csv",
       "dim_meddra_term grain is PT within SOC. If a PT mapped to two HLTs, the dimension would have duplicate keys.",
       0, sum(1 for v in hier.values() if len(v) > 1))
record("S5", "STRUCTURAL", "gold.dim_meddra_term rows = distinct PT+SOC in ae.csv",
       "Dimension has exactly one row per term, none lost.",
       len(hier), one("SELECT COUNT(*) FROM gold.dim_meddra_term"))

# ---------------------------------------------------------------------
section("3. Referential integrity (foreign keys are informational, so tested)")
# ---------------------------------------------------------------------
FKS = [("silver.site", "silver.study", "study_sk"), ("silver.subject", "silver.site", "site_sk"),
       ("silver.visit", "silver.subject", "subject_sk"), ("silver.exposure", "silver.subject", "subject_sk"),
       ("silver.adverse_event", "silver.subject", "subject_sk"),
       ("silver.subject_status_history", "silver.subject", "subject_sk"),
       ("silver_plus.subject_enterprise_xref", "silver.subject", "subject_sk"),
       ("gold.dim_subject", "gold.dim_site", "site_sk"),
       ("gold.fact_adverse_event", "gold.dim_subject", "subject_sk"),
       ("gold.fact_adverse_event", "gold.dim_site", "site_sk"),
       ("gold.fact_adverse_event", "gold.dim_meddra_term", "meddra_sk"),
       ("gold.fact_site_enrollment", "gold.dim_site", "site_sk")]
for i, (c, p, k) in enumerate(FKS, 1):
    record(f"R{i}", "STRUCTURAL", f"orphans {c} -> {p}",
           "Every child row must point to an existing parent, otherwise joins silently drop rows.",
           0, one(f"SELECT COUNT(*) FROM {c} x WHERE NOT EXISTS (SELECT 1 FROM {p} y WHERE y.{k} = x.{k})"))

# ---------------------------------------------------------------------
section("4. Dates and partial dates")
# ---------------------------------------------------------------------
py_prec = Counter({10: "DAY", 7: "MONTH", 4: "YEAR"}.get(len(r["AESTDTC"]), "OTHER") for r in RAW["ae"])
db_prec = dict(rows("SELECT start_date_precision, COUNT(*) FROM silver.adverse_event GROUP BY 1"))
record("D1", "INDEPENDENT", "AE start-date precision counts (Python on raw text vs model)",
       "Partial dates are detected correctly: none lost, none mis-classified.",
       dict(py_prec), db_prec)
expected_imp = {}
for r in RAW["ae"]:
    s = r["AESTDTC"]
    expected_imp[(r["USUBJID"], int(float(r["AESEQ"])))] = (
        d(s) if len(s) >= 10 else dt.date(int(s[:4]), int(s[5:7]), 1) if len(s) == 7 else dt.date(int(s), 1, 1))
got_imp = {(u, q): v for u, q, v in rows("SELECT usubjid, ae_sequence, start_date_imputed FROM silver.adverse_event")}
record("D2", "INDEPENDENT", "AEs whose imputed start date differs from the rule (YYYY-MM -> 1st, YYYY -> 1 Jan)",
       "Every one of 1,191 imputed dates recomputed in Python and compared one by one.",
       0, sum(1 for k, v in expected_imp.items() if got_imp.get(k) != v))
record("D3", "STRUCTURAL", "partial AEs that still have a value in the complete-only start_date column",
       "start_date must be NULL when the source was partial, so no one mistakes an imputed date for a real one.",
       0, one("SELECT COUNT(*) FROM silver.adverse_event WHERE start_date_partial_flag AND start_date IS NOT NULL"))
record("D4", "INDEPENDENT", "AEs ending before they start (complete dates, Python on raw CSV)",
       "This is the enforced CHECK rule. If any source row broke it, ADD CONSTRAINT would fail in Databricks.",
       0, sum(1 for r in RAW["ae"] if len(r["AESTDTC"]) >= 10 and len(r["AEENDTC"]) >= 10
              and r["AEENDTC"][:10] < r["AESTDTC"][:10]))
record("D5", "STRUCTURAL", "exposure intervals ending before they start",
       "Same date-order sanity for dosing records.",
       0, one("SELECT COUNT(*) FROM silver.exposure WHERE end_date < start_date"))
record("D6", "INDEPENDENT", "subjects whose RFSTDTC differs from RFXSTDTC (Python)",
       "We use reference start as 'subject in' and first dose for TEAE. Equal here, so both meanings agree.",
       0, sum(1 for r in RAW["dm"] if r["RFSTDTC"] != r["RFXSTDTC"]))
mism = []
for u, q, days in rows("SELECT usubjid, ae_sequence, days_from_first_dose FROM gold.fact_adverse_event "
                       "WHERE days_from_first_dose IS NOT NULL"):
    src = next(r for r in RAW["ae"] if r["USUBJID"] == u and int(float(r["AESEQ"])) == q)
    sdtm_day = days + 1 if days >= 0 else days        # SDTM study day has no day 0
    if src["AESTDY"] and int(float(src["AESTDY"])) != sdtm_day:
        mism.append(f"{u} AESEQ {q}: model day {sdtm_day}, source AESTDY {int(float(src['AESTDY']))}")
record("D7", "INDEPENDENT", "AEs where our date arithmetic disagrees with the provider's own AESTDY",
       "A third source of truth: the data provider derived AESTDY. Agreement on 1,164 of 1,165 complete dates "
       "proves our date parsing and day counts. The 1 disagreement is a source error (see F1).",
       ["01-716-1063 AESEQ 1: model day 1, source AESTDY 366"], mism)

# ---------------------------------------------------------------------
section("5. Treatment-emergent rule")
# ---------------------------------------------------------------------
record("T1", "INDEPENDENT", "number of treatment-emergent AEs (Python rule vs SQL rule)",
       "The TEAE rule written twice, separately. Same answer means the SQL implements the stated rule.",
       sum(py_teae(r) for r in RAW["ae"]),
       one("SELECT COUNT(*) FROM gold.fact_adverse_event WHERE is_treatment_emergent"))
py_flags = {(r["USUBJID"], int(float(r["AESEQ"]))): py_teae(r) for r in RAW["ae"]}
db_flags = {(u, q): f for u, q, f in rows("SELECT usubjid, ae_sequence, is_treatment_emergent FROM gold.fact_adverse_event")}
record("T2", "INDEPENDENT", "individual AEs where the Python and SQL TEAE flag disagree",
       "Row-by-row, not just the total: totals can match by coincidence.",
       0, sum(1 for k in py_flags if py_flags[k] != db_flags.get(k)))
record("T3", "INDEPENDENT", "complete-date AEs where our TEAE flag disagrees with source AESTDY >= 1",
       "Independent of our date maths: by SDTM convention, study day >= 1 means on/after first dose.",
       0, sum(1 for r in RAW["ae"] if len(r["AESTDTC"]) >= 10 and r["AESTDY"]
              and (int(float(r["AESTDY"])) >= 1) != db_flags[(r["USUBJID"], int(float(r["AESEQ"])))]))
record("T4", "STRUCTURAL", "TEAEs in subjects who were never dosed",
       "An AE cannot be treatment-emergent without treatment.",
       0, one("SELECT COUNT(*) FROM gold.fact_adverse_event f JOIN gold.dim_subject s USING (subject_sk) "
              "WHERE f.is_treatment_emergent AND NOT s.is_treated"))
record("T5", "STRUCTURAL", "fact_adverse_event rows = silver.adverse_event rows",
       "Grain check: the join to subject did not duplicate or drop AEs.",
       one("SELECT COUNT(*) FROM silver.adverse_event"), one("SELECT COUNT(*) FROM gold.fact_adverse_event"))

# ---------------------------------------------------------------------
section("6. Subject lifecycle (status history)")
# ---------------------------------------------------------------------
py_disp = Counter("COMPLETED" if r["DSDECOD"] == "COMPLETED" else "SCREEN_FAILED" if r["DSDECOD"] == "SCREEN FAILURE"
                  else "DISCONTINUED" for r in RAW["ds"] if r["DSCAT"] == "DISPOSITION EVENT")
record("L1", "INDEPENDENT", "final status counts (Python on ds.csv vs model)",
       "Disposition mapping (COMPLETED / DISCONTINUED / SCREEN_FAILED) is correct.",
       dict(py_disp), dict(rows("SELECT disposition_status, COUNT(*) FROM gold.dim_subject GROUP BY 1")))
record("L2", "STRUCTURAL", "subjects with exactly one SCREENED, one final and one current status",
       "Every subject has a complete, unambiguous lifecycle.",
       306, one("SELECT COUNT(*) FROM (SELECT subject_sk FROM silver.subject_status_history GROUP BY 1 "
                "HAVING COUNT(*) FILTER (WHERE lifecycle_status = 'SCREENED') = 1 "
                "AND COUNT(*) FILTER (WHERE status_order = 3) = 1 AND COUNT(*) FILTER (WHERE is_current) = 1)"))
record("L3", "STRUCTURAL", "status intervals out of order (valid_to before valid_from)",
       "Screening -> treatment -> disposition must be chronological.",
       0, one("SELECT COUNT(*) FROM silver.subject_status_history WHERE valid_to_date < valid_from_date"))
record("L4", "STRUCTURAL", "screen failures with ON_TREATMENT, or treated subjects without it",
       "Lifecycle agrees with the population flags.",
       0, one("SELECT COUNT(*) FROM gold.dim_subject s WHERE s.is_treated <> EXISTS (SELECT 1 FROM "
              "silver.subject_status_history h WHERE h.subject_sk = s.subject_sk AND h.lifecycle_status = 'ON_TREATMENT')"))

# ---------------------------------------------------------------------
section("7. Silver+ crosswalk")
# ---------------------------------------------------------------------
sae_subj = {r["USUBJID"] for r in RAW["ae"] if r["AESER"] == "Y"}
record("X1", "INDEPENDENT", "crosswalk rows per source system",
       "EDC and CTMS: one per subject. SAFETY: one per subject with a serious AE (counted in Python).",
       {"EDC": len(DM), "CTMS": len(DM), "SAFETY": len(sae_subj)},
       dict(rows("SELECT source_system, COUNT(*) FROM silver_plus.subject_enterprise_xref GROUP BY 1")))
record("X2", "STRUCTURAL", "rows where is_synthetic does not match the source system",
       "EDC must be real; CTMS and SAFETY must be labelled synthetic. Protects against passing off fake IDs.",
       0, one("SELECT COUNT(*) FROM silver_plus.subject_enterprise_xref WHERE is_synthetic <> (source_system <> 'EDC')"))
record("X3", "STRUCTURAL", "subjects with more than one enterprise ID, or IDs shared by two subjects",
       "The crosswalk's purpose: exactly one enterprise ID per person.",
       (0, 0), (one("SELECT COUNT(*) FROM (SELECT subject_sk FROM silver_plus.subject_enterprise_xref GROUP BY 1 "
                    "HAVING COUNT(DISTINCT enterprise_subject_id) > 1)"),
                one("SELECT COUNT(*) FROM (SELECT enterprise_subject_id FROM silver_plus.subject_enterprise_xref "
                    "GROUP BY 1 HAVING COUNT(DISTINCT subject_sk) > 1)")))

# ---------------------------------------------------------------------
section("8. Gold metrics reconciled to the raw data")
# ---------------------------------------------------------------------
py_site = defaultdict(lambda: [0, 0, 0])   # screened, enrolled, completed
disp = {r["USUBJID"]: r["DSDECOD"] for r in RAW["ds"] if r["DSCAT"] == "DISPOSITION EVENT"}
for u, r in DM.items():
    s = py_site[r["SITEID"]]
    s[0] += 1; s[1] += u not in screen_fail; s[2] += disp[u] == "COMPLETED"
db_site = {sid: [a, b, c] for sid, a, b, c in rows(
    "SELECT d.site_id, f.subjects_screened, f.subjects_enrolled, f.subjects_completed "
    "FROM gold.fact_site_enrollment f JOIN gold.dim_site d USING (site_sk)")}
record("G1", "INDEPENDENT", "sites where screened / enrolled / completed differ from Python",
       "Metric 2 (enrollment per site) checked for all 17 sites, not just the total.",
       0, sum(1 for k in py_site if py_site[k] != db_site.get(k)))
record("G2", "INDEPENDENT", "total enrolled (screen failures excluded)",
       "The first draft counted 306; the correct number excludes 52 screen failures.",
       len(DM) - len(screen_fail), one("SELECT SUM(subjects_enrolled) FROM gold.fact_site_enrollment"))
py_arm = defaultdict(lambda: [0, 0])
teae_subj = {r["USUBJID"] for r in RAW["ae"] if py_teae(r)}
for u, r in DM.items():
    if first_dose[u]:
        py_arm[r["ACTARM"]][0] += 1; py_arm[r["ACTARM"]][1] += u in teae_subj
py_pct = {a: (n, k, round(100 * k / n, 1)) for a, (n, k) in py_arm.items()}
db_pct = {a: (int(n), int(k), float(p)) for a, n, k, p in rows(
    "SELECT actual_arm, SUM(subjects_treated), SUM(subjects_with_teae), "
    "ROUND(100.0 * SUM(subjects_with_teae) / SUM(subjects_treated), 1) "
    "FROM platinum.v_trial_metrics_by_site_arm WHERE subjects_treated > 0 GROUP BY 1")}
record("G3", "INDEPENDENT", "Metric 1 by actual arm: (treated, with TEAE, %)",
       "Numerator, denominator and % recomputed in Python from raw DM + AE.",
       py_pct, db_pct)
tot_n, tot_k = sum(v[0] for v in py_arm.values()), sum(v[1] for v in py_arm.values())
record("G4", "INDEPENDENT", "Metric 1 study level: (treated, with TEAE, %)",
       "Study-level value from Python vs from the platinum view's counts.",
       (tot_n, tot_k, round(100 * tot_k / tot_n, 1)),
       tuple(rows("SELECT SUM(subjects_treated)::INT, SUM(subjects_with_teae)::INT, "
                  "ROUND(100.0 * SUM(subjects_with_teae) / SUM(subjects_treated), 1)::DOUBLE "
                  "FROM platinum.v_trial_metrics_by_site_arm")[0]))
avg_site = one("SELECT ROUND(AVG(p), 1) FROM (SELECT 100.0 * SUM(subjects_with_teae) / SUM(subjects_treated) AS p "
               "FROM platinum.v_trial_metrics_by_site_arm GROUP BY site_id HAVING SUM(subjects_treated) > 0)")
record("G5", "FINDING", "average of the 17 site-level TEAE % (the WRONG way to aggregate)",
       f"Gives {avg_site} instead of the correct {round(100 * tot_k / tot_n, 1)}. This is why ratios are defined "
       "once, as numerator/denominator, in the platinum metric view.",
       None, float(avg_site), ok=True)

# ---------------------------------------------------------------------
section("9. Negative tests: inject bad data, the checks must catch it")
# ---------------------------------------------------------------------
for t in ["subject", "adverse_event", "visit"]:
    con.execute(f"CREATE OR REPLACE TABLE neg.{t} AS SELECT * FROM silver.{t}")


def run_on_neg(sql):
    return con.sql(sql.replace("silver.", "neg.").replace("gold.", "neg.")).fetchall()


DQ_UNIQUE = next(q for q in QUERIES if "'subject' AS tbl" in q)
DQ_ORPHAN = next(q for q in QUERIES if "LEFT JOIN silver.subject s ON s.subject_sk = ae.subject_sk" in q)
DQ_DATES = next(q for q in QUERIES if "WHERE end_date < start_date" in q)
FACT_SQL = next(q for q in BUILD["03_gold.sql"] if "gold.fact_adverse_event" in q.split("AS")[0])

con.execute("INSERT INTO neg.adverse_event SELECT * REPLACE (hash('n1') AS ae_sk, 9001 AS ae_sequence, "
            "start_date - 3 AS end_date) FROM neg.adverse_event WHERE start_date IS NOT NULL LIMIT 1")
record("N1", "NEGATIVE", "inject 1 AE ending 3 days before it starts -> DQ4 query finds it",
       "Proves the date-rule check is not vacuous. (In Databricks the CHECK constraint would reject this write.)",
       1, len(run_on_neg(DQ_DATES)))
con.execute("INSERT INTO neg.subject SELECT * FROM neg.subject LIMIT 1")
record("N2", "NEGATIVE", "inject 1 duplicate subject -> DQ1 uniqueness query finds it",
       "Unity Catalog would accept this duplicate (PK not enforced); the query is what catches it.",
       1, len(run_on_neg(DQ_UNIQUE)))
con.execute("INSERT INTO neg.adverse_event SELECT * REPLACE (hash('n3') AS ae_sk, hash('ghost') AS subject_sk, "
            "9003 AS ae_sequence) FROM neg.adverse_event LIMIT 1")
record("N3", "NEGATIVE", "inject 1 AE for a non-existent subject -> DQ3 orphan query finds it",
       "Unity Catalog would accept this orphan (FK not enforced); the query catches it.",
       1, len(run_on_neg(DQ_ORPHAN)))
# Partial-date TEAE cases, run through the REAL gold fact SQL.
# Subject 01-701-1015: first dose 2014-01-02.
for tag, txt, prec, imp in [("n4", "2014-01", "MONTH", "2014-01-01"), ("n5", "2013-12", "MONTH", "2013-12-01"),
                            ("n6", "2014", "YEAR", "2014-01-01"), ("n7", "2014-01-01", "DAY", "2014-01-01")]:
    full = "start_date_imputed" if prec == "DAY" else "NULL"
    con.execute(f"INSERT INTO neg.adverse_event SELECT * REPLACE (hash('{tag}') AS ae_sk, "
                f"'{txt}' AS start_date_original, DATE '{imp}' AS start_date_imputed, "
                f"CAST({'DATE ' + repr(imp) if prec == 'DAY' else 'NULL'} AS DATE) AS start_date, "
                f"'{prec}' AS start_date_precision, {prec != 'DAY'} AS start_date_partial_flag, NULL AS end_date) "
                f"FROM neg.adverse_event WHERE usubjid = '01-701-1015' LIMIT 1")
con.execute("DELETE FROM neg.subject WHERE rowid IN (SELECT MAX(rowid) FROM neg.subject GROUP BY subject_sk HAVING COUNT(*) > 1)")
con.execute(FACT_SQL.replace("gold.fact_adverse_event", "neg.fact_adverse_event")
            .replace("silver.", "neg."))
got = dict(rows("SELECT start_date_original, is_treatment_emergent FROM neg.fact_adverse_event f "
                "JOIN neg.adverse_event a USING (ae_sk) WHERE a.ae_sk IN (hash('n4'), hash('n5'), hash('n6'), hash('n7'))"))
record("N4", "NEGATIVE", "partial-date TEAE cases for a subject first dosed 2014-01-02",
       "'2014-01' and '2014' could be on/after the dose -> TRUE (naive 1st-of-month imputation would say FALSE). "
       "'2013-12' is certainly before -> FALSE. Complete '2014-01-01' is the day before -> FALSE.",
       {"2014-01": True, "2013-12": False, "2014": True, "2014-01-01": False}, got)

# ---------------------------------------------------------------------
section("10. Source data findings (reported, model keeps data as delivered)")
# ---------------------------------------------------------------------
record("F1", "FINDING", "AE with inconsistent study day: 01-716-1063 AESEQ 1 (HYPERHIDROSIS)",
       "AESTDTC = 2013-05-09 = first dose date, so SDTM study day should be 1, but AESTDY = 366. AEDTC is also "
       "2013-05-09, so AESTDY is the likely error. TEAE is unaffected (day >= 1 either way). The model computes "
       "days from AESTDTC, not AESTDY. Action in real life: raise a data query.",
       None, 1, ok=True)
dup = Counter((r["USUBJID"], r["AEDECOD"], r["AESTDTC"], r["AEENDTC"]) for r in RAW["ae"])
dups = {k: v for k, v in dup.items() if v > 1}
same_spid = sum(1 for k in dups if len({r["AESPID"] for r in RAW["ae"]
                if (r["USUBJID"], r["AEDECOD"], r["AESTDTC"], r["AEENDTC"]) == k}) == 1)
record("F2", "FINDING", "AE records that repeat the same event (same subject, PT, start and end date)",
       f"{len(dups)} groups covering {sum(dups.values())} of {len(RAW['ae'])} records; {same_spid} groups share one "
       f"sponsor AE ID (AESPID) and differ mainly in collection date (AEDTC), outcome or severity: the same event "
       f"recorded again as it evolved. So 1,191 rows = AE records; collapsed, about {len(dup)} distinct events. "
       "Subject-level metrics (TEAE %) are unaffected; event counts count records. Kept as delivered (SDTM grain); "
       "collapsing events is an analysis rule (e.g. worst severity per event), not a modelling guess.",
       None, len(dups), ok=True)
record("F3", "FINDING", "MedDRA codes empty and HLT/HLGT are placeholders (e.g. HLT_0617)",
       "Public pilot limitation. Hierarchy kept as delivered and labelled in column comments.",
       None, sum(1 for r in RAW["ae"] if r["AEPTCD"]), ok=True)
record("F4", "FINDING", "placebo EXDOSE stored as 5.397605346934028e-79",
       "Float artifact of the SAS XPT -> CSV conversion. Silver keeps the text (dose_original) and rounds dose to 0.",
       None, sum(1 for r in RAW["ex"] if r["EXDOSE"].startswith("5.397605")), ok=True)

# ---------------------------------------------------------------------
section("11. sql/05_queries.sql executes")
# ---------------------------------------------------------------------
SKIP = ("MEASURE(", "information_schema", "_rescued_data", "DESCRIBE", "VERSION AS OF")
ran = failed = 0
for q in QUERIES:
    head = q.lstrip().upper()
    if not (head.startswith("SELECT") or head.startswith("WITH")) or any(k in q for k in SKIP):
        continue
    try:
        con.sql(q.replace("datediff(", "dbx_datediff(")).fetchall(); ran += 1
    except Exception as e:
        failed += 1; print("   ", e)
record("Q1", "STRUCTURAL", "portable analysis / DQ queries that ran without error",
       "Catches typos in the query file. Databricks-only queries (MEASURE, information_schema) are run in Databricks.",
       (ran + failed, 0), (ran, failed))

# =====================================================================
# 4. Summary and report
# =====================================================================
checks = [r for r in RESULTS if "id" in r and r["kind"] != "FINDING"]
fails = [r for r in checks if not r["ok"]]
kinds = Counter(r["kind"] for r in checks)
summary = (f"{len(checks)} checks: " + ", ".join(f"{v} {k.lower()}" for k, v in kinds.items())
           + f". {len(checks) - len(fails)} passed, {len(fails)} failed. "
           + f"{sum(1 for r in RESULTS if r.get('kind') == 'FINDING')} findings reported.")
print("\n" + summary)


def fmt(v):
    s = str(v).replace("|", "\\|")
    return s if len(s) < 140 else s[:137] + "..."


lines = ["# Validation report", "",
         "Generated by `python tests/local_test.py`. Do not edit by hand.", "",
         f"**{summary}**", "",
         "| Kind | Meaning |", "| --- | --- |",
         "| INDEPENDENT | Expected value recomputed in plain Python from the raw CSVs (no SQL), or taken from the data "
         "provider's own derived variables. Two separate implementations must agree. |",
         "| STRUCTURAL | Rules any correct model must satisfy: unique keys, no orphans, grain preserved, date order. "
         "PK/FK are not enforced in Unity Catalog, so these checks are the enforcement. |",
         "| NEGATIVE | Bad data is injected into a copy of the tables; the real query or real SQL must catch it. "
         "Proves the checks can fail. |",
         "| FINDING | Source data issue found while testing. Reported, does not fail the run. |", "",
         "Scope: proves transformation logic and numbers on DuckDB. Databricks-only syntax (read_files, tags, "
         "metric view) is proven by running `sql/` in Databricks.", ""]
for r in RESULTS:
    if "section" in r:
        lines += ["", f"## {r['section']}", "", "| ID | Kind | Check | Why it matters | Expected | Got | Result |",
                  "| --- | --- | --- | --- | --- | --- | --- |"]
    else:
        res = "info" if r["kind"] == "FINDING" else ("PASS" if r["ok"] else "**FAIL**")
        lines.append(f"| {r['id']} | {r['kind'].lower()} | {fmt(r['what'])} | {r['why'].replace('|', '/')} | "
                     f"{'' if r['expected'] is None else fmt(r['expected'])} | {fmt(r['got'])} | {res} |")
REPORT.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"Report written to {REPORT.relative_to(ROOT)}")
sys.exit(1 if fails else 0)
