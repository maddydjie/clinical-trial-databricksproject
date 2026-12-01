# Data Dictionary (Silver layer)

## subject (one row per trial subject)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| subject_sk | BIGINT | Surrogate key, hash of USUBJID | Derived |
| usubjid | STRING | Unique subject identifier across studies | DM.USUBJID |
| study_sk | BIGINT | Link to study | Derived from DM.STUDYID |
| site_sk | BIGINT | Link to site | Derived from DM.STUDYID + DM.SITEID |
| age_years | INT | Age in years at reference start (personal data) | DM.AGE |
| sex | STRING | Sex, CDISC controlled terminology (M, F) | DM.SEX |
| race | STRING | Race | DM.RACE |
| planned_arm / actual_arm | STRING | Planned and actual treatment arm | DM.ARM, DM.ACTARM |
| reference_start_date | DATE | Subject reference start date | DM.RFSTDTC |
| first_exposure_date | DATE | First dose of study treatment | DM.RFXSTDTC |
| died_flag | BOOLEAN | Subject died during the study | DM.DTHFL |

## site (one row per study site)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| site_sk | BIGINT | Surrogate key, hash of study + site | Derived |
| site_id | STRING | Site number within the study | DM.SITEID |
| country_code | STRING | Country | DM.COUNTRY |

## visit (one row per actual subject visit)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| visit_sk | BIGINT | Surrogate key, hash of subject + visit number | Derived |
| visit_number | DOUBLE | Protocol visit number | SV.VISITNUM |
| visit_name | STRING | Visit label | SV.VISIT |
| visit_start_date | DATE | Actual visit date | SV.SVSTDTC |
| is_unscheduled | BOOLEAN | Visit was unscheduled | Derived from SV.VISIT |

## adverse_event (one row per adverse event)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| ae_sk | BIGINT | Surrogate key, hash of subject + AE sequence | Derived |
| verbatim_term | STRING | AE as reported by the site | AE.AETERM |
| meddra_preferred_term | STRING | MedDRA preferred term | AE.AEDECOD |
| meddra_system_organ_class | STRING | MedDRA system organ class | AE.AESOC |
| severity | STRING | Mild, moderate, severe | AE.AESEV |
| is_serious | BOOLEAN | Serious adverse event | AE.AESER |
| relationship_to_drug | STRING | Investigator-assessed causality | AE.AEREL |
| start_date_original | STRING | Start date exactly as reported, may be partial | AE.AESTDTC |
| start_date | DATE | Start date, only when complete | AE.AESTDTC |
| start_date_imputed | DATE | Start date with partial dates imputed to first day | Derived |
| start_date_partial_flag | BOOLEAN | Source start date was partial | Derived |
| end_date | DATE | End date | AE.AEENDTC |

## subject_status_history (one row per disposition event)

| Column | Type | Definition | Source |
| --- | --- | --- | --- |
| event_category | STRING | Disposition event or other milestone | DS.DSCAT |
| status | STRING | Standardized status, e.g., COMPLETED, ADVERSE EVENT, WITHDRAWAL BY SUBJECT | DS.DSDECOD |
| effective_date | DATE | Date the status took effect | DS.DSSTDTC |

## Business rules

- AE end date cannot be before AE start date (enforced CHECK constraint).
- Each subject belongs to exactly one site; each site to exactly one study.
- Treatment-emergent AE = AE starting on or after the first dose date.
