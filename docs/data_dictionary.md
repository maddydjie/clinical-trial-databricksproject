# Data Dictionary

Column lists below match the tables built by `sql/01`–`04`; they were checked against a local build. Types are Databricks types. Every surrogate key (`*_sk`) is `BIGINT = xxhash64(natural key)`.

Source notation: `DM.AGE` means SDTM domain DM, variable AGE.

---

## Bronze (`workspace.bronze`)

| Table | Grain | Rows |
| --- | --- | --- |
| `dm` | one row per subject | 306 |
| `ae` | one row per AE record | 1,191 |
| `sv` | one row per actual visit | 3,559 |
| `ex` | one row per constant-dosing interval | 591 |
| `ds` | one row per disposition / milestone event | 596 |

Every SDTM column is kept as `STRING`, exactly as delivered. Two audit columns are added: `_source_file` (source file name, from `_metadata.file_name`) and `_ingested_at` (load timestamp). `read_files` may also add `_rescued_data`, which holds any value that could not be parsed.

---

## Silver (`workspace.silver`): canonical model

### study: one row per protocol (1 row)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| study_sk | BIGINT | PK. xxhash64(study_id) | Derived |
| study_id | STRING | Protocol identifier (natural key) | DM.STUDYID |
| source_domain | STRING | Lineage label | 'SDTM.DM' |

### site: one row per study site (17 rows)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| site_sk | BIGINT | PK. xxhash64(study_id, site_id) | Derived |
| study_sk | BIGINT | FK to study | Derived |
| study_id | STRING | Natural key part 1 | DM.STUDYID |
| site_id | STRING | Natural key part 2: site number | DM.SITEID |
| country_code | STRING | Country (all USA). Verified: one country per site | DM.COUNTRY |
| source_domain | STRING | Lineage label | 'SDTM.DM' |

### subject: one row per subject, screen failures included (306 rows)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| subject_sk | BIGINT | PK. xxhash64(usubjid) | Derived |
| usubjid | STRING | Unique subject ID (natural key). Tag: pseudonymised identifier | DM.USUBJID |
| subject_id | STRING | Subject number within site | DM.SUBJID |
| study_sk / site_sk | BIGINT | FKs to study and site | Derived |
| study_id / site_id | STRING | Natural keys of study and site | DM.STUDYID, DM.SITEID |
| age_years | INT | Age as collected. Tag: personal data | DM.AGE |
| age_unit | STRING | Age unit (YEARS) | DM.AGEU |
| sex | STRING | M / F. Tag: personal data | DM.SEX |
| race / ethnicity | STRING | As collected. Tag: special-category personal data | DM.RACE, DM.ETHNIC |
| planned_arm_code / planned_arm | STRING | Arm randomised to | DM.ARMCD, DM.ARM |
| actual_arm_code / actual_arm | STRING | Arm actually received (12 subjects planned to high dose received low dose) | DM.ACTARMCD, DM.ACTARM |
| is_screen_failure | BOOLEAN | ARMCD = 'Scrnfail' (52 subjects) | Derived |
| reference_start_date / reference_end_date | DATE | Subject reference period. Start equals first dose for every subject in this study (verified) | DM.RFSTDTC, DM.RFENDTC |
| first_exposure_date / last_exposure_date | DATE | First / last dose of study drug. NULL if never dosed | DM.RFXSTDTC, DM.RFXENDTC |
| participation_end_date | DATE | End of participation (time part dropped) | DM.RFPENDTC |
| died_flag / death_date | BOOLEAN / DATE | Death during study (3 subjects) | DM.DTHFL, DM.DTHDTC |
| source_domain / load_ts | STRING / TIMESTAMP | Lineage label, load time | Derived |

### visit: one row per actual visit (3,559 rows)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| visit_sk | BIGINT | PK. xxhash64(usubjid, visit_number, SVSTDTC). The date is part of the key because subject 01-711-1143 has visit 9.2 twice on different dates | Derived |
| subject_sk / usubjid | BIGINT / STRING | FK to subject, natural key | SV.USUBJID |
| visit_number | DECIMAL(6,2) | Protocol visit number. Decimals = unscheduled | SV.VISITNUM |
| visit_name | STRING | Visit label | SV.VISIT |
| planned_study_day | INT | Planned study day. NULL when the source has none (all unscheduled visits and 74 other visits) | SV.VISITDY |
| visit_start_date / visit_end_date | DATE | Actual visit dates | SV.SVSTDTC, SV.SVENDTC |
| is_unscheduled | BOOLEAN | Visit name starts with UNSCHEDULED | Derived |
| source_domain | STRING | Lineage label | 'SDTM.SV' |

