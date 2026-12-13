# m21_ldt: final analyses (verified 11 December 2026)

Every number in `m21_ldt_stats_results.tex` was reproduced by running the
four scripts below on the raw data files, with the same R (4.3.3) and package
versions (lme4 1.1.35.1, lmerTest 3.1.3, emmeans 1.10.0) given in the paper.
Final sample: 56 participants.

## What is in this folder

| Folder / file | What it is |
|---|---|
| `scripts/` | The four final R scripts. Only `m21_ldt_behaviour.R` was changed (see below). |
| `outputs/` | What each script printed when it was run on 11 Dec 2026. These are the outputs the paper's numbers come from. |
| `data_added/` | Two small stimulus files the first script needs (`m21_stimuli_AB.csv`, `m21_stimuli_BA.csv`). They were missing from the files sent, so they were rebuilt from the OpenSesame logs (the string shown on each trial). If you have the originals, either copy works. |
| `m21_ldt_stats_results.tex` | Statistical analysis and Results, with small wording fixes and pointers to the supplementary tables. No numbers changed. |
| `m21_ldt_supplementary.tex` / `.pdf` | Supplementary Material: S1 stimulus lists, S2 random-effects structures, S3 word ERP models with group coding, S4 grid (scalp) analyses. All numbers from the outputs in `outputs/`. |

## How to run (if you ever need to)

1. Put all the data files in a folder called `data` next to the scripts:
   the two ERP measurement files, the two OpenSesame log files,
   `demo_lang_vsl_pca_hc.csv`, `frq_nw.csv`, `frq_cw.csv`, and the two files
   in `data_added/`.
2. In R (or RStudio), with the working directory set to that location, run
   the scripts in this order:
   1. `m21_ldt_single_trial.R` (builds the trial-level data; seconds)
   2. `m21_ldt_single_trial_roi.R` (main ERP models and ERP reliability; ~5 min)
   3. `m21_ldt_behaviour.R` (accuracy, RT, behavioural reliability; ~2 min)
   4. `m21_ldt_single_trial_scalp.R` (supplementary grid models; ~6 min)

Each script writes its results to its own output folder.

## The one change to the code

`m21_ldt_behaviour.R` still kept the *adopt* item (item 319) and coded its
list AB presentation as a simple nonword. The experiment files and logs show
it was presented as ADOPTISH in both lists, so it has no simple version.
The data-build script (and therefore all the ERP analyses) already dropped
it. The behaviour script now drops it too. That one line is the only code
change, and it is what makes the behavioural results match the paper; the
copy that was sent had evidently been superseded by a version with this fix.

## Wording changes in the .tex file (no numbers changed)

- Trial and item inclusion: the four excluded nonword items described
  accurately (*trueness* and *boil* are words, not presentation errors).
- Reliability (Methods): behavioural reliability was computed for the
  complexity and family size effects only, not base frequency.
- Supplementary analyses: the grid repeats the nonword analysis and the
  group-level word effects (the word grid model has no OS/LP interactions).
- N400 results: "higher-frequency words" changed to "words with higher
  whole-word frequency" (to avoid confusion with base frequency).
- Reliability (Results and table note): softer wording, and a note on why
  some values fall below -1.
