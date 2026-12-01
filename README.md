# Clinical Trial Data Model on Databricks

A small medallion-architecture data model built from the public CDISC SDTM pilot study (CDISCPILOT01, published by PhUSE): 306 subjects across 17 US sites, three arms (placebo, xanomeline low dose, xanomeline high dose), 1,191 adverse events and 3,559 subject visits.

## Layers

| Layer | Schema | Contents |
| --- | --- | --- |
| Bronze | `workspace.bronze` | Raw SDTM domains DM, AE, SV, EX, DS, loaded unchanged |
| Silver | `workspace.silver` | Canonical model: study, site, subject, visit, exposure, adverse_event, subject_status_history |
| Gold | `workspace.gold` | Star schema: fact_adverse_event, fact_site_enrollment, dim_subject, dim_site, dim_meddra_term |

## Modeling decisions

- **Surrogate keys** are deterministic hashes (`xxhash64`) of the natural keys, so they are stable across reloads; natural keys such as USUBJID are kept for traceability.
- **Primary and foreign keys** are declared in Unity Catalog as informational constraints; a business rule (AE end date not before start date) is an enforced CHECK constraint.
- **Partial dates** in adverse events are kept as the original text, a complete-date column, an imputed date (first day of month or year) and a partial-date flag.
- **MedDRA hierarchy** is kept from lowest level term up to system organ class, so reports can roll up.
- **Subject lifecycle** is modeled as a status history table from disposition events.
- **Gold grain:** `fact_adverse_event` has one row per adverse event with a treatment-emergent flag; `fact_site_enrollment` is an accumulating snapshot with one row per site.
- **Metadata:** table and column comments and tags (domain, personal data) in Unity Catalog.

## Files

- `data/` raw SDTM domains converted to CSV
- `01_build_model.sql` builds silver and gold
- `02_queries.sql` clinical operations, safety and data quality queries
- `03_er_diagram.dbml` ER diagram for dbdiagram.io
- `04_data_dictionary.md` column definitions