### exposure: one row per dosing interval (591 rows)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| exposure_sk | BIGINT | PK. xxhash64(usubjid, exposure_sequence) | Derived |
| subject_sk / usubjid | BIGINT / STRING | FK to subject, natural key | EX.USUBJID |
| exposure_sequence | INT | Sequence number | EX.EXSEQ |
| treatment | STRING | PLACEBO or XANOMELINE | EX.EXTRT |
| dose_original | STRING | Dose text as delivered | EX.EXDOSE |
| dose | DOUBLE | Dose rounded to 4 decimals. Placebo source value 5.4e-79 (a float artifact of the SAS XPT to CSV conversion) becomes 0 | Derived |
| dose_unit / dose_form / dose_frequency / route | STRING | mg, PATCH, QD, TRANSDERMAL | EX.EXDOSU, EXDOSFRM, EXDOSFRQ, EXROUTE |
| visit_number | DECIMAL(6,2) | Visit at which the interval started | EX.VISITNUM |
| start_date / end_date | DATE | Interval dates (end missing for 6 rows) | EX.EXSTDTC, EX.EXENDTC |
| source_domain | STRING | Lineage label | 'SDTM.EX' |

### adverse_event: one row per SDTM AE record (1,191 rows)

One adverse event can span several records: 295 groups (604 records) share subject, PT, start and end date, and 294 of them share one AESPID. They were re-captured at later visits as outcome or severity changed. That gives about 882 distinct events. Query DQ7 lists them.

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| ae_sk | BIGINT | PK. xxhash64(usubjid, ae_sequence) | Derived |
| subject_sk / usubjid | BIGINT / STRING | FK to subject, natural key | AE.USUBJID |
| ae_sequence | INT | Natural key part 2 | AE.AESEQ |
| sponsor_ae_id | STRING | Sponsor-defined AE identifier | AE.AESPID |
| verbatim_term | STRING | AE as reported, before coding | AE.AETERM |
| meddra_lowest_level_term | STRING | MedDRA LLT | AE.AELLT |
| meddra_preferred_term | STRING | MedDRA PT | AE.AEDECOD |
| meddra_high_level_term | STRING | MedDRA HLT. **Placeholder labels in this public pilot** (e.g. HLT_0617) | AE.AEHLT |
| meddra_high_level_group_term | STRING | MedDRA HLGT. **Placeholder labels in this public pilot** | AE.AEHLGT |
| meddra_system_organ_class | STRING | MedDRA SOC | AE.AESOC |
| severity | STRING | MILD / MODERATE / SEVERE | AE.AESEV |
| is_serious | BOOLEAN | Serious AE (3 in this data) | AE.AESER |
| relationship_to_drug | STRING | Investigator causality assessment | AE.AEREL |
| outcome | STRING | AE outcome | AE.AEOUT |
| start_date_original | STRING | Start date text as reported, may be partial | AE.AESTDTC |
| start_date | DATE | Start date only when complete, else NULL | Derived |
| start_date_imputed | DATE | Partial dates imputed to the 1st of the month (YYYY-MM) or 1 January (YYYY) | Derived |
| start_date_precision | STRING | DAY (1,165), MONTH (15), YEAR (11) | Derived |
| start_date_partial_flag | BOOLEAN | TRUE for the 26 partial start dates | Derived |
| end_date_original / end_date | STRING / DATE | End date text and date (473 AEs have no end date; no partial end dates) | AE.AEENDTC |
| start_study_day | INT | Study day of AE start as supplied by the source | AE.AESTDY |
| source_domain | STRING | Lineage label | 'SDTM.AE' |

**Enforced constraint:** `chk_ae_end_not_before_start`: `end_date IS NULL OR start_date IS NULL OR end_date >= start_date`.

### subject_status_history: subject lifecycle as dated intervals (866 rows)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| status_event_sk | BIGINT | PK. xxhash64(usubjid, lifecycle_status) | Derived |
| subject_sk / usubjid | BIGINT / STRING | FK to subject, natural key | |
| lifecycle_status | STRING | SCREENED (306), ON_TREATMENT (254), then COMPLETED (110), DISCONTINUED (144) or SCREEN_FAILED (52) | SV, DM, DS |
| status_order | INT | 1 = screened, 2 = on treatment, 3 = final disposition | Derived |
| status_reason | STRING | Standardised disposition reason, e.g. ADVERSE EVENT (final status only) | DS.DSDECOD |
| status_reason_verbatim | STRING | Disposition reason as written | DS.DSTERM |
| valid_from_date | DATE | Status start: first SCREENING visit / first dose / disposition date | SV.SVSTDTC, DM.RFXSTDTC, DS.DSSTDTC |
| valid_to_date | DATE | Start of the next status. NULL for the current status | Derived (LEAD) |
| is_current | BOOLEAN | TRUE for the latest status | Derived |
| source_domain | STRING | Which SDTM domain the row came from | |

