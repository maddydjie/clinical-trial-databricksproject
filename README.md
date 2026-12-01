# Clinical Trial Data Model on Databricks

A small, end-to-end clinical trial data model built on **Databricks Free Edition** with **Unity Catalog**, following a five-layer medallion architecture: **Bronze → Silver → Silver+ → Gold → Platinum**.

The source is the public **CDISC SDTM pilot study CDISCPILOT01**, published by PhUSE: 306 subjects (52 screen failures, 254 randomised and treated) at 17 US sites in 3 arms (placebo, xanomeline low dose, xanomeline high dose), with 1,191 adverse event records (about 882 distinct events: the same event is often re-recorded as its outcome changes) and 3,559 visits. Five SDTM domains are used: DM, AE, SV, EX and DS.

The transformation logic is validated locally with DuckDB before it runs in Databricks: 57 checks (23 recomputed independently in plain Python from the raw CSVs, 30 structural, 4 negative tests with injected bad data), plus 5 documented source-data findings. See [docs/validation_report.md](docs/validation_report.md).

---

## Architecture

```mermaid
flowchart LR
  F[CSV files<br/>UC volume] --> B[(Bronze<br/>dm ae sv ex ds<br/>all STRING)]
  B --> S[(Silver<br/>canonical model<br/>7 tables)]
  S --> SP[(Silver+<br/>enterprise subject<br/>crosswalk)]
  S --> G[(Gold<br/>star schema<br/>2 facts, 3 dims)]
  SP --> G
  G --> P[(Platinum<br/>metric view)]
  P --> C[Dashboards · Genie · AI agents]
```

| Layer | Schema | Objects | Purpose |
| --- | --- | --- | --- |
| Bronze | `workspace.bronze` | `dm`, `ae`, `sv`, `ex`, `ds` | Raw SDTM, loaded unchanged (every column STRING) plus audit columns |
| Silver | `workspace.silver` | `study`, `site`, `subject`, `visit`, `exposure`, `adverse_event`, `subject_status_history` | Canonical, typed, keyed model of the trial |
| Silver+ | `workspace.silver_plus` | `subject_enterprise_xref` | Conformed cross-source identity: one enterprise subject ID per person, mapped to IDs in EDC, CTMS and safety systems |
| Gold | `workspace.gold` | `fact_adverse_event`, `fact_site_enrollment`, `dim_subject`, `dim_site`, `dim_meddra_term` | Star schema data products for safety and clinical operations |
| Platinum | `workspace.platinum` | `trial_metrics` (metric view), `v_trial_metrics_by_site_arm` | Governed metric definitions, so every consumer gets the same number |

ER diagram: [docs/er_diagram.dbml](docs/er_diagram.dbml) (paste into dbdiagram.io). Column definitions: [docs/data_dictionary.md](docs/data_dictionary.md).

---

## Modeling decisions and why

**1. Bronze keeps everything as text.**
CSVs are loaded from a Unity Catalog volume with `read_files(..., inferColumnTypes => false)`. SDTM dates are ISO 8601 text and are often partial (`2012-02`, `1986`). If types were inferred at load time, partial dates would turn into NULLs before anyone could see them. The tradeoff is that every downstream consumer must cast, which is exactly what silver is for.

**2. Deterministic surrogate keys, with natural keys kept.**
`subject_sk = xxhash64(usubjid)`, `ae_sk = xxhash64(usubjid, ae_sequence)`, and so on. The same input always gives the same key, so reloads, backfills and rebuilds in another workspace produce identical keys with no sequence table. Natural keys (USUBJID, AESEQ) stay on the tables for traceability back to SDTM. Tradeoff: hash collisions are theoretically possible with a 64-bit hash. They are negligible at this scale and are tested for (uniqueness checks).

**3. Key grain is verified, not assumed.**
Visit number alone is not unique: subject 01-711-1143 has two `UNSCHEDULED 9.2` visits on different dates. The visit key therefore includes the visit date. In the same way, `dim_meddra_term` is at preferred-term-within-SOC grain because 50 PTs have more than one LLT.

**4. Constraints: informational PK/FK, one enforced CHECK.**
Unity Catalog PK/FK constraints are not enforced. They document the model, appear in Catalog Explorer and give BI tools and Genie the join paths. `NOT NULL` and `CHECK` *are* enforced. The rule "an AE cannot end before it starts" is a CHECK on `silver.adverse_event`: adding it validated all existing rows (0 violations), and any future write that breaks it is rejected. Uniqueness and orphans are checked by queries (`05_queries.sql`) and by the local test.

