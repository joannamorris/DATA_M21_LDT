%% =========================================================================
%  ERP_pipeline_v3_1.m
%  General EEGLAB/ERPLAB preprocessing pipeline:
%  load .set -> filter -> bad channels -> ICA -> interpolate -> epoch ->
%  artifact detection -> average -> data quality (SME)
%
%  Supports two acquisition configurations:
%    hc = Hampshire College montage
%    pc = Providence College montage
%  StudyID, TaskID, subject list, BDF, epoch parameters, and artifact
%  thresholds are supplied at runtime.
%
%  Starting point: subjID_taskID.set  (unfiltered continuous EEG)
%  Expected location: DATA/subjID/subjID_taskID.set
%
%  Prerequisites: create the montage-specific .ced file(s) once:
%    M21_Hampshire_32ch.ced  for Hampshire (hc)
%    M21_PC_31ch.ced         for Providence (pc)
%
%  CHANGES FROM v2
%  ---------------
%  1. ICA is fitted on a 1 Hz high-passed COPY of the data; the unmixing
%     weights are transferred back to the 0.1-30 Hz data, which is what is
%     cleaned, epoched and averaged. ICLabel probabilities of removed
%     components are logged.
%  2. Artifact detection (Stage 7) now has three tests:
%       a. Moving-window peak-to-peak on scalp channels, over the whole
%          epoch by default (flags 1 & 2)            -- replaces pop_artextval
%       b. Step function on an UNCORRECTED (pre-ICA) VEOG signal, in a
%          window around stimulus onset: blinks while the stimulus is on
%          screen (flags 1 & 3)
%       c. Step function on an UNCORRECTED HEOG signal, same window:
%          saccades while the stimulus is on screen (flags 1 & 4)
%     The uncorrected EOG signals are saved before ICA and appended as two
%     extra channels at the END of the dataset ('VEOG_uncorr', 'HEOG_uncorr').
%     Channel indices 1..N of the original montage are unchanged.
%       hc: bipolar EOG derivations (see v3.1 item 7)
%       pc: no EOG channels, so proxies are built from Fp1/Fp2 (VEOG) and
%           F7-F8 (HEOG)
%     If a source channel was removed as bad, that proxy is filled with
%     zeros (so every subject has the same channel count), the test is
%     skipped for that subject, and the skip is logged.
%  3. A fixed random seed (rng) is set before clean_rawdata, so the
%     RANSAC-based bad-channel detection is reproducible.
%  4. Analytic SME (Luck et al., 2021) is computed for a user-specified
%     measurement window and channel ROI, per subject and per bin, plus a
%     pooled value across all accepted trials. Written to *_SME.csv and
%     summarised (RMS across subjects) in *_summary_stats.txt.
%     Accepted-trial counts from the SME computation are cross-checked
%     against ERP.ntrials.accepted, and any mismatch is logged.
%
%  CHANGES IN v3.1
%  ---------------
%  5. Hampshire uses reref_eq_brainvision_hampshire_v2.txt, in which
%     line 33 is a true bipolar HEOG (ch30 - ch31, right minus left).
%     The original line 33 was (ch30 + ch31)/2, an AVERAGE of the two
%     canthus electrodes, which largely cancels horizontal eye movements
%     and was not re-referenced. Trailing space removed from "HEOG L".
%  6. Linearly dependent channels are excluded from ICA (Hampshire):
%       'Mastoid L' - after linked-mastoid referencing it is exactly
%                     -1 x 'Mastoid R'
%       'HEOG'      - bipolar, = 'HEOG R' - 'HEOG L'
%     Excluded channels are not ICA-corrected. A rank check logs, per
%     subject, channels given to ICA, estimated data rank, and number of
%     components; a WARNING is logged if rank < channels.
%  7. Hampshire EOG sources for the eye tests are now bipolar:
%       VEOG = FP1 - VEOG L   (falls back to VEOG L alone if FP1 was
%                              removed as bad)
%       HEOG = HEOG R - HEOG L
%  8. Channel-label matching ignores case and leading/trailing spaces.
%
%  NOTE: intermediate file names changed (_ICA -> _ICA1Hz), so v2
%  checkpoints are NOT reused; every subject is reprocessed from Stage 2.
%  Downstream scripts that load intermediate .set files by name need the
%  new suffix. Final .erp file names are unchanged.
%
%  Outputs
%  -------
%    <tag>_pipeline_log.txt     - per-subject processing log
%    <tag>_ICA_log.csv          - ICA components removed per subject
%    <tag>_removed_channels.txt - bad channels per subject
%    <tag>_trial_counts.csv     - accepted trials per condition
%    <tag>_SME.csv              - accepted N and SME per bin, per subject
%    <tag>_summary_stats.txt    - means/ranges for Methods section
%
%  Requires: EEGLAB with ERPLAB plug-in, ICLabel plug-in, clean_rawdata
%  Written for: EEGLAB 2024.x+, ERPLAB 10.x  (v3 changes UNTESTED - run on
%  2-3 subjects and inspect before a full run)
% =========================================================================

%% -------------------------------------------------------------------------
%  0. Housekeeping
% -------------------------------------------------------------------------
clear; clc;
[ALLEEG, EEG, CURRENTSET, ALLCOM] = eeglab;
ALLERP     = buildERPstruct([]);
CURRENTERP = 0;

%% Fixed analysis constants (logged)
rng_seed      = 1;      % seed for clean_rawdata RANSAC (item 4)
ica_hp        = 1;      % Hz, high-pass applied to the ICA copy only (item 1)
p2p_winsize   = 200;    % ms, moving-window peak-to-peak window
p2p_winstep   = 100;    % ms
step_winsize  = 200;    % ms, step-function window
step_winstep  = 10;     % ms

%% -------------------------------------------------------------------------
%  1. Single dialog - collect all parameters up front
% -------------------------------------------------------------------------
prompt = { ...
    'StudyID:', ...
    'TaskID (leave blank if none):', ...
    'Data collection location (pc | hc):', ...
    'Subject list file (one ID per line):', ...
    'Bin descriptor file (BDF, full filename):', ...
    'Bin structure label (optional - leave blank unless running multiple bin structures, e.g. FS or BF):', ...
    'Downsample to (Hz):', ...
    'Epoch window (ms), e.g.  -200 1000:', ...
    'Peak-to-peak threshold, scalp channels (uV), e.g.  100:', ...
    'Peak-to-peak test window (ms) - leave blank for the whole epoch:', ...
    'EEGLAB directory (folder containing sample_locs/):', ...
    'Blink step threshold on uncorrected VEOG (uV), e.g.  50:', ...
    'Saccade step threshold on uncorrected HEOG (uV), e.g.  32:', ...
    'Eye-check window around stimulus (ms) - set to cover stimulus duration:', ...
    'SME measurement window (ms), e.g.  300 500:', ...
    'SME channels (labels, space-separated):'};
dlgtitle = 'Pipeline parameters (v3.1)';
dims     = [1 72];
definput = { ...
    '', 'LDT', 'hc', 'hc_subjlist_BA.txt', 'M21_LDT_BDF_B_single_trial.txt', '', ...
    '200', '-200 1000', '100', '', '/Users/jmorris/Documents/MATLAB/eeglab2026.1.0', ...
    '50', '32', '-50 500', '300 500', 'Cz CPz Pz'};
my_input = inputdlg(prompt, dlgtitle, dims, definput);

if isempty(my_input)
    error('Pipeline cancelled by user.');
end

DIR      = pwd;
studyID  = strtrim(my_input{1});
taskID   = strtrim(my_input{2});
location = lower(strtrim(my_input{3}));
binID    = strtrim(my_input{6});
srate    = str2double(my_input{7});

epoch_vec    = str2num(my_input{8});    %#ok<ST2NM>
p2p_thresh   = str2double(my_input{9});
arj_win      = str2num(my_input{10});   %#ok<ST2NM>  empty = whole epoch
eeglab_dir   = strtrim(my_input{11});
blink_thresh = str2double(my_input{12});
heog_thresh  = str2double(my_input{13});
eye_win      = str2num(my_input{14});   %#ok<ST2NM>
sme_win      = str2num(my_input{15});   %#ok<ST2NM>
sme_labels   = strsplit(strtrim(my_input{16}));

if numel(epoch_vec) ~= 2
    error('Epoch window must be two numbers.');
end
if ~isempty(arj_win) && numel(arj_win) ~= 2
    error('Peak-to-peak window must be two numbers or blank.');
end
if numel(eye_win) ~= 2 || numel(sme_win) ~= 2
    error('Eye-check window and SME window must each be two numbers.');
end
if any(eye_win < epoch_vec(1) | eye_win > epoch_vec(2)) || ...
   any(sme_win < epoch_vec(1) | sme_win > epoch_vec(2))
    error('Eye-check and SME windows must lie inside the epoch window.');
