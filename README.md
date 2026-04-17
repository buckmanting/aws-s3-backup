# AWS Sync Backup

`aws-sync` is a small macOS backup project for pushing local directories and an attached Time Machine HDD to Amazon S3 with the AWS CLI.

The regular configured sources are incremental `aws s3 sync` backups: only changed or newly added files are uploaded. The Time Machine source is treated differently: the script mirrors the attached backup volume into one stable S3 prefix and enables remote deletion so the S3 copy reflects the current state of the disk.

The Time Machine upload is an offsite file mirror only. It is not a native Time Machine destination and should not be treated as a drop-in Time Machine restore target.

## Files

- `backup.sh`: main backup runner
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

If a source lives under a macOS protected location such as `Music`, `Documents`, `Desktop`, `Pictures`, or on an attached external volume, the process running `backup.sh` must have permission to read it. If not, the script now logs a clear source-access error instead of raw `find` output, but the underlying fix is still to grant the runner the required macOS privacy permissions.

## Exit Codes

- `0`: all configured sources synced successfully
- `2`: one or more sources were missing or failed, but the script continued with the rest
- `1`: fatal configuration or environment problem

## Cron

Install a cron entry for Sunday at 23:00 local machine time:

```cron
0 23 * * 0 PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin /absolute/path/backup.sh --config /absolute/path/backup.yml >> "$HOME/Library/Logs/aws-sync.log" 2>&1
```

The script sets a safe PATH internally as well, but keeping the cron PATH explicit avoids surprises.

Even with cron redirection enabled, every run still writes its own detailed log file under `~/Library/Logs/aws-sync/`.

## Restore Expectations

For regular path sources, restore the required files by copying them back from the matching S3 prefix.

For the Time Machine source, treat the S3 data as an offsite mirror of the attached backup disk's files. Restoring from that copy is a manual file recovery process, not a native Time Machine restore workflow.
