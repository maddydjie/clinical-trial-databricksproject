# Runbook: build the model in Databricks Free Edition

Time needed: about 20 minutes. Everything runs on the **Serverless Starter Warehouse**, which Free Edition provides, in catalog **`workspace`**.

Menu labels below match the Databricks UI at the time of writing. If a label differs slightly in your workspace, the fallback given in each step still works.

---

## 1. Open the SQL editor
1. Sign in at your Free Edition workspace URL.
2. In the left sidebar, click **SQL Editor**. If you don't see it, click **+ New** at the top left and choose **Query**.
3. In the compute dropdown at the top right of the editor, select **Serverless Starter Warehouse**. Wait until its status dot turns green.

## 2. Create the schemas and the landing volume
1. Open `sql/00_bronze.sql` in a text editor. Copy everything **from the top down to the line `-- STOP HERE the first time`**.
2. Paste it into the SQL editor and click **Run all** (or press Ctrl+Shift+Enter).
3. Check: open **Catalog** in the left sidebar and expand **workspace**. You should see the schemas `bronze`, `silver`, `silver_plus`, `gold` and `platinum`, and under **bronze > Volumes**, a volume named `raw_files`.

## 3. Upload the five CSVs into the volume
1. In **Catalog**, click **workspace > bronze > Volumes > raw_files**.
2. Click **Upload to this volume** at the top right.
3. Drag in `data/dm.csv`, `ae.csv`, `sv.csv`, `ex.csv` and `ds.csv`, then click **Upload**.
4. Check: the volume lists all 5 files. Their path is `/Volumes/workspace/bronze/raw_files/<name>.csv`.

> Why a volume and not "Create table from upload"? The upload wizard infers column types. That would turn date text into dates and `1.0` into numbers, so bronze would no longer be "as delivered". `read_files(..., inferColumnTypes => false)` keeps every column as STRING, the load is a repeatable SQL statement, and the volume-to-table step shows up in Lineage.

## 4. Load bronze
1. Paste the **rest** of `sql/00_bronze.sql` (everything after the STOP line) into a new query tab, then click **Run all**.
2. Check: the final SELECT returns **dm 306, ae 1191, sv 3559, ex 591, ds 596**.
3. Optional check: run `DESCRIBE workspace.bronze.ae`. Every SDTM column should be `string`.

## 5. Build silver, silver+, gold, platinum
Run each file in its own query tab, **in this order**, with **Run all**:

| Order | File | What to expect |
| --- | --- | --- |
| 1 | `sql/01_silver.sql` | 7 tables. The CHECK constraint is added without error, which proves 0 existing violations |
| 2 | `sql/02_silver_plus.sql` | `subject_enterprise_xref` with 615 rows |
| 3 | `sql/03_gold.sql` | 3 dims and 2 facts |
| 4 | `sql/04_platinum.sql` | View `v_trial_metrics_by_site_arm` and metric view `trial_metrics` |

If the metric view statement fails (for example, because a runtime feature isn't available in your workspace), everything before it has still been created. The plain view is the fallback, and `docs/` documents the metric definitions.

## 6. Run the checks and analysis
Open `sql/05_queries.sql` and run the queries **one at a time**: put the cursor in a query and press Ctrl+Enter. Expected results:

| Query | Expected |
| --- | --- |
| Q2 % with TEAE by actual arm | Placebo 65/86 = 75.6 · Xan High 69/72 = 95.8 · Xan Low 84/96 = 87.5 |
| Q6 first TEAE | 218 subjects, mean 27.3 days, median 16 days |
| Q7 / Q8 metric view | Same numbers as Q2. 254 enrolled, 14.9 per active site |
| DQ1, DQ3, DQ4 | 0 rows |
| DQ2 | 1 row: 01-711-1143, visit 9.20, n = 2 |
| DQ5 | DAY 1165, MONTH 15, YEAR 11 |
| DQ7 | 295 groups, 604 records (repeat records of the same event) |
| DQ8 | 1 row: 01-716-1063, AESEQ 1, source study day 366 |
| G1 | PK and FK constraints listed for silver, silver_plus and gold |

## 7. Look at lineage
1. **Catalog > workspace > gold > fact_adverse_event**.
2. Click the **Lineage** tab, then **See lineage graph**.
3. Expand upstream with the **+** icons on each node. You should see `fact_adverse_event` ← `silver.adverse_event` + `silver.subject` ← `bronze.ae` / `bronze.dm` ← the volume files.
4. Try it from the other direction: open `bronze.dm` and follow the downstream lineage to `gold.dim_subject` and `platinum.trial_metrics`.
5. Click a column (for example `is_treatment_emergent`) to see **column-level lineage**.

Lineage is captured automatically by Unity Catalog from the queries you ran. Nothing has to be configured.

## 8. Tags and comments
The scripts already set the tags. To see them, and to add one by hand to show in the interview:
1. **Catalog > workspace > silver > subject > Overview** tab. The table tags (`layer`, `domain`, `contains_personal_data`) appear near the top, and column comments appear in the column list.
2. To add a tag in the UI: click **Add tags** (or the tag icon next to the existing tags), enter key `data_owner` and value `clinical_data_office`, then **Save**.
3. To add a column tag: in the **Columns** list, hover over `race`, click the **tag** icon, and add `sensitivity` = `high`.
4. To check with SQL: run query **G2** in `05_queries.sql`.

> Note: Free Edition supports ordinary key-value tags as used here. Governed tags with tag policies are an account-level feature and are not needed for this project.

## 9. Time travel
Run `DESCRIBE HISTORY workspace.silver.subject`. It shows version 0 (the CREATE TABLE AS SELECT), followed by one version for each ALTER that changed the table's Delta metadata: NOT NULL, constraints and column comments. Tags live in Unity Catalog, not in the Delta log, so they may not appear there. `SELECT COUNT(*) FROM workspace.silver.subject VERSION AS OF 0` returns 306.

## 10. Optional: a Genie space on the model
1. Sidebar **Genie > + New**.
2. Add data: `workspace.gold.dim_subject`, `gold.fact_adverse_event`, `gold.dim_meddra_term`, `gold.dim_site`, `gold.fact_site_enrollment`, and the metric view `workspace.platinum.trial_metrics`.
3. In **Instructions**, add for example:
   *"Safety rates use treated subjects (dim_subject.is_treated) as the denominator and are reported by actual_arm. Count subjects, not events, unless asked for events. Use platinum.trial_metrics for percentages."*
4. Ask: *"What percentage of treated subjects had a treatment-emergent adverse event in each arm?"* The answer should match Q2.

Genie writes SQL from the table and column comments, the declared PK/FK relationships (join paths) and the metric view's measures. That is why the scripts write comments on the columns that carry business meaning, such as `is_treated`, `actual_arm` and `is_treatment_emergent`.

## Rebuilding
Every script is rerunnable. Each one drops its own tables child-first and recreates them. Rerunning `00_bronze.sql` (after the STOP line) reloads bronze from the files in the volume.