**5. Partial dates: keep the original, never silently guess.**
26 AE start dates are partial (15 year-month, 11 year-only). Silver keeps four views of the same fact: `start_date_original` (text), `start_date` (only if complete), `start_date_imputed` (1st of month / 1 January) and `start_date_precision` + `start_date_partial_flag`. Consumers choose how to treat them, and the choice is visible.

**6. Treatment-emergent flag compares at the precision actually known.**
TEAE = AE starting on or after the first dose. For partial dates the comparison is at month or year level and resolves *conservatively*: if the AE cannot be shown to start before the first dose, it counts as treatment-emergent, which is the safety-cautious choice. In this dataset no partial-date AE falls in the same month or year as that subject's first dose, so the conservative rule and simple first-of-period imputation give the same result (1,126 TEAEs). The rule is a safeguard for data where they would differ.
*Simplification:* no post-treatment window (e.g. last dose + N days) is applied, because that window is protocol/SAP-specific.

**7. Safety by actual arm, enrollment excludes screen failures.**
12 subjects randomised to high dose received low dose (`ARM` ≠ `ACTARM`). Safety metrics use `actual_arm`. Enrollment counts exclude the 52 screen failures, which the first draft of this model wrongly counted as enrolled.

**8. Subject lifecycle as dated status intervals.**
`subject_status_history` holds SCREENED (first screening visit, SV) → ON_TREATMENT (first dose, DM) → COMPLETED / DISCONTINUED / SCREEN_FAILED (DS), each with `valid_from_date`, `valid_to_date` and `is_current` (SCD type 2 style). This makes "status as of date X" a simple query.

**9. Silver+ separates identity from source data.**
A real sponsor sees the same subject under different IDs in EDC, CTMS and the safety database. The crosswalk maps each `(source_system, source_subject_id)` to one `enterprise_subject_id`, and gold carries the enterprise ID. **See "What is synthetic" below.**

**10. Gold: two fact types.**
`fact_adverse_event` is a transaction fact at one row per SDTM AE record (with `ae_count = 1` as an additive measure). Testing showed that one event often spans several records (same sponsor AE ID, start and end date, re-captured as outcome or severity changed): 1,191 records, about 882 distinct events. The model keeps the SDTM grain. Subject-level metrics are unaffected, and event counts are labelled as record counts. `fact_site_enrollment` is an accumulating snapshot at one row per site whose milestone dates (first screened, first/last subject in, last subject out) fill in as the study progresses.

**11. Platinum: define ratios once.**
A percentage is not additive: averaging site-level TEAE percentages gives 85.4%, while the correct study-level figure is 218/254 = **85.8%**. The metric view stores numerator and denominator and computes the ratio at whatever grain is queried. Genie and dashboards use the same definition.

**12. Metadata is part of the model.**
Tables and business-critical columns carry comments, and tables/columns carry tags (`layer`, `domain`, `contains_personal_data`, `personal_data = special_category` on race/ethnicity). Comments are what Genie and AI agents read to interpret a column.

---

## Results (identical locally and expected in Databricks)

| Metric | Value |
| --- | --- |
| Subjects screened / enrolled / treated | 306 / 254 / 254 |
| Disposition | 110 completed, 144 discontinued (92 due to adverse event), 52 screen failures |
| AE records / treatment-emergent AE records / serious AE records | 1,191 / 1,126 / 3 (about 882 distinct events) |
| Treated subjects with ≥ 1 TEAE (actual arm) | Placebo 65/86 (75.6%) · Xanomeline Low 84/96 (87.5%) · Xanomeline High 69/72 (95.8%) · overall 218/254 (85.8%) |
| Enrollment | 254 subjects at 17 sites, 14.9 per site (range 1–41) |
| Days from first dose to first TEAE (complete dates) | mean 27.3, median 16 (218 subjects) |

These are descriptive counts from this data model, not a statistical analysis of the study.

---

## What is synthetic, and other data caveats

