# AWS Sync Backup

`aws-sync` is a small macOS backup project for pushing local directories and an attached Time Machine HDD to Amazon S3 with the AWS CLI.

The regular configured sources are incremental `aws s3 sync` backups: only changed or newly added files are uploaded. The Time Machine source is treated differently: the script mirrors the attached backup volume into one stable S3 prefix and enables remote deletion so the S3 copy reflects the current state of the disk.

The Time Machine upload is an offsite file mirror only. It is not a native Time Machine destination and should not be treated as a drop-in Time Machine restore target.

## Files

- `backup.sh`: main backup runner
- `healthcheck.sh`: companion watchdog for missed runs and stale success detection
- `install.sh`: installs missing dependencies with Homebrew and installs `PyYAML`
- `scripts/parse_config.py`: validates and normalizes the YAML config
- `backup.example.yml`: example config to copy into your real config

## Prerequisites

- macOS with Homebrew already installed
- an existing S3 bucket
- an AWS CLI profile configured on the machine that will run the cron job
- an attached external HDD for the Time Machine source when the job runs

## Install

Run the installer from the project root:

```bash
./install.sh
```

The installer:

- checks that Homebrew is available
- installs `awscli` if missing
- installs Homebrew Python if missing
- installs `PyYAML` for the current user if it is missing

The config parser is still a Python script, but it can fall back to macOS system Ruby for YAML parsing if `PyYAML` is unavailable.

The installer does not create AWS credentials for you. Verify access separately:

```bash
aws --profile <profile> sts get-caller-identity
```

## Configuration

Copy the example config and update it for your machine:

```bash
cp backup.example.yml backup.yml
```

`backup.yml` is ignored by git by default.

### Config shape

```yaml
aws:
  profile: personal-backups
  bucket: example-backup-bucket
  region: eu-west-2
  storage_class: STANDARD_IA
  s3:
    max_concurrent_requests: 30
    max_queue_size: 10000
    multipart_threshold: 64MB
    multipart_chunksize: 16MB

runtime:
  host_id: aaron-macbook-pro

notifications:
  sns_topic_arn: arn:aws:sns:eu-west-2:123456789012:aws-sync-alerts
  long_run_hours:
    - 12
    - 48
    - 120
    - 168
  max_hours_between_runs: 192
  max_hours_since_success: 192

path_source_default_excludes:
  - "*/node_modules/*"
  - "*/.cache/*"
  - "*.tmp"

sources:
  - label: documents
    kind: path
    path: /Users/your-user/Documents
    excludes:
      - "*/.Trash/*"

  - label: time-machine-hdd
    kind: timemachine_volume
    path: /Volumes/Time Machine
```

### Config fields

- `aws.profile`: required AWS CLI profile name used for every command
- `aws.bucket`: required S3 bucket name
- `aws.region`: optional AWS region override
- `aws.storage_class`: optional storage class, defaults to `STANDARD_IA`
- `aws.s3.max_concurrent_requests`: optional S3 transfer concurrency override; higher values can improve throughput
- `aws.s3.max_queue_size`: optional S3 transfer queue size; larger values make progress totals known sooner at the cost of memory
- `aws.s3.multipart_threshold`: optional multipart threshold such as `64MB`
- `aws.s3.multipart_chunksize`: optional multipart chunk size such as `16MB`
- `aws.s3.max_bandwidth`: optional throughput cap such as `50MB/s`
- `runtime.host_id`: optional stable machine identifier for S3 prefixes; if omitted, the hostname is sanitized and used automatically
- `notifications.sns_topic_arn`: optional SNS topic ARN for email or other SNS subscriptions
- `notifications.command`: optional absolute path to a custom notifier executable; the script receives event details via arguments and environment variables
- `notifications.long_run_hours`: optional list of long-run alert thresholds in hours; defaults to `12`, `48`, `120`, and `168`
- `notifications.max_hours_between_runs`: optional hourly limit used by `healthcheck.sh` to alert if no run has started recently; defaults to `192`
- `notifications.max_hours_since_success`: optional hourly limit used by `healthcheck.sh` to alert if no successful run has completed recently; defaults to `192`
- `path_source_default_excludes`: exclude patterns applied only to `path` sources
- `sources`: one or more source definitions

