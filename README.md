# ScanImageAutomation

Operational PowerShell automation for ScanImage session cleanup, external file
copying, and upload gating.

This repository intentionally tracks only reusable code and templates. Runtime
state, logs, machine-specific configs, and backups are ignored by git.

For the current end-to-end design, component versions, three consolidation
choices, manifest rules, file naming, CopyWorker matching, and upload gates,
see `WORKFLOW_GUIDE.md`. Legacy recovery commands remain in `OPERATIONS.md`.

## Active Automations

- `ScanImageCompletedSessionUpload`
  - Runs daily at 17:00 and 19:00 local time. Task Scheduler shows 18:00 and
    20:00 because the triggers were saved in summer time.
  - Calls `scripts\upload\upload_completed_sessions_from_config.ps1`.
  - Uploads complete session folders after local validation.

- `ScanImageSecurityConstitutionWatch`
  - Runs daily at 00:00.
  - Calls `security\Test-SecurityConstitution.ps1` and alerts through
    `SCANIMAGE_SECURITY_WEBHOOK_URL` when protected files change.

- `ScanImageCopySourceNetworkCheck`
  - Runs daily at 00:00.
  - Calls `scripts\network\check_copy_sources.ps1`.
  - Checks access to the Mini2P auxiliary tracking and BPod shares.

- `workers\CopyWorker\external_copy_worker.ps1`
  - Launched by the ScanImage/MATLAB consolidation user function through job
    files under `state\copy_jobs`.
  - Copies tracking, BPod session outputs, and protocol backups.
  - Writes `external_copy_status.json` into each session folder.

## Core Files

- `workers\CopyWorker\external_copy_worker.ps1`
  - External copy worker.
  - Guards BPod `.mat` timing against the ScanImage `.tif/.h5` reference.
  - Keeps BPod summary `.txt/.csv` paired to the selected `.mat`.

- `scripts\upload\upload_completed_sessions_from_config.ps1`
  - Upload gate and transfer runner.
  - Requires expected imaging, tracking, and copy status evidence before upload.
  - Ignores metadata files when checking folder stability.

- `scripts\upload\verify_session_folder_for_upload.ps1`
  - Independent verifier. The CopyWorker runs it automatically after every
    standard session copy; it is also the manual repair helper.
  - Re-checks a session folder after files are manually fixed and can rewrite
    `external_copy_status.json` with `-UpdateStatus`.

- `scripts\upload\set_upload_manual_review.ps1`
  - Exception helper.
  - Records a manual approval in `external_copy_status.json` when an upload
    should proceed despite a known allowed issue.

- `scripts\network\check_copy_sources.ps1`
  - Verifies the tracking and BPod network shares.

- `scripts\discord\Send-DiscordAlert.ps1`
  - Shared Discord webhook sender. Upload, copy, verifier and tracking-repair
    alerts are disabled (`discord.enabled: false`) since 2026-12-19; results
    are in logs and status files only. Security alerts are separate and stay on.

## Expected Behavior

Each item is intended. Check here before treating it as a fault.

### CopyWorker