- **Synthetic (generated for this demo):** only the CTMS and SAFETY subject IDs in `silver_plus.subject_enterprise_xref` (`CTMS-<site>-<subject>` for all 306 subjects, and `SAF-<subject>` for the 3 subjects with a serious AE). Every such row has `is_synthetic = TRUE` and says so in `id_provenance`, and the table carries the tag `contains_synthetic_data = true`. In production, an MDM/matching process would mint the enterprise ID. Here it is derived from USUBJID because EDC is the only real source.
- **Real:** everything else comes from the PhUSE CDISCPILOT01 SDTM data.
- **MedDRA in the public pilot:** code columns (`AELLTCD`, `AEPTCD`, …) are empty, and HLT/HLGT values are placeholder labels such as `HLT_0617`, not real MedDRA names. LLT, PT and SOC are text. The model keeps the hierarchy as delivered.
- **Placebo dose:** `EXDOSE` for placebo is `5.397605346934028e-79` in the CSV, a floating-point artifact of converting the SAS transport files. Silver keeps the original text and rounds the numeric dose to 0.
- **Inconsistent source study day:** AE 01-716-1063 / AESEQ 1 starts on the first-dose date (study day should be 1), but the source AESTDY is 366. The model derives days from the dates, not from AESTDY, and query DQ8 lists the record. In a real study this would be raised as a data query.
- **Repeat AE records:** 295 groups (604 of 1,191 records) re-record the same event at later visits as outcome or severity changed. The model keeps the SDTM grain, and subject-level metrics are unaffected.
- **CSV quoting:** one DS verbatim term contains doubled quotes (`""`). Bronze reads with `escape => '"'` so it parses intact.

---

## How to run

### 1. Test locally (no Databricks needed)
```bash
pip install duckdb
python tests/local_test.py
```
This loads the CSVs into DuckDB, executes the real `CREATE` statements from `sql/01`–`04` (with small shims for `xxhash64`, `try_to_date` and `datediff`), and runs four kinds of checks, each explained in the generated [docs/validation_report.md](docs/validation_report.md):
- **Independent (23):** the expected value is recomputed in plain Python from the raw CSVs (no SQL), or taken from the data provider's own study-day variable (AESTDY). Two separate implementations must agree, row by row where it matters (e.g. every TEAE flag, every imputed date, every site's enrollment).
- **Structural (30):** unique keys with no hash collisions, no orphans, grain preserved, chronological lifecycle. These enforce what Unity Catalog's informational PK/FK do not.
- **Negative (4):** bad rows are injected (an AE ending before it starts, a duplicate subject, an orphan AE, partial-date edge cases) and the real queries and real gold SQL must catch or classify them correctly. This proves the checks can fail.
- **Findings (5):** source-data issues reported with exact counts (see below).

It also executes the portable queries in `sql/05_queries.sql`. It cannot test Databricks-only syntax (`read_files`, tags, metric view YAML). That is covered by running in Databricks.

### 2. Build in Databricks Free Edition
Follow [docs/databricks_runbook.md](docs/databricks_runbook.md). In short:
1. Run the top of `sql/00_bronze.sql` (schemas + volume).
2. Upload the 5 CSVs to `/Volumes/workspace/bronze/raw_files/`.
3. Run the rest of `00_bronze.sql`, then `01_silver.sql`, `02_silver_plus.sql`, `03_gold.sql`, `04_platinum.sql`.
4. Run `05_queries.sql` and check Lineage and tags in Catalog Explorer.

All scripts are rerunnable.

---

## Repository layout

```
data/                       SDTM CSVs: dm, ae, sv, ex, ds (CDISCPILOT01)
sql/00_bronze.sql           schemas, volume, raw load
sql/01_silver.sql           canonical model, constraints, comments, tags
sql/02_silver_plus.sql      enterprise subject crosswalk (synthetic IDs labelled)
sql/03_gold.sql             star schema
sql/04_platinum.sql         metric view + fallback view
sql/05_queries.sql          analysis, data quality, governance queries
tests/local_test.py         validation suite (DuckDB + independent Python recomputation)
docs/validation_report.md   generated report: every check, why it matters, result
docs/data_dictionary.md     column-level definitions and business rules
docs/er_diagram.dbml        ER diagram (dbdiagram.io)
docs/databricks_runbook.md  click-by-click build steps
```

## Limitations
- One study, one source per domain. Silver+ shows the cross-source pattern with synthetic IDs, not a real multi-source integration.
- Full rebuild on every run (no incremental/MERGE loads, no SCD on dimensions beyond the status history).
- TEAE rule has no post-treatment window. Partial end dates are not imputed (none exist in this data).
- No row filters or column masks. Personal data is tagged, not yet protected by policy.

## Data source
CDISC SDTM pilot study CDISCPILOT01, published by PhUSE as public test data. Used here only for demonstration.