DS rows with DSCAT = 'OTHER EVENT' (final lab visit, final retrieval visit) are milestones, not status changes. They are not used here and remain in bronze.

---

## Silver+ (`workspace.silver_plus`)

### subject_enterprise_xref: one row per source-system subject ID (615 rows)

| Column | Type | Definition |
| --- | --- | --- |
| enterprise_subject_id | STRING | One enterprise ID per subject: 'ENT-' + hex(subject_sk) |
| subject_sk | BIGINT | FK to silver.subject |
| source_system | STRING | EDC (306 rows, **real**), CTMS (306 rows, **synthetic**), SAFETY (3 rows, **synthetic**, only subjects with a serious AE) |
| source_subject_id | STRING | ID in the source system. EDC = USUBJID. CTMS = 'CTMS-site-subject'. SAFETY = 'SAF-subject' |
| is_synthetic | BOOLEAN | TRUE when the ID was generated for demonstration |
| id_provenance | STRING | Plain-text statement of where the ID came from |

PK: `(source_system, source_subject_id)`.

---

## Gold (`workspace.gold`): star schema

### dim_site (17 rows)
`site_sk` (PK), `study_id`, `site_id`, `country_code`.

### dim_meddra_term (242 rows)
Grain: one preferred term within a system organ class. `meddra_sk` (PK, xxhash64(PT, SOC)), `meddra_preferred_term`, `meddra_high_level_term`, `meddra_high_level_group_term`, `meddra_system_organ_class`. LLT is not in this dimension because 50 PTs have more than one LLT. The LLT stays on the fact.

### dim_subject (306 rows)

| Column | Definition |
| --- | --- |
| subject_sk (PK), enterprise_subject_id, usubjid, subject_id, site_sk (FK), site_id | Keys |
| age_years, sex, race, ethnicity | Demographics (tagged personal data) |
| planned_arm, actual_arm | Safety metrics use actual_arm |
| is_screen_failure (52), is_enrolled (254), is_treated (254) | Population flags. Safety population = is_treated |
| reference_start_date, first_exposure_date, last_exposure_date | Key dates |
| disposition_status, disposition_reason, disposition_date | Final status from subject_status_history |
| died_flag | From DM |
| has_teae (218 subjects), has_serious_teae (3) | Rolled up from fact_adverse_event |

### fact_adverse_event (1,191 rows)
Grain: **one row per SDTM AE record** (see the note on adverse_event).

| Column | Definition |
| --- | --- |
| ae_sk (PK), subject_sk, site_sk, meddra_sk (FKs) | Keys |
| usubjid, ae_sequence, meddra_lowest_level_term | Degenerate attributes for traceability |
| start_date_imputed, start_date_precision, start_date_partial_flag, end_date | Dates |
| severity, is_serious, relationship_to_drug, outcome | AE attributes |
| is_treatment_emergent | 1,126 of 1,191 records. Rule: start on/after first dose. Partial dates compared at known precision, conservatively |
| days_from_first_dose | INT, complete start dates only (0 = day of first dose) |
| ae_count | Always 1. Additive measure |

### fact_site_enrollment (17 rows)
Grain: **one row per site** (accumulating snapshot).

| Column | Definition |
| --- | --- |
| site_sk | PK, FK to dim_site |
| subjects_screened, subjects_screen_failed, subjects_enrolled, subjects_treated, subjects_completed, subjects_discontinued, subjects_ongoing | Counts (screened = enrolled + screen failed) |
| first_subject_screened_date | Earliest first SCREENING visit at the site |
| first_subject_in_date, last_subject_in_date | Min / max reference start date among enrolled subjects |
| last_subject_out_date | Latest COMPLETED / DISCONTINUED date |
| snapshot_date | Date the snapshot was built |

---

## Platinum (`workspace.platinum`)

| Object | Type | Content |
| --- | --- | --- |
| `trial_metrics` | Metric view (YAML 1.1) on gold.dim_subject | Dimensions: site_id, actual_arm, sex. Measures: subjects_enrolled, subjects_treated, subjects_with_teae, pct_treated_subjects_with_teae, avg_enrolled_per_active_site |
| `v_trial_metrics_by_site_arm` | View | Same counts at site × arm grain (fallback). Its percentage is valid only at that grain |

---

## Business rules

1. An AE cannot end before it starts (enforced CHECK, complete dates only).
2. Each subject belongs to one site, and each site to one study (FKs, verified by test).
3. Treatment-emergent AE: starts on or after the subject's first dose date. Partial start dates are compared at the precision known (month or year) and counted as treatment-emergent when that cannot be ruled out. No post-treatment window is applied.
4. Safety population: subjects with at least one dose. Enrolled: not a screen failure.
5. Synthetic data is allowed only in `silver_plus`, and only with `is_synthetic = TRUE`.