end
if diff(eye_win) < step_winsize
    error('Eye-check window must be at least %d ms long (step-function window size).', step_winsize);
end
if any(isnan([srate p2p_thresh blink_thresh heog_thresh])) || srate <= 0
    error('Downsample rate and thresholds must be numbers (rate > 0).');
end
if isempty(sme_labels) || isempty(sme_labels{1})
    error('Give at least one SME channel label.');
end

subj_list = importdata(strtrim(my_input{4}));
nsubj     = length(subj_list);
bdf_file  = fullfile(DIR, strtrim(my_input{5}));

if ~isfile(bdf_file)
    error('Bin descriptor file not found: %s', bdf_file);
end

% Check the BDF's structure before any subject is processed. A malformed
% BDF makes pop_binlister print an error and return without throwing, so
% without this check the pipeline carries on and saves unusable datasets.
n_bdf_bins = validate_bdf(bdf_file);
fprintf('BDF check passed: %d bins in %s\n', n_bdf_bins, bdf_file);

%% Location-dependent settings

if strcmp(location, 'hc')

    % Hampshire College:
    % 27 scalp EEG + 5 mastoid/EOG = 32 total channels
    chan_num = 32;

    chan_locs_file = fullfile( ...
        eeglab_dir, ...
        'sample_locs', ...
        'M21_Hampshire_32ch.ced');

    % Channel order for creating the .ced file if it is missing
    % (from HC_create_chan_locs.m / reref_eq_brainvision_hampshire.txt).
    % First ced_n_scalp channels get coordinates; the rest get none.
    ced_labels = { ...
        'FP1','Fz','F3','F7','FC5','FC1','C3','T7','CP5','CP1', ...
        'Pz','P3','P7','O1','O2','P4','P8','CP6','CP2','CZ', ...
        'C4','T8','FC6','FC2','F4','F8','FP2', ...
        'Mastoid R','Mastoid L','HEOG R','HEOG L','VEOG L'};
    ced_n_scalp = 27;

    % v2 re-reference file: line 33 is bipolar HEOG (ch30 - ch31).
    reref_file = fullfile( ...
        DIR, ...
        'reref_eq_brainvision_hampshire_v2.txt');

    scalp_idx    = 1:27;
    nonscalp_idx = 28:33;   % Mastoid R/L, HEOG R/L, VEOG L, HEOG (bipolar R-L, created during re-referencing)

    % Uncorrected EOG sources for the eye tests (labels from the reref file)
    %   VEOG: above minus below the left eye; fallback VEOG L alone
    %   HEOG: right minus left outer canthus
    eog_veog = struct('labels', {{'FP1', 'VEOG L'}}, 'op', 'diff', ...
                      'fallback', struct('labels', {{'VEOG L'}}, 'op', 'single'));
    eog_heog = struct('labels', {{'HEOG R', 'HEOG L'}}, 'op', 'diff', ...
                      'fallback', []);

    % Channels left out of ICA because they are exact linear combinations
    % of other channels (see header, item 6).
    ica_exclude_labels = {'Mastoid L', 'HEOG'};

elseif strcmp(location, 'pc')

    % Providence College:
    % 31 scalp EEG channels, all with real 10-10 system coordinates -
    % no mastoid/EOG/reference channels in this montage, and re-referencing
    % (reref_eq_pchpl.txt) does not manufacture an additional channel the
    % way the Hampshire file creates HEOG. No split needed before clean_rawdata.
    %
    % IMPORTANT: unlike Hampshire, this reference scheme (single-channel
    % reference to TP9/ch10, not an average of two channels) is mathematically
    % full-rank - it does NOT force a structural rank deficiency. Do not assume
    % PC subjects will show "N-2" ICA components the way Hampshire subjects do;
    % full-rank (31) ICA output is the expected, correct result here. Any rank
    % deficiency on a PC subject reflects that subject's actual data (e.g. a
    % bridged/flat channel), not the reference scheme.
    %
    % CHECK (not changed in v3): if TP9 is a recorded channel kept in the
    % dataset, referencing to it makes TP9 flat; clean_rawdata would then
    % remove it and Stage 5 would interpolate it. Look for TP9 in
    % removed_channels.txt for every PC subject.
    %
    % NOTE: reref_eq_pchpl.txt has an inconsistent Label syntax for channels
    % 1-9 ("LabelFp1", no space) vs. channels 10-31 ("Label TP9", with space).
    % Verify this parses correctly in pop_eegchanoperator before trusting a
    % real run; safest fix is adding the missing spaces to match channels 10+.
    chan_num = 31;

    chan_locs_file = fullfile( ...
        eeglab_dir, 'sample_locs', 'M21_PC_31ch.ced');

    % Channel order for creating the .ced file if it is missing
    % (from PC_create_chan_locs.m / reref_eq_pchpl.txt). All 31 are scalp.
    ced_labels = { ...
        'Fp1','Fz','F3','F7','FT9','FC5','FC1','C3','T7','TP9', ...
        'CP5','CP1','Pz','P3','P7','O1','Oz','O2','P4','P8', ...
        'CP6','CP2','Cz','C4','T8','FT10','FC6','FC2','F4','F8','FP2'};
    ced_n_scalp = 31;
    reref_file = fullfile(DIR, 'reref_eq_pchpl.txt');

    scalp_idx    = 1:31;
    nonscalp_idx = [];   % no non-scalp channels in this montage

    % No EOG channels: frontal-pole proxies (item 3).
    %   VEOG proxy = mean(Fp1, Fp2)   blinks are large and positive here
    %   HEOG proxy = F7 - F8          lateral frontal difference
    eog_veog = struct('labels', {{'Fp1', 'Fp2'}}, 'op', 'mean', 'fallback', []);
    eog_heog = struct('labels', {{'F7', 'F8'}},   'op', 'diff', 'fallback', []);

    % Full-rank reference scheme: no channels need excluding from ICA.
    % The rank check in Stage 4 will still flag any subject whose data
    % are rank-deficient (e.g. a flat TP9 - see CHECK note above).
    ica_exclude_labels = {};

else

    error( ...
        'Unknown data collection location "%s". Use "hc" or "pc".', ...
        location);

end

%% Verify required files exist
%  Channel locations: read the montage .ced file if it exists; if not,
%  create it with the same logic as HC_create_chan_locs.m /
%  PC_create_chan_locs.m. Run as a local function so it cannot clear this
%  script's workspace, and so it writes into the eeglab_dir entered in
%  the dialog.

if ~isfile(chan_locs_file)
    fprintf('Channel locations file not found:\n  %s\nCreating it now...\n\n', chan_locs_file);
    chan_locs_file = create_chanlocs(eeglab_dir, chan_locs_file, ced_labels, ced_n_scalp);
    fprintf('Created channel locations file:\n  %s\n\n', chan_locs_file);
else
    fprintf('Channel locations file found:\n  %s\n', chan_locs_file);
end

if ~isfile(reref_file)
    error( ...
        'Re-reference file not found:\n  %s', ...
        reref_file);
end

%% Filename prefix used in every output file
if isempty(taskID)
    task_pfx = '';
else
    task_pfx = ['_' taskID];
end

%% -------------------------------------------------------------------------
%  2. Open output files
% -------------------------------------------------------------------------

tag_parts = {};
if ~isempty(studyID), tag_parts{end+1} = studyID; end
if ~isempty(taskID),  tag_parts{end+1} = taskID;  end
if ~isempty(binID),   tag_parts{end+1} = binID;   end
study_tag = strjoin(tag_parts, '_');

run_timestamp = char(datetime('now', 'Format', 'yyyyMMdd_HHmmss'));

folder_parts = [tag_parts, {run_timestamp}];
run_output_dir = fullfile(DIR, 'Pipeline_Logs', strjoin(folder_parts, '_'));
if ~isfolder(run_output_dir)
    mkdir(run_output_dir);
end

log_fname   = fullfile(run_output_dir, [study_tag '_pipeline_log.txt']);
chan_fname  = fullfile(run_output_dir, [study_tag '_removed_channels.txt']);
trial_fname = fullfile(run_output_dir, [study_tag '_trial_counts.csv']);
sme_fname   = fullfile(run_output_dir, [study_tag '_SME.csv']);

fid_log   = fopen(log_fname,   'w');
fid_chan  = fopen(chan_fname,  'w');
fid_trial = fopen(trial_fname, 'w');
fid_sme   = fopen(sme_fname,   'w');

if any([fid_log fid_chan fid_trial fid_sme] == -1)
    error('Could not open one or more output files for writing. Check folder permissions.');
end

if isempty(arj_win)
    arj_win_str = 'whole epoch';
else
    arj_win_str = sprintf('[%g %g] ms', arj_win(1), arj_win(2));
end

fprintf(fid_log, 'Pipeline log (v3.1) - %s\n', study_tag);
fprintf(fid_log, 'Run: %s\n', char(datetime('now', 'Format', 'dd-MMM-yyyy HH:mm:ss')));
fprintf(fid_log, 'Location: %s   Channels: %d   Srate: %d Hz\n', ...
    location, chan_num, srate);