- **Output goes to log files.** MATLAB starts the worker with
  `start "" /B ... > <job>_worker.log 2>&1`, and the verifier writes to
  `logs\copy_worker\`. Why: with `start /B` the worker inherits MATLAB's
  `system()` pipe, which nobody reads; once it filled, workers stopped forever
  at `RUNNING` (2026-12-10 to 12-18).
- **Time anchor is the TIFF/H5 file time**, not the consolidation or popup
  time. Why: consolidation can happen long after acquisition.
- **The BPod `.mat` is chosen by the start time in its file name**, which must
  overlap the imaging interval. Summary `.txt`/`.csv` are paired to that
  `.mat` by name. These files must match the session date.
- **The protocol backup `.m` can carry another session's date** in its name.
  Why: BPod keeps the protocol file's original modification time, so every
  backup has the protocol's last edit time and the worker takes any one of
  them. The file is protocol code, not session data; its content only changes
  when the protocol is edited. Its date is not checked.
- **Tracking MP4 modification time is ignored.** Why: post-session merging
  rewrites it. MP4 and CSV are paired by their Bonsai timestamp token.
- **Tracking timing:** up to 5 min from imaging end is `OK`, 5-10 min is
  `WARN`, more than 10 min is not selected (`FAIL`).
- **Copy sources** use the auxiliary PC's IP (`mini2pAuxIp`) and fall back to
  its host name (`mini2pAuxHostName`) when the IP share is unreachable. Jobs
  that still name a legacy IP (`mini2pAuxLegacyIps`) get the same fallback.
- **Rerunning a job is safe.** Files are copied with overwrite and the status
  and manifest are rewritten.

### Manifest

- **Training sessions:** `behavior_sessions[].session_type` and `day_type`
  are `"training"`. A session stopped early has `elapsed_sec: null` and keeps
  its `completed_trials`; this is a valid training record. Rules and fields
  are defined in `COLLECTION_MANIFEST.md` and `README.md` of the ScanimagePC
  repository (`Documents\MATLAB\UserFunction`).
- **Encoding:** `collection_manifest.json` is written as UTF-8 without a BOM
  by MATLAB and the CopyWorker, and read back as UTF-8. Manifests written
  before 2026-12-19 have a BOM; the server removes it.

### Upload

- **Window:** the scheduled run takes session folders whose modification time
  is within `sinceDays` (5). Older sessions need
  `-SessionDate yyyy-MM-dd`.
- **Stability wait:** a folder waits until its newest file is at least
  `stableMinutes` (10) old. After a copy rerun, expect `WAIT ... not stable
  yet` for 10 minutes.
- **`WAIT ... CopyWorker status is RUNNING`** has no timeout. If it lasts
  longer than a session copy (minutes), check for a stuck
  `external_copy_worker.ps1` process.
- **WinSCP `Error creating folder ... Error code 4`** appears when the remote
  folder already exists. It is harmless; the session result is the following
  `DONE` or `FAILED` line.
- **`SKIP already uploaded`** means the upload state already records the
  session, for example from the other daily run.
- **Warnings do not block upload** (`allowWarnings: true`); failures do.

### Verifier

- Checks the `.mat` start time against the imaging interval, summary and
  tracking file times, and animal codes. For the protocol backup `.m` it
  checks only presence and animal code.

## Local Configs

Copy these templates to machine-local config files and fill them in locally:

- `config\upload_sessions_config.template.json`
- `config\copy_sources_config.template.json`

The real config files are intentionally ignored:

- `config\upload_sessions_config.json`
- `config\copy_sources_config.json`

Site-specific values are kept only in these local files, never in code or
documentation. Scripts read them through `scripts\common\site_config.ps1`
and stop with an error when a value is missing.

| Key (`copy_sources_config.json`) | Meaning |
| --- | --- |
| `mini2pAuxIp` | Current IP of the auxiliary (tracking/BPod) PC |
| `mini2pAuxLegacyIps` | Earlier IPs that may still appear in old copy jobs |
| `mini2pAuxHostName` | Host name used when the IP share is unreachable |
| `trackingPath`, `bpodPath` | Tracking and BPod shares |
| `dataRoot` | Local session data root, written `<dataRoot>` in the docs |
| `rspaceOpsRoot` | RSpace operations share used by the backfill script |

`upload_sessions_config.json` holds the upload `dataRoot`, `remoteRoot` and
server credentials.

## Useful Commands

Dry-run upload screening:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "C:\Users\ScanImage\Documents\ScanImageAutomation\scripts\upload\upload_completed_sessions_from_config.ps1" `
  -DryRun
```

Verify a manually repaired session and rewrite its status:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "C:\Users\ScanImage\Documents\ScanImageAutomation\scripts\upload\verify_session_folder_for_upload.ps1" `
  -SessionPath "<dataRoot>\SESSION_FOLDER_NAME" `
  -UpdateStatus
```

Approve a reviewed exception:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File "C:\Users\ScanImage\Documents\ScanImageAutomation\scripts\upload\set_upload_manual_review.ps1" `
  -SessionPath "<dataRoot>\SESSION_FOLDER_NAME" `
  -ReviewedBy "jisoo" `
  -Note "Checked manually; allowed exception." `
  -AllowCopyStatusFailure
```