Each source definition supports:

- `label`: unique label used in the S3 key layout
- `kind`: `path` or `timemachine_volume`
- `path`: absolute local directory path
- `excludes`: optional source-specific `aws s3 sync --exclude` patterns
- `delete_remote`: optional boolean for future compatibility, but regular `path` sources currently do not allow remote deletion and `timemachine_volume` sources always delete remote objects that are no longer present locally

## S3 Layout

Regular path sources are written to:

```text
s3://<bucket>/<host_id>/sources/<label>/
```

Time Machine sources are written to:

```text
s3://<bucket>/<host_id>/time-machine/<label>/
```

On fully successful runs, the script also updates:

```text
s3://<bucket>/<host_id>/_meta/last-success.json
```

## Architecture Diagram

```mermaid
flowchart LR
    subgraph Mac["macOS Host"]
        CronWeekly["Cron / manual trigger<br/>Sunday 23:00 or on-demand"]
        CronHourly["Hourly cron watchdog"]
        Backup["backup.sh"]
        Health["healthcheck.sh"]
        Parser["scripts/parse_config.py"]
        Config["backup.yml"]
        Sources["Configured absolute path sources"]
        TM["External Time Machine HDD"]
        Logs["Run logs<br/>latest.log"]
        State["Local state files<br/>current-run / last-run / last-success"]
        TempAWS["Temporary AWS config overlay<br/>S3 transfer tuning"]
        Hook["Optional notification command"]
    end

    subgraph AWS["AWS"]
        S3["S3 bucket<br/>host_id/sources/...<br/>host_id/time-machine/..."]
        Marker["S3 success marker<br/>_meta/last-success.json"]
        SNS["SNS topic<br/>email / other subscribers"]
    end

    CronWeekly --> Backup
    CronHourly --> Health
    Config --> Backup
    Config --> Health
    Backup --> Parser
    Health --> Parser
    Backup --> TempAWS
    Sources --> Backup
    TM --> Backup
    Backup --> Logs
    Backup --> State
    Health --> Logs
    Health --> State
    Backup --> S3
    Backup --> Marker
    Backup --> SNS
    Health --> SNS
    Backup --> Hook
    Health --> Hook
```

## Backup Flow

```mermaid
flowchart TD
    A["Start: backup.sh --config ..."] --> B["Acquire lock with lockf"]
    B -->|Lock held by another run| C["Log 'already running'<br/>Exit 3"]
    B -->|Lock acquired| D["Initialize logging and state files"]
    D --> E["Preflight environment<br/>aws, python, config parser"]
    E --> F["Parse and validate YAML config<br/>via parse_config.py"]
    F --> G["Read manifest metadata<br/>AWS profile, bucket, host_id, excludes, notifications"]
    G --> H["Validate AWS profile"]
    H --> I["Apply temporary AWS CLI S3 tuning overlay"]
    I --> J["Start long-run watchdog"]
    J --> K["Iterate sources"]

    K --> L["For each source:<br/>check path exists and is readable"]
    L -->|Missing| M["Mark skipped<br/>partial failure = true"]
    L -->|Unreadable / invalid| N["Mark failed<br/>partial failure = true"]
    L -->|Readable| O["Log directory tree"]
    O --> P["Run aws s3 sync"]
    P -->|Success| Q["Mark source successful"]
    P -->|Failure| R["Mark source failed<br/>partial failure = true"]

    M --> S{"More sources?"}
    N --> S
    Q --> S
    R --> S
    S -->|Yes| L
    S -->|No| T{"Any partial failure?"}

    T -->|No| U["Upload S3 success marker"]
    U --> V["Write final status<br/>success"]
    V --> W["Cleanup state<br/>Exit 0"]

    T -->|Yes| X["Skip success marker"]
    X --> Y["Write final status<br/>partial failure"]
    Y --> Z["Send failure notification if configured"]
    Z --> AA["Cleanup state<br/>Exit 2"]
```

## Usage

Manual run:

```bash
./backup.sh --config /absolute/path/to/backup.yml
```

Dry run:

```bash
./backup.sh --config /absolute/path/to/backup.yml --dry-run
```

The script uses `lockf` to prevent overlapping runs. If a cron run is already in progress and you trigger a manual run, the second invocation exits without starting another sync.

If another run already holds the lock, the second invocation exits cleanly with code `3`.

S3 transfer tuning under `aws.s3` is applied per run through a temporary AWS config overlay. The script does not rewrite your global `~/.aws/config`.

## Logging

Each run writes a timestamped log file automatically. By default, logs are stored in:

```text
~/Library/Logs/aws-sync/
```

The script also updates:

```text
~/Library/Logs/aws-sync/latest.log
```

That symlink points at the most recent run log and is the fastest place to start when you need to debug a failed run.

If you want logs somewhere else, set `AWS_SYNC_LOG_DIR` to an absolute path before invoking the script.

If you need shell-level tracing in addition to the normal structured logs, set `AWS_SYNC_TRACE=1` for that run.

Before each source sync, the script logs a tree view of the directory it is about to back up. By default that tree view is limited to a depth of `3` so large sources, especially a Time Machine volume, do not explode the log size. Override that depth with `AWS_SYNC_TREE_DEPTH=<n>`.

The terminal output also shows high-level progress in the form of source counters and a final status summary with totals for successful, failed, and skipped sources.

The backup runner also writes small state files under `~/Library/Logs/aws-sync/state/` so `healthcheck.sh` can detect long-running jobs, missed weekly starts, and stale successful runs.

If a source lives under a macOS protected location such as `Music`, `Documents`, `Desktop`, `Pictures`, or on an attached external volume, the process running `backup.sh` must have permission to read it. If not, the script now logs a clear source-access error instead of raw `find` output, but the underlying fix is still to grant the runner the required macOS privacy permissions.

## Notifications

The recommended alerting path is an SNS topic with an email subscription. That keeps the project self-contained because the scripts already use the AWS CLI.

`backup.sh` can emit alert notifications for:

- partial or fatal backup failures
- long-running backup jobs at the configured hour thresholds

`healthcheck.sh` is intended to run separately, usually hourly, and can emit alert notifications for:

- a weekly backup not starting within the configured maximum age
- no successful backup completing within the configured maximum age
- a long-running backup that is still active when the hourly check runs

If you prefer a different notification path, set `notifications.command` to an absolute executable path. The scripts call it with four arguments:

```text
<event> <severity> <subject> <message>
```

They also export environment variables such as `AWS_SYNC_EVENT`, `AWS_SYNC_SEVERITY`, `AWS_SYNC_SUBJECT`, `AWS_SYNC_MESSAGE`, `AWS_SYNC_CONFIG_PATH`, `AWS_SYNC_HOST_ID`, `AWS_SYNC_BUCKET`, and `AWS_SYNC_PROFILE`.

## Exit Codes

- `0`: all configured sources synced successfully
- `2`: one or more sources were missing or failed, but the script continued with the rest
- `3`: the run exited without doing work because another backup instance already held the lock
- `1`: fatal configuration or environment problem

## Cron

Install a cron entry for Sunday at 23:00 local machine time:

```cron
0 23 * * 0 PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin /absolute/path/backup.sh --config /absolute/path/backup.yml >> "$HOME/Library/Logs/aws-sync.log" 2>&1
```

The script sets a safe PATH internally as well, but keeping the cron PATH explicit avoids surprises.

Even with cron redirection enabled, every run still writes its own detailed log file under `~/Library/Logs/aws-sync/`.

To detect a missed weekly run or a stale successful backup, add an hourly health check:

```cron
0 * * * * PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin /absolute/path/healthcheck.sh --config /absolute/path/to/backup.yml >> "$HOME/Library/Logs/aws-sync-healthcheck.log" 2>&1
```

The hourly check is what lets the project alert on "the weekly job failed to run" instead of only alerting on failures inside a run that already started.

## Restore Expectations

For regular path sources, restore the required files by copying them back from the matching S3 prefix.

For the Time Machine source, treat the S3 data as an offsite mirror of the attached backup disk's files. Restoring from that copy is a manual file recovery process, not a native Time Machine restore workflow.