fprintf(fid_log, 'Epoch: [%g %g] ms\n', epoch_vec(1), epoch_vec(2));
fprintf(fid_log, 'Peak-to-peak (scalp): %g uV, window %s, %d ms window / %d ms step\n', ...
    p2p_thresh, arj_win_str, p2p_winsize, p2p_winstep);
fprintf(fid_log, 'Blink step (uncorrected VEOG): %g uV;  saccade step (uncorrected HEOG): %g uV\n', ...
    blink_thresh, heog_thresh);
fprintf(fid_log, 'Eye-check window: [%g %g] ms, %d ms window / %d ms step\n', ...
    eye_win(1), eye_win(2), step_winsize, step_winstep);
fprintf(fid_log, 'VEOG source: %s of {%s};  HEOG source: %s of {%s}\n', ...
    eog_veog.op, strjoin(eog_veog.labels, ', '), eog_heog.op, strjoin(eog_heog.labels, ', '));
fprintf(fid_log, 'ICA fitted on %g Hz high-passed copy; weights applied to 0.1-30 Hz data\n', ica_hp);
if isempty(ica_exclude_labels)
    fprintf(fid_log, 'Channels excluded from ICA: none\n');
else
    fprintf(fid_log, 'Channels excluded from ICA (linearly dependent): %s\n', strjoin(ica_exclude_labels, ', '));
end
fprintf(fid_log, 'Channel locations file: %s\n', chan_locs_file);
fprintf(fid_log, 'Re-reference file: %s\n', reref_file);
fprintf(fid_log, 'clean_rawdata RNG seed: %d\n', rng_seed);
fprintf(fid_log, 'SME: window [%g %g] ms, channels {%s}\n\n', ...
    sme_win(1), sme_win(2), strjoin(sme_labels, ', '));

fprintf(fid_chan, 'Bad-channel removal log - %s\n', study_tag);
fprintf(fid_chan, 'Run: %s\n\n', char(datetime('now', 'Format', 'dd-MMM-yyyy HH:mm:ss')));

%% -------------------------------------------------------------------------
%  3. Initialise accumulators
% -------------------------------------------------------------------------
ICA_log = table( ...
    strings(nsubj, 1), ...
    nan(nsubj, 1), ...
    strings(nsubj, 1), ...
    'VariableNames', {'Subject', 'N_Removed_ICs', 'Status'});

trial_header_written = false;
sme_header_written   = false;
bin_labels           = {};
ica_removed_vec      = nan(nsubj, 1);
all_trial_counts     = [];
subj_duration_vec    = nan(nsubj, 1);   % seconds per subject, NaN if skipped
sme_all              = nan(nsubj, n_bdf_bins + 1);   % col 1 = pooled, 2.. = bins
sme_n_all            = nan(nsubj, n_bdf_bins + 1);
subj_ids_done        = strings(nsubj, 1);

%% =========================================================================
%  MAIN SUBJECT LOOP
%
%  Suffix chain built up across stages:
%    (none)  = loaded from subjID_taskID.set
%    _FLT    = band-pass filtered
%    _RSP    = resampled
%    _REF    = re-referenced
%    _ELS    = event list created
%    _CLN    = bad channels removed (automated)
%    _ICA1Hz = ICA (fitted on 1 Hz copy) artefact components removed
%    _INT    = bad channels interpolated + uncorrected EOG channels appended
%    _BIN    = bins assigned
%    _EPC    = epoched
%    _ARJ    = artifact-rejected epochs flagged
% =========================================================================

%% -------------------------------------------------------------------------
%  Pre-flight check: verify channel locations file exists.
% -------------------------------------------------------------------------
if ~isfile(chan_locs_file)
    fclose(fid_log); fclose(fid_chan); fclose(fid_trial); fclose(fid_sme);
    error('Channel locations file not found:\n  %s\nCreate the appropriate HC or PC .ced file first.', ...
        chan_locs_file);
end
fprintf('Pre-flight check passed: channel locations file found.\n');

pipeline_start = tic;   % overall run timer, starts here

% Set true to IGNORE existing ICA checkpoints and redo Stages 2-5 (including ICA) for
% every subject in the list. This overwrites the intermediate .set files in
% DATA/<subjID>/ -- back them up first. Leave false to reuse checkpoints, in which case
% ICA is NOT rerun for any subject who already has a *_ICA1Hz_INT.set file.
force_rerun = false;
fprintf(fid_log, 'force_rerun = %d\n', force_rerun);
fprintf(fid_log, 'MATLAB %s\n', version);
fprintf(fid_log, 'runica in use: %s\n', which('runica'));
fprintf(fid_log, 'clean_rawdata in use: %s\n\n', which('clean_rawdata'));

fids = [fid_log fid_chan fid_trial fid_sme];   % for abort_run

for subject = 1:nsubj

    subjID      = strtrim(subj_list{subject});
    subject_DIR = fullfile(DIR, 'DATA', subjID);

    fprintf('\n\n==============================\n');
    fprintf('Subject %d / %d : %s\n', subject, nsubj, subjID);
    fprintf('==============================\n');
    fprintf(fid_log, '\n--- Subject %s ---\n', subjID);

    ICA_log.Subject(subject) = string(subjID);
    subj_start = tic;   % per-subject timer

    % ------------------------------------------------------------------
    %  Check starting .set/.fdt files exist
    %  Expected: DATA/subjID/subjID_taskID.set
    % ------------------------------------------------------------------
    fname_base      = [subjID task_pfx];        % used only for loading the source .set/.fdt
    checkpoint_base = fname_base;                % bin-independent name, shared across both BDF passes
    output_base     = append_tag(fname_base, binID);   % used only from bin-assignment onward
    fname_set = [fname_base '.set'];
    fname_fdt = [fname_base '.fdt'];

    % ------------------------------------------------------------------
    %  Checkpoint check: has this subject already been through Stages
    %  2-5 in a previous v3 pass (e.g. the FS run)? If so, skip straight
    %  to bin assignment (Stage 6) and Stage 7 for THIS pass's BDF file.
    % ------------------------------------------------------------------
    checkpoint_set  = [checkpoint_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz_INT.set'];
    checkpoint_path = fullfile(subject_DIR, checkpoint_set);

    if isfile(checkpoint_path) && ~force_rerun

        fprintf('  Checkpoint found - loading %s\n', checkpoint_set);
        fprintf('  Skipping Stages 2a-5 (already completed in a previous pass)\n');
        fprintf(fid_log, '  Checkpoint found: %s - skipped Stages 2a-5\n', checkpoint_set);

        EEG = pop_loadset('filename', checkpoint_set, 'filepath', subject_DIR);
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, 'gui', 'off');
        eeglab redraw;

        % ICA did not run this pass - record that plainly.
        ICA_log.N_Removed_ICs(subject) = NaN;
        ICA_log.Status(subject)        = "checkpoint reused (see other pass for ICA count)";

    else
        % ------------------------------------------------------------------
        %  No checkpoint yet - run the full Stages 1-5 for this subject.
        % ------------------------------------------------------------------

        if ~isfile(fullfile(subject_DIR, fname_set)) || ...
           ~isfile(fullfile(subject_DIR, fname_fdt))
            fprintf(' *** WARNING: %s or .fdt not found - skipping %s ***\n', fname_set, subjID);
            fprintf(fid_log, '  SKIPPED - %s or .fdt not found\n', fname_set);
            ICA_log.Status(subject) = "skipped - set file missing";
            continue
        end

        % ------------------------------------------------------------------
        %  Load starting .set file
        % ------------------------------------------------------------------
        fprintf('\n-- Loading %s --\n', fname_set);
        EEG = pop_loadset('filename', fname_set, 'filepath', subject_DIR);

        if EEG.nbchan ~= chan_num
            error(['Subject %s: channel-count mismatch. Location "%s" expects ' ...
                   '%d channels, but the loaded dataset contains %d.'], ...
                   subjID, location, chan_num, EEG.nbchan);
        end

        EEG.setname = fname_base;
        EEG.datfile = fname_fdt;
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'gui', 'off');
        eeglab redraw;
        fprintf(fid_log, '  Loaded: %s\n', fname_set);

        % ------------------------------------------------------------------
        %  STAGE 2: Filter -> Resample -> Channel locations -> Re-reference
        %            -> Event list
        % ------------------------------------------------------------------
        fprintf('\n-- Stage 2: Filter / resample / ref / event list --\n');

        % Band-pass filter (0.1-30 Hz, Butterworth, DC removed)
        EEG = pop_basicfilter(EEG, 1:chan_num, ...
            'Boundary', 'boundary', ...
            'Cutoff',   [0.1 30], ...
            'Design',   'butter', ...
            'Filter',   'bandpass', ...
            'Order',    4, ...
            'RemoveDC', 'on');
        EEG.setname = [checkpoint_base '_FLT'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');

        % Downsample
        EEG = pop_resample(EEG, srate);
        EEG.setname = [checkpoint_base '_FLT_RSP'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');

        % Channel locations - must be added before pop_clean_rawdata (Stage 3)
        EEG = pop_chanedit(EEG, 'lookup', chan_locs_file);
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');

        pz_i = find(strcmpi({EEG.chanlocs.labels}, 'Pz'), 1);
        if ~isempty(pz_i)
            fprintf('DEBUG: Pz X immediately after pop_chanedit lookup: %s\n', mat2str(EEG.chanlocs(pz_i).X));
        end

        % Re-reference
        EEG = pop_eegchanoperator(EEG, reref_file, 'Saveas', 'off');
        EEG.setname = [checkpoint_base '_FLT_RSP_REF'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');

        % pop_eegchanoperator does not reliably preserve chanlocs geometry for
        % all formula-created channels (observed: Pz loses its X/Y/Z after this
        % step). Re-running ONLY the coordinate lookup restores it.
        EEG = pop_chanedit(EEG, 'lookup', chan_locs_file);

        pz_i = find(strcmpi({EEG.chanlocs.labels}, 'Pz'), 1);
        if ~isempty(pz_i)
            fprintf('DEBUG: Pz X after re-referencing + second lookup: %s\n', mat2str(EEG.chanlocs(pz_i).X));
        end

        % Create event list (bin-independent)
        EEG = pop_creabasiceventlist(EEG, ...
            'AlphanumericCleaning', 'on', ...
            'BoundaryNumeric',      {-99}, ...
            'BoundaryString',       {'boundary'}, ...
            'Eventlist', fullfile(subject_DIR, [checkpoint_base '_ELS.txt']));
        EEG.setname = [checkpoint_base '_FLT_RSP_REF_ELS'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');
        eeglab redraw;
        fprintf(fid_log, '  Stage 2 done: filter / resample / ref / event list\n');

        % ------------------------------------------------------------------
        %  STAGE 3: Automated bad-channel removal
        % ------------------------------------------------------------------
        fprintf('\n-- Stage 3: Automated bad-channel removal --\n');

        original_chanlocs = EEG.chanlocs;
        original_labels   = {EEG.chanlocs.labels};

        % Config check (first time through): every EOG source label must
        % exist in the montage. A missing label here is a configuration
        % error, not a bad channel, so stop the run.
        eog_needed = [eog_veog.labels, eog_heog.labels, ica_exclude_labels];
        if ~isempty(eog_veog.fallback), eog_needed = [eog_needed, eog_veog.fallback.labels]; end
        if ~isempty(eog_heog.fallback), eog_needed = [eog_needed, eog_heog.fallback.labels]; end
        norm_lab    = @(c) lower(strtrim(c));
        missing_cfg = eog_needed(~ismember(norm_lab(eog_needed), norm_lab(original_labels)));
        if ~isempty(missing_cfg)
            abort_run(sprintf(['Subject %s: EOG source label(s) {%s} not in montage. ' ...
                'Edit eog_veog / eog_heog in the location block. Labels present: %s'], ...
                subjID, strjoin(missing_cfg, ', '), strjoin(original_labels, ' ')), fids);
        end

        % Fixed seed so RANSAC channel selection is reproducible (item 4)
        rng(rng_seed, 'twister');

        if isempty(nonscalp_idx)
            % No non-scalp channels in this montage (e.g. PC)
            scalp_labels_before = {EEG.chanlocs.labels};

            EEG = pop_clean_rawdata(EEG, ...
                'FlatlineCriterion',  15, ...
                'ChannelCriterion',   0.65, ...
                'LineNoiseCriterion', 7, ...
                'Highpass',           'off', ...
                'BurstCriterion',     'off', ...
                'WindowCriterion',    'off', ...
                'BurstRejection',     'off', ...
                'Distance',           'Euclidian');

            scalp_labels_after = {EEG.chanlocs.labels};
            true_removed_scalp_labels = setdiff(scalp_labels_before, scalp_labels_after, 'stable');

        else
            % Non-scalp channels present (e.g. HC) - split them out before
            % cleaning.
            EEG_scalp    = pop_select(EEG, 'channel', scalp_idx);
            EEG_nonscalp = pop_select(EEG, 'channel', nonscalp_idx);

            scalp_labels_before = {EEG_scalp.chanlocs.labels};

            EEG_scalp = pop_clean_rawdata(EEG_scalp, ...
                'FlatlineCriterion',  15, ...
                'ChannelCriterion',   0.65, ...
                'LineNoiseCriterion', 7, ...
                'Highpass',           'off', ...
                'BurstCriterion',     'off', ...
                'WindowCriterion',    'off', ...
                'BurstRejection',     'off', ...
                'Distance',           'Euclidian');

            scalp_labels_after = {EEG_scalp.chanlocs.labels};
            true_removed_scalp_labels = setdiff(scalp_labels_before, scalp_labels_after, 'stable');

            assert(size(EEG_scalp.data, 2) == size(EEG_nonscalp.data, 2), ...
                'Subject %s: scalp and non-scalp subsets have different sample counts.', subjID);

            EEG = EEG_scalp;
            EEG.data     = [EEG_scalp.data; EEG_nonscalp.data];
            EEG.chanlocs = [EEG_scalp.chanlocs, EEG_nonscalp.chanlocs];
            EEG.nbchan   = size(EEG.data, 1);
            clear EEG_scalp EEG_nonscalp
        end

        fprintf('DEBUG: TRUE scalp channels removed (label-diff method): ');
        if isempty(true_removed_scalp_labels)
            fprintf('(none)\n');
        else
            fprintf('%s\n', strjoin(true_removed_scalp_labels, ', '));
        end

        if isfield(EEG.chaninfo, 'removedchans')
            EEG.chaninfo.removedchans = [];   % stale from Stage 2 lookup, not a real removal record
        end

        EEG = eeg_checkset(EEG);

        EEG.setname = [checkpoint_base '_FLT_RSP_REF_ELS_CLN'];
        EEG = pop_saveset(EEG, ...
            'filename', [EEG.setname '.set'], ...
            'filepath', subject_DIR);
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, 'gui', 'off');

        % Log removed channels
        fprintf(fid_chan, 'Subject: %s\n', subjID);
        if isempty(true_removed_scalp_labels)
            fprintf(fid_chan, '  No channels removed.\n\n');
            fprintf(fid_log,  '  Stage 3: no channels removed\n');
        else
            for ci = 1:length(true_removed_scalp_labels)
                fprintf(fid_chan, '  Removed: %s\n', true_removed_scalp_labels{ci});
            end
            fprintf(fid_chan, '\n');
            fprintf(fid_log, '  Stage 3: removed %d channel(s): %s\n', ...
                length(true_removed_scalp_labels), strjoin(true_removed_scalp_labels, ', '));
        end
        eeglab redraw;

        % ------------------------------------------------------------------
        %  STAGE 4: ICA
        %  4a. Save UNCORRECTED EOG signals for later blink/saccade checks.
        %  4b. Fit runica (extended) on a 1 Hz high-passed COPY.
        %  4c. Transfer weights to the 0.1-30 Hz data; classify with ICLabel;
        %      remove muscle/eye/line noise components with p >= 0.90.
        % ------------------------------------------------------------------
        fprintf('\n-- Stage 4: ICA --\n');

        % 4a. Uncorrected EOG proxies (continuous, same samples as EEG)
        [veog_raw, veog_msg] = make_eog_proxy(EEG, eog_veog);
        [heog_raw, heog_msg] = make_eog_proxy(EEG, eog_heog);
        if isempty(veog_raw)
            veog_raw = zeros(1, EEG.pnts);
            fprintf(fid_log, '  Stage 4: VEOG proxy unavailable (%s) - blink check will be SKIPPED\n', veog_msg);
        else
            fprintf(fid_log, '  Stage 4: uncorrected VEOG saved (%s)\n', veog_msg);
        end
        if isempty(heog_raw)
            heog_raw = zeros(1, EEG.pnts);
            fprintf(fid_log, '  Stage 4: HEOG proxy unavailable (%s) - saccade check will be SKIPPED\n', heog_msg);
        else
            fprintf(fid_log, '  Stage 4: uncorrected HEOG saved (%s)\n', heog_msg);
        end

        % 4b. ICA on a 1 Hz high-passed copy (item 1), excluding linearly
        %     dependent channels (item 6)
        cur_labels = lower(strtrim({EEG.chanlocs.labels}));
        ica_chanind = find(~ismember(cur_labels, lower(strtrim(ica_exclude_labels))));

        EEG_ica = pop_eegfiltnew(EEG, 'locutoff', ica_hp);

        % Rank check on the data ICA will see
        Xc  = double(EEG_ica.data(ica_chanind, :));
        Xc  = Xc - mean(Xc, 2);
        ev  = eig((Xc * Xc') / size(Xc, 2));
        data_rank = sum(ev > max(ev) * 1e-7);
        clear Xc
        fprintf(fid_log, '  Stage 4: %d channels to ICA (excluded: %s); estimated rank %d\n', ...
            numel(ica_chanind), strjoin_or_none(ica_exclude_labels), data_rank);
        if data_rank < numel(ica_chanind)
            fprintf(fid_log, ['  Stage 4 WARNING: data rank (%d) < channels given to ICA (%d) - ' ...
                'EEGLAB will reduce dimensions with PCA. Look for a flat or duplicated channel.\n'], ...
                data_rank, numel(ica_chanind));
        end

        EEG_ica = pop_runica(EEG_ica, ...
            'icatype',   'runica', ...
            'chanind',   ica_chanind, ...
            'extended',  1, ...
            'rndreset',  'no', ...
            'interrupt', 'on');

        % 4c. Transfer the decomposition to the 0.1-30 Hz data
        EEG.icaweights  = EEG_ica.icaweights;
        EEG.icasphere   = EEG_ica.icasphere;
        EEG.icachansind = EEG_ica.icachansind;
        EEG.icawinv     = pinv(EEG.icaweights * EEG.icasphere);
        EEG.icaact      = [];
        clear EEG_ica
        EEG = eeg_checkset(EEG, 'ica');

        EEG = pop_iclabel(EEG, 'default');

        EEG = pop_icflag(EEG, ...
            [NaN NaN; ...   % Brain       - keep all
             0.90  1; ...   % Muscle      - remove if p >= 0.90
             0.90  1; ...   % Eye         - remove if p >= 0.90
             NaN NaN; ...   % Heart       - keep
             0.90  1; ...   % Line noise  - remove if p >= 0.90
             NaN NaN; ...   % Channel noise
             NaN NaN]);     % Other

        rejected_ICs = find(EEG.reject.gcompreject);
        n_removed    = length(rejected_ICs);

        ICA_log.N_Removed_ICs(subject) = n_removed;
        ICA_log.Status(subject)        = "processed";
        ica_removed_vec(subject)       = n_removed;

        fprintf('  %d ICA component(s) removed (of %d)\n', n_removed, size(EEG.icaweights, 1));
        fprintf(fid_log, '  Stage 4: runica extended, rndreset=no, fitted on %g Hz copy; %d components\n', ...
            ica_hp, size(EEG.icaweights, 1));

        % Log the ICLabel class and probability of each removed component
        ic_classes = {'Brain','Muscle','Eye','Heart','LineNoise','ChanNoise','Other'};
        if n_removed > 0
            P = EEG.etc.ic_classification.ICLabel.classifications;
            parts = cell(1, n_removed);
            for k = 1:n_removed
                [pmax, cmax] = max(P(rejected_ICs(k), :));
                parts{k} = sprintf('IC%d %s %.2f', rejected_ICs(k), ic_classes{cmax}, pmax);
            end
            fprintf(fid_log, '  Stage 4: %d component(s) removed: %s\n', n_removed, strjoin(parts, '; '));
        else
            fprintf(fid_log, '  Stage 4: 0 components removed\n');
        end

        EEG = pop_subcomp(EEG, rejected_ICs, 0);
        EEG.setname = [checkpoint_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');
        eeglab redraw;

        % ------------------------------------------------------------------
        %  STAGE 5: Interpolate channels removed in Stage 3, restore the
        %           original channel order, append the uncorrected EOG
        %           channels at the end. Saved dataset = CHECKPOINT.
        % ------------------------------------------------------------------
        fprintf('\n-- Stage 5: Interpolation --\n');

        if ~isempty(true_removed_scalp_labels)
            fprintf('  Interpolating %d removed channel(s): %s\n', ...
                length(true_removed_scalp_labels), strjoin(true_removed_scalp_labels, ', '));

            [~, idx_in_original] = ismember(true_removed_scalp_labels, original_labels);
            removed_chanlocs = original_chanlocs(idx_in_original);

            EEG = eeg_interp(EEG, removed_chanlocs, 'spherical');
        else
            fprintf('  No removed channels - skipping interpolation\n');
        end

        current_labels = {EEG.chanlocs.labels};

        reorder = zeros(1, length(original_labels));
        for i = 1:length(original_labels)
            idx = find(strcmpi(current_labels, original_labels{i}));
            if isempty(idx)
                error('Subject %s: channel "%s" missing after interpolation.', subjID, original_labels{i});
            end
            if length(idx) > 1
                error('Subject %s: duplicate channel label "%s".', subjID, original_labels{i});
            end
            reorder(i) = idx;
        end

        EEG.data     = EEG.data(reorder, :);
        EEG.chanlocs = original_chanlocs;
        EEG.nbchan   = length(original_chanlocs);

        fprintf('  Channel order restored to original montage.\n');
        fprintf(fid_log, '  Stage 5: channel order restored to original montage\n');

        % Append uncorrected EOG channels (no scalp coordinates)
        EEG = append_channel(EEG, veog_raw, 'VEOG_uncorr');
        EEG = append_channel(EEG, heog_raw, 'HEOG_uncorr');
        EEG = eeg_checkset(EEG);
        fprintf(fid_log, '  Stage 5: appended VEOG_uncorr (ch %d), HEOG_uncorr (ch %d)\n', ...
            EEG.nbchan - 1, EEG.nbchan);

        EEG.setname = [checkpoint_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz_INT'];
        [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
            'setname', EEG.setname, ...
            'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
            'gui', 'off');

        eeglab redraw;
        fprintf(fid_log, '  Stage 5 done: checkpoint saved (%s)\n', [EEG.setname '.set']);

    end   % if isfile(checkpoint_path) ... else ...

    % ------------------------------------------------------------------
    %  STAGE 6: Assign bins for THIS pass's BDF file.
    % ------------------------------------------------------------------
    if isempty(binID)
        fprintf('\n-- Stage 6: Bin assignment --\n');
    else
        fprintf('\n-- Stage 6: Bin assignment (%s) --\n', binID);
    end

    EEG = pop_binlister(EEG, ...
        'BDF',       bdf_file, ...
        'ExportEL',  fullfile(subject_DIR, [output_base '_ELS_BIN.txt']), ...
        'IndexEL',   1, ...
        'SendEL2',   'EEG&Text', ...
        'UpdateEEG', 'on', ...
        'Voutput',   'EEG');

    [bins_ok, bin_msg] = check_bins_assigned(EEG, n_bdf_bins);
    if ~bins_ok
        abort_run(sprintf('Subject %s, Stage 6 (bin assignment): %s', subjID, bin_msg), fids);
    end
    fprintf('  %s\n', bin_msg);
    fprintf(fid_log, '  Stage 6: %s\n', bin_msg);

    EEG.setname = [output_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz_INT_BIN'];
    [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
        'setname', EEG.setname, ...
        'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
        'gui', 'off');
    eeglab redraw;
    fprintf(fid_log, '  Stage 6 done: bins assigned\n');

    % ------------------------------------------------------------------
    %  STAGE 7: Epoch -> Artifact detection -> Average -> SME
    % ------------------------------------------------------------------
    fprintf('\n-- Stage 7: Epoch / artifact detection / average / SME --\n');

    % Epoch and apply prestimulus baseline correction
    EEG = pop_epochbin(EEG, epoch_vec, 'pre');

    epoch_range_ms = [EEG.xmin EEG.xmax] * 1000;
    if EEG.trials <= 1 || any(abs(epoch_range_ms - epoch_vec) > 1000 / EEG.srate * 2)
        abort_run(sprintf(['Subject %s, Stage 7 (epoching): expected epochs of [%g %g] ms, ' ...
            'got %d trial(s) spanning [%.1f %.1f] ms.'], subjID, epoch_vec(1), epoch_vec(2), ...
            EEG.trials, epoch_range_ms(1), epoch_range_ms(2)), fids);
    end
    fprintf(fid_log, '  Stage 7: %d epochs created\n', EEG.trials);

    EEG.setname = [output_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz_INT_BIN_EPC'];
    [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
        'setname', EEG.setname, ...
        'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
        'gui', 'off');
    eeglab redraw;

    % --- Locate the uncorrected EOG channels ---------------------------
    all_labels = {EEG.chanlocs.labels};
    veog_ch = find(strcmp(all_labels, 'VEOG_uncorr'), 1);
    heog_ch = find(strcmp(all_labels, 'HEOG_uncorr'), 1);
    if isempty(veog_ch) || isempty(heog_ch)
        abort_run(sprintf(['Subject %s: VEOG_uncorr/HEOG_uncorr channels not found. ' ...
            'This dataset was not made by v3 Stage 5; set force_rerun = true.'], subjID), fids);
    end

    % --- 7a. Moving-window peak-to-peak, scalp channels -----------------
    if isempty(arj_win)
        p2p_win = [EEG.times(1) EEG.times(end)];
    else
        p2p_win = arj_win;
    end
    EEG = pop_artmwppth(EEG, ...
        'Channel',    scalp_idx, ...
        'Flag',       [1 2], ...
        'Threshold',  p2p_thresh, ...
        'Twindow',    p2p_win, ...
        'Windowsize', p2p_winsize, ...
        'Windowstep', p2p_winstep);
    n_flag_p2p = count_flagged(EEG);
    fprintf(fid_log, '  Stage 7a: peak-to-peak (scalp, [%g %g] ms): %d epochs flagged\n', ...
        p2p_win(1), p2p_win(2), n_flag_p2p);

    % --- 7b. Blinks during the stimulus: step function, uncorrected VEOG -
    if all(EEG.data(veog_ch, :, :) == 0, 'all')
        fprintf(fid_log, '  Stage 7b: blink check SKIPPED (no VEOG proxy for this subject)\n');
    else
        EEG = pop_artstep(EEG, ...
            'Channel',    veog_ch, ...
            'Flag',       [1 3], ...
            'Threshold',  blink_thresh, ...
            'Twindow',    eye_win, ...
            'Windowsize', step_winsize, ...
            'Windowstep', step_winstep);
        n_now = count_flagged(EEG);
        fprintf(fid_log, '  Stage 7b: blink step (VEOG_uncorr): %d additional epochs flagged\n', ...
            n_now - n_flag_p2p);
        n_flag_p2p = n_now;
    end

    % --- 7c. Saccades during the stimulus: step function, uncorrected HEOG
    if all(EEG.data(heog_ch, :, :) == 0, 'all')
        fprintf(fid_log, '  Stage 7c: saccade check SKIPPED (no HEOG proxy for this subject)\n');
    else
        EEG = pop_artstep(EEG, ...
            'Channel',    heog_ch, ...
            'Flag',       [1 4], ...
            'Threshold',  heog_thresh, ...
            'Twindow',    eye_win, ...
            'Windowsize', step_winsize, ...
            'Windowstep', step_winstep);
        n_now = count_flagged(EEG);
        fprintf(fid_log, '  Stage 7c: saccade step (HEOG_uncorr): %d additional epochs flagged\n', ...
            n_now - n_flag_p2p);
    end

    n_flag_total = count_flagged(EEG);
    fprintf(fid_log, '  Stage 7: total flagged %d / %d epochs (%.1f%%)\n', ...
        n_flag_total, EEG.trials, 100 * n_flag_total / EEG.trials);

    EEG.setname = [output_base '_FLT_RSP_REF_ELS_CLN_ICA1Hz_INT_BIN_EPC_ARJ'];
    [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
        'setname', EEG.setname, ...
        'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
        'gui', 'off');

    % Artifact summary to text file (per-flag breakdown)
    EEG = pop_summary_AR_eeg_detection(EEG, ...
        fullfile(subject_DIR, [output_base '_ARJ_SUM.txt']));
    [ALLEEG, EEG, CURRENTSET] = pop_newset(ALLEEG, EEG, CURRENTSET, ...
        'setname', EEG.setname, ...
        'save', fullfile(subject_DIR, [EEG.setname '.set']), ...
        'gui', 'off');
    eeglab redraw;

    % --- Average: good epochs only, include SEM -------------------------
    ERP = pop_averager(EEG, ...
        'Criterion',       'good', ...
        'ExcludeBoundary', 'on', ...
        'SEM',             'on');

    ERP.erpname = append_tag([subjID task_pfx], binID);
    pop_savemyerp(ERP, ...
        'erpname',  ERP.erpname, ...
        'filename', [ERP.erpname '.erp'], ...
        'filepath', subject_DIR, ...
        'warning',  'off');

    CURRENTERP         = CURRENTERP + 1;
    ALLERP(CURRENTERP) = ERP;
    eeglab redraw;
    erplab redraw;

    % --- Bin labels (from first subject) --------------------------------
    if isempty(bin_labels)
        if isfield(ERP, 'bindescr') && ~isempty(ERP.bindescr)
            bin_labels = strrep(ERP.bindescr, ',', ';');
        else
            bin_labels = arrayfun(@(b) sprintf('Bin%d', b), 1:n_bdf_bins, 'UniformOutput', false);
        end
    end

    % ------------------------------------------------------------------
    %  Collect trial counts per bin
    % ------------------------------------------------------------------
    counts = [];
    if isfield(ERP, 'ntrials') && isfield(ERP.ntrials, 'accepted')
        counts = ERP.ntrials.accepted;   % 1 x nBins

        if isempty(all_trial_counts)
            all_trial_counts = counts;
        else
            all_trial_counts = [all_trial_counts; counts]; %#ok<AGROW>
        end

        if ~trial_header_written
            fprintf(fid_trial, 'Subject');
            fprintf(fid_trial, ',%s', bin_labels{:});
            fprintf(fid_trial, '\n');
            trial_header_written = true;
        end

        fprintf(fid_trial, '%s', subjID);
        fprintf(fid_trial, ',%d', counts);
        fprintf(fid_trial, '\n');

        fprintf(fid_log, '  Stage 7: accepted trials per bin: %s\n', num2str(counts));
    else
        fprintf(fid_log, '  Stage 7: ntrials.accepted not available\n');
    end

    % ------------------------------------------------------------------
    %  SME (analytic, mean amplitude): SD of single-trial mean amplitudes
    %  in sme_win, averaged over the SME channel ROI, divided by sqrt(N)
    %  of accepted trials. Computed per bin and pooled over all binned
    %  accepted trials.
    % ------------------------------------------------------------------
    [sme_ch, ~] = ismember(lower(sme_labels), lower(all_labels));
    if ~any(sme_ch)
        abort_run(sprintf('Subject %s: none of the SME channels {%s} found.', ...
            subjID, strjoin(sme_labels, ', ')), fids);
    end
    if ~all(sme_ch)
        fprintf(fid_log, '  SME: channel(s) not found and ignored: %s\n', ...
            strjoin(sme_labels(~sme_ch), ', '));
    end
    sme_idx = find(ismember(lower(all_labels), lower(sme_labels(sme_ch))));

    [sme_vals, sme_n] = compute_asme(EEG, n_bdf_bins, sme_idx, sme_win);
    sme_all(subject, :)   = sme_vals;
    sme_n_all(subject, :) = sme_n;
    subj_ids_done(subject) = string(subjID);

    % Cross-check accepted counts against the averager
    if ~isempty(counts) && numel(counts) == n_bdf_bins && any(sme_n(2:end) ~= counts)
        fprintf(fid_log, ['  SME WARNING: accepted-trial counts used for SME differ from ' ...
            'ERP.ntrials.accepted in %d bin(s) - check rejection flags / boundary epochs\n'], ...
            sum(sme_n(2:end) ~= counts));
    end

    if ~sme_header_written
        fprintf(fid_sme, 'Subject,N_pooled,SME_pooled');
        for b = 1:n_bdf_bins
            fprintf(fid_sme, ',N_%s,SME_%s', bin_labels{b}, bin_labels{b});
        end
        fprintf(fid_sme, '\n');
        sme_header_written = true;
    end
    fprintf(fid_sme, '%s', subjID);
    for c = 1:(n_bdf_bins + 1)
        fprintf(fid_sme, ',%d,%.4f', sme_n(c), sme_vals(c));
    end
    fprintf(fid_sme, '\n');

    fprintf(fid_log, '  SME [%g %g] ms, {%s}: pooled = %.3f uV (N = %d)\n', ...
        sme_win(1), sme_win(2), strjoin(all_labels(sme_idx), ' '), sme_vals(1), sme_n(1));

    subj_elapsed = toc(subj_start);
    subj_duration_vec(subject) = subj_elapsed;

    fprintf('  Subject %s completed in %s\n', subjID, format_duration(subj_elapsed));
    fprintf(fid_log, '  Stage 7: subject completed in %.1f s (%s)\n', ...
        subj_elapsed, format_duration(subj_elapsed));
    fprintf(fid_log, '  COMPLETED\n');

end  % subject loop


pipeline_elapsed = toc(pipeline_start);
fprintf('\n\nTotal pipeline runtime: %s (%.1f minutes)\n', ...
    format_duration(pipeline_elapsed), pipeline_elapsed/60);

%% =========================================================================
%  Post-loop: write ICA log and summary statistics
% =========================================================================

%% ICA log CSV
ica_log_fname = fullfile(run_output_dir, [study_tag '_ICA_log.csv']);
writetable(ICA_log, ica_log_fname);
fprintf('\nICA log saved: %s\n', ica_log_fname);

%% Summary statistics (for the Methods section)
sum_fname = fullfile(run_output_dir, [study_tag '_summary_stats.txt']);
fid_sum   = fopen(sum_fname, 'w');

fprintf(fid_sum, 'Summary statistics for Methods section\n');
fprintf(fid_sum, 'Study: %s   Task: %s\n', studyID, taskID);
fprintf(fid_sum, 'Run: %s\n\n', char(datetime('now', 'Format', 'dd-MMM-yyyy HH:mm:ss')));

% Subject processing time
valid_durations = subj_duration_vec(~isnan(subj_duration_vec));
if ~isempty(valid_durations)
    fprintf(fid_sum, '--- Per-subject processing time ---\n');
    fprintf(fid_sum, '  N subjects: %d\n',   length(valid_durations));
    fprintf(fid_sum, '  Mean:  %s\n',        format_duration(mean(valid_durations)));
    fprintf(fid_sum, '  SD:    %.1f s\n',    std(valid_durations));
    fprintf(fid_sum, '  Range: %s - %s\n\n', ...
        format_duration(min(valid_durations)), format_duration(max(valid_durations)));
end

fprintf(fid_sum, '--- Total pipeline runtime ---\n');
fprintf(fid_sum, '  %s (%.1f minutes)\n\n', format_duration(pipeline_elapsed), pipeline_elapsed/60);

% ICA
valid_ica = ica_removed_vec(~isnan(ica_removed_vec));
if ~isempty(valid_ica)
    fprintf(fid_sum, '--- ICA components removed ---\n');
    fprintf(fid_sum, '  N subjects: %d\n',    length(valid_ica));
    fprintf(fid_sum, '  Mean:  %.1f\n',        mean(valid_ica));
    fprintf(fid_sum, '  SD:    %.1f\n',        std(valid_ica));
    fprintf(fid_sum, '  Range: %d - %d\n\n',  min(valid_ica), max(valid_ica));
    fprintf('\nICA components removed: M = %.1f, SD = %.1f, range %d-%d\n', ...
        mean(valid_ica), std(valid_ica), min(valid_ica), max(valid_ica));
end

% Trial counts per bin
if ~isempty(all_trial_counts)
    fprintf(fid_sum, '--- Accepted trials per condition ---\n');
    for b = 1:size(all_trial_counts, 2)
        col = all_trial_counts(:, b);
        col = col(~isnan(col));
        if ~isempty(bin_labels)
            lbl = bin_labels{b};
        else
            lbl = sprintf('Bin %d', b);
        end
        fprintf(fid_sum, '  %s\n',              lbl);
        fprintf(fid_sum, '    N:     %d\n',     length(col));
        fprintf(fid_sum, '    Mean:  %.1f\n',   mean(col));
        fprintf(fid_sum, '    SD:    %.1f\n',   std(col));
        fprintf(fid_sum, '    Range: %d - %d\n', min(col), max(col));
    end
    fprintf(fid_sum, '\n');
end

% SME
done = subj_ids_done ~= "";
if any(done)
    fprintf(fid_sum, '--- Data quality: analytic SME, mean amplitude [%g %g] ms, channels {%s} ---\n', ...
        sme_win(1), sme_win(2), strjoin(sme_labels, ' '));
    fprintf(fid_sum, '  RMS = root mean square across subjects (Luck et al., 2021)\n');
    fprintf(fid_sum, '  "Inspect" = SME > 2 x median for that column (screening heuristic, not a published cutoff)\n\n');

    cols_to_report = 1;                         % pooled always
    if n_bdf_bins <= 20
        cols_to_report = 1:(n_bdf_bins + 1);    % per bin only if few bins
    else
        fprintf(fid_sum, '  (%d bins: per-bin SME is in the CSV only)\n', n_bdf_bins);
    end

    for c = cols_to_report
        if c == 1
            lbl = 'Pooled (all binned accepted trials)';
        else
            lbl = bin_labels{c - 1};
        end
        x  = sme_all(done, c);
        ok = ~isnan(x);
        fprintf(fid_sum, '  %s\n', lbl);
        if ~any(ok)
            fprintf(fid_sum, '    SME undefined (fewer than 2 accepted trials per subject)\n');
            continue
        end
        xs = x(ok);
        fprintf(fid_sum, '    N subjects: %d\n',          numel(xs));
        fprintf(fid_sum, '    RMS SME:    %.3f uV\n',      sqrt(mean(xs .^ 2)));
        fprintf(fid_sum, '    Median:     %.3f uV\n',      median(xs));
        fprintf(fid_sum, '    Range:      %.3f - %.3f uV\n', min(xs), max(xs));
        ids  = subj_ids_done(done);
        flag = ok & (x > 2 * median(xs));
        if any(flag)
            fprintf(fid_sum, '    Inspect:    %s\n', strjoin(cellstr(ids(flag)), ', '));
        end
    end
end

fclose(fid_sum);

%% Close all open output files
fclose(fid_log);
fclose(fid_chan);
fclose(fid_trial);
fclose(fid_sme);

fprintf('\n\nAll output files written to: %s\n', run_output_dir);
fprintf('  %s\n', log_fname);
fprintf('  %s\n', chan_fname);
fprintf('  %s\n', trial_fname);
fprintf('  %s\n', sme_fname);
fprintf('  %s\n', ica_log_fname);
fprintf('  %s\n', sum_fname);
fprintf('\nPipeline complete.\n');

%% =========================================================================
%  Run the appropriate downstream grand-average and measurement scripts
%  after reviewing individual ERPs and finalising subject inclusion.
% =========================================================================


%% -------------------------------------------------------------------------
%  Local helper functions
% -------------------------------------------------------------------------
function s = format_duration(seconds_elapsed)
    % Formats a duration in seconds as "Hh MMm SSs" or "MMm SSs" if under an hour.
    h = floor(seconds_elapsed / 3600);
    m = floor(mod(seconds_elapsed, 3600) / 60);
    s_val = mod(seconds_elapsed, 60);
    if h > 0
        s = sprintf('%dh %02dm %02.0fs', h, m, s_val);
    else
        s = sprintf('%dm %02.0fs', m, s_val);
    end
end

function out_ced = create_chanlocs(eeglab_dir, out_ced, mont_labels, n_scalp)
    % Builds a montage .ced file (M21_Hampshire_32ch.ced or M21_PC_31ch.ced).
    % Same logic as HC_create_chan_locs.m and PC_create_chan_locs.m:
    %   coordinates from Standard-10-10-Cap33.ced (EEGLAB sample_locs),
    %   channel order as given in mont_labels (from the montage's reref file).
    % Channels 1..n_scalp get scalp coordinates; any after that (HC
    % mastoids/EOG) get none.
    % If out_ced cannot be written, falls back to the current folder and
    % returns the path actually written.
    src_ced = fullfile(eeglab_dir, 'sample_locs', 'Standard-10-10-Cap33.ced');
    if ~isfile(src_ced)
        error('Source coordinate file for .ced creation not found:\n  %s', src_ced);
    end

    n_total = numel(mont_labels);
    [~, out_name, out_ext] = fileparts(out_ced);

    ced        = readlocs(src_ced);
    ced_labels = {ced.labels};

    % Look up every scalp coordinate before opening the output file, so a
    % missing label never leaves a half-written .ced behind.
    src_idx = zeros(1, n_scalp);
    for i = 1:n_scalp
        idx = find(strcmpi(ced_labels, mont_labels{i}));
        if isempty(idx)
            error('No coordinate found for electrode "%s" in %s.', mont_labels{i}, src_ced);
        end
        if numel(idx) > 1
            error('Multiple coordinates found for electrode "%s" in %s.', mont_labels{i}, src_ced);
        end
        src_idx(i) = idx;
    end

    fid = fopen(out_ced, 'w');
    if fid == -1
        warning('Could not write to %s - saving to current directory instead.', out_ced);
        out_ced = fullfile(pwd, [out_name out_ext]);
        fid = fopen(out_ced, 'w');
        if fid == -1
            error('Could not open output file for writing: %s', out_ced);
        end
    end

    fprintf(fid, 'number\tlabels\ttheta\tradius\tX\tY\tZ\tsph_theta\tsph_phi\tsph_radius\n');
    for i = 1:n_total
        if i <= n_scalp
            s = ced(src_idx(i));
            fprintf(fid, '%d\t%s\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\n', ...
                i, mont_labels{i}, s.theta, s.radius, s.X, s.Y, s.Z, ...
                s.sph_theta, s.sph_phi, s.sph_radius);
            fprintf('  Ch %2d: %-10s -> "%s"  X=%.4f Y=%.4f Z=%.4f\n', ...
                i, mont_labels{i}, ced_labels{src_idx(i)}, s.X, s.Y, s.Z);
        else
            fprintf(fid, '%d\t%s\t\t\t\t\t\t\t\t\n', i, mont_labels{i});
            fprintf('  Ch %2d: %-10s -> non-EEG, no coordinates\n', i, mont_labels{i});
        end
    end
    fclose(fid);

    % Verify by reading back
    verify = readlocs(out_ced);
    if numel(verify) ~= n_total
        error('Created %s but read back %d channels (expected %d).', ...
            out_ced, numel(verify), n_total);
    end
    fprintf('  Verified: %d channels read back (first: %s, last scalp: %s)\n', ...
        numel(verify), verify(1).labels, verify(n_scalp).labels);
    if n_total > n_scalp
        fprintf('  First non-EEG channel: %s\n', verify(n_scalp + 1).labels);
    end
end

function nbin = validate_bdf(bdf_file)
    % Checks the structure of a bin descriptor file: every bin is a
    % "Bin N" header (N = 1, 2, 3, ... with no gaps), a description line,
    % and an event-code line containing "{". Blank lines are ignored.
    % Also rejects descriptions containing "bin": ERPLAB's parser misread
    % the description "..._bindic_..." as a new bin header (inferred from
    % the error it produced, not from ERPLAB documentation).
    txt   = strtrim(regexp(fileread(bdf_file), '\r?\n', 'split'));
    lines = txt(~cellfun(@isempty, txt));
    if mod(numel(lines), 3) ~= 0
        error(['BDF check failed (%s): %d non-blank lines, not a multiple of 3 ' ...
               '(header, description, event codes).'], bdf_file, numel(lines));
    end
    nbin = numel(lines) / 3;
    for b = 1:nbin
        hdr  = lines{3*b - 2};
        desc = lines{3*b - 1};
        code = lines{3*b};
        tok  = regexp(hdr, '^[Bb][Ii][Nn]\s+(\d+)$', 'tokens', 'once');
        if isempty(tok) || str2double(tok{1}) ~= b
            error('BDF check failed (%s): expected "Bin %d", found "%s".', bdf_file, b, hdr);
        end
        if ~isempty(strfind(lower(desc), 'bin'))
            error(['BDF check failed (%s): description of Bin %d contains "bin" ' ...
                   '("%s"); ERPLAB may read it as a bin header.'], bdf_file, b, desc);
        end
        if isempty(strfind(code, '{'))
            error('BDF check failed (%s): Bin %d event-code line has no "{": "%s".', ...
                bdf_file, b, code);
        end
    end
end

function [ok, msg] = check_bins_assigned(EEG, n_expected)
    % Confirms pop_binlister produced an EVENTLIST with the expected number
    % of bins and at least one event assigned to a bin.
    ok = false;
    if ~isfield(EEG, 'EVENTLIST') || isempty(EEG.EVENTLIST) || ...
            ~isfield(EEG.EVENTLIST, 'eventinfo') || isempty(EEG.EVENTLIST.eventinfo)
        msg = 'no EVENTLIST after pop_binlister (BDF probably failed to parse).';
        return
    end
    if isfield(EEG.EVENTLIST, 'nbin') && EEG.EVENTLIST.nbin ~= n_expected
        msg = sprintf('EVENTLIST has %d bins but the BDF defines %d.', ...
            EEG.EVENTLIST.nbin, n_expected);
        return
    end
    bini       = {EEG.EVENTLIST.eventinfo.bini};
    n_assigned = sum(cellfun(@(x) any(x > 0), bini));
    if n_assigned == 0
        msg = 'no events were assigned to any bin.';
        return
    end
    ok  = true;
    msg = sprintf('%d events assigned to bins (%d bins defined).', n_assigned, n_expected);
end

function abort_run(msg, fids)
    % Logs the reason, closes the output files, and stops the pipeline.
    fprintf(fids(1), '\n  RUN ABORTED: %s\n', msg);
    for k = 1:numel(fids)
        fclose(fids(k));
    end
    error('Pipeline stopped. %s', msg);
end

function s = append_tag(base, tag)
    % Appends '_' + tag to base only if tag is non-empty.
    if isempty(tag)
        s = base;
    else
        s = [base '_' tag];
    end
end

function [x, msg] = make_eog_proxy(EEG, spec)
    % Builds a 1 x pnts EOG signal from continuous EEG according to spec:
    %   spec.labels = cell of channel labels
    %   spec.op     = 'single' (labels{1}), 'mean' (mean of labels),
    %                 'diff' (labels{1} - labels{2})
    % Returns x = [] with an explanation if a source channel is absent
    % (e.g. removed as bad in Stage 3). If spec.fallback is non-empty, it
    % is tried when the primary spec cannot be built.
    labs = strtrim({EEG.chanlocs.labels});
    idx  = zeros(1, numel(spec.labels));
    for k = 1:numel(spec.labels)
        m = find(strcmpi(labs, strtrim(spec.labels{k})), 1);
        if isempty(m)
            primary_msg = sprintf('source channel "%s" not present (removed as bad?)', spec.labels{k});
            if isfield(spec, 'fallback') && ~isempty(spec.fallback)
                fb = spec.fallback;
                fb.fallback = [];
                [x, fb_msg] = make_eog_proxy(EEG, fb);
                if isempty(x)
                    msg = sprintf('%s; fallback also failed: %s', primary_msg, fb_msg);
                else
                    msg = sprintf('FALLBACK %s (%s)', fb_msg, primary_msg);
                end
            else
                x   = [];
                msg = primary_msg;
            end
            return
        end
        idx(k) = m;
    end
    switch spec.op
        case 'single'
            x = double(EEG.data(idx(1), :));
        case 'mean'
            x = mean(double(EEG.data(idx, :)), 1);
        case 'diff'
            x = double(EEG.data(idx(1), :)) - double(EEG.data(idx(2), :));
        otherwise
            error('Unknown EOG proxy op "%s".', spec.op);
    end
    msg = sprintf('%s of %s', spec.op, strjoin(spec.labels, ', '));
end

function s = strjoin_or_none(c)
    if isempty(c)
        s = 'none';
    else
        s = strjoin(c, ', ');
    end
end

function EEG = append_channel(EEG, x, label)
    % Appends one data row with a location-free chanlocs entry.
    newloc = EEG.chanlocs(1);
    fn = fieldnames(newloc);
    for f = 1:numel(fn)
        newloc.(fn{f}) = [];
    end
    newloc.labels = label;
    if isfield(newloc, 'type')
        newloc.type = 'EOG';
    end
    EEG.data(end + 1, :) = cast(x, 'like', EEG.data);
    EEG.chanlocs(end + 1) = newloc;
    EEG.nbchan = size(EEG.data, 1);
end

function n = count_flagged(EEG)
    % Number of epochs currently marked for rejection (ERPLAB mirrors its
    % artifact flags into EEG.reject.rejmanual).
    if isfield(EEG.reject, 'rejmanual') && ~isempty(EEG.reject.rejmanual)
        n = sum(EEG.reject.rejmanual > 0);
    else
        n = 0;
    end
end

function binof = epoch_bins(EEG)
    % For each epoch, the bin(s) of its time-locking (latency 0) event.
    binof = cell(1, EEG.trials);
    for e = 1:EEG.trials
        ep   = EEG.epoch(e);
        lat  = ep.eventlatency;
        bini = ep.eventbini;
        if iscell(lat)
            latv = cellfun(@(v) double(v(1)), lat);
        else
            latv = double(lat);
        end
        [~, k] = min(abs(latv));
        if iscell(bini)
            v = bini{k};
        else
            v = bini;
        end
        binof{e} = v(v > 0);
    end
end

function [sme, n] = compute_asme(EEG, nbin, chan_idx, win_ms)
    % Analytic SME for a mean-amplitude score (Luck et al., 2021):
    %   SME = SD(single-trial mean amplitudes) / sqrt(N)
    % Single-trial score = mean voltage in win_ms, averaged over chan_idx.
    % Uses accepted (non-flagged) epochs only.
    % Output column 1 = pooled over all binned accepted epochs (includes
    % between-condition variance, so it is a slight overestimate);
    % columns 2..nbin+1 = per bin. NaN where N < 2.
    tw = EEG.times >= win_ms(1) & EEG.times <= win_ms(2);
    if ~any(tw)
        error('SME window [%g %g] ms contains no samples.', win_ms(1), win_ms(2));
    end
    rej = false(1, EEG.trials);
    if isfield(EEG.reject, 'rejmanual') && numel(EEG.reject.rejmanual) == EEG.trials
        rej = EEG.reject.rejmanual > 0;
    end
    amp   = squeeze(mean(mean(double(EEG.data(chan_idx, tw, :)), 1), 2));
    amp   = amp(:)';
    binof = epoch_bins(EEG);

    sme = nan(1, nbin + 1);
    n   = zeros(1, nbin + 1);

    sel  = ~rej & cellfun(@(v) ~isempty(v), binof);
    n(1) = sum(sel);
    if n(1) >= 2
        sme(1) = std(amp(sel)) / sqrt(n(1));
    end
    for b = 1:nbin
        sel = ~rej & cellfun(@(v) any(v == b), binof);
        n(b + 1) = sum(sel);
        if n(b + 1) >= 2
            sme(b + 1) = std(amp(sel)) / sqrt(n(b + 1));
        end
    end
end
