#!/usr/bin/env python3

import argparse
import json
import re
import socket
import subprocess
import sys
from pathlib import Path

try:
    import yaml
except ModuleNotFoundError:
    yaml = None


ALLOWED_SOURCE_KINDS = {"path", "timemachine_volume"}


def fail(message: str) -> None:
    print(f"Config error: {message}", file=sys.stderr)
    raise SystemExit(1)


def require_mapping(value, label: str):
    if not isinstance(value, dict):
        fail(f"{label} must be a mapping.")
    return value


def require_string(value, label: str) -> str:
    if not isinstance(value, str) or not value.strip():
        fail(f"{label} must be a non-empty string.")
    if "\t" in value or "\n" in value or "\r" in value:
        fail(f"{label} must not contain tabs or newlines.")
    return value


def require_absolute_path(value, label: str) -> str:
    value = require_string(value, label)
    if not Path(value).is_absolute():
        fail(f"{label} must be an absolute path.")
    return value


def require_bool(value, label: str) -> bool:
    if not isinstance(value, bool):
        fail(f"{label} must be a boolean.")
    return value


def require_scalar_string(value, label: str) -> str:
    if isinstance(value, bool) or value is None:
        fail(f"{label} must be a string or integer.")

    if isinstance(value, int):
        return str(value)

    if isinstance(value, str) and value.strip():
        if "\t" in value or "\n" in value or "\r" in value:
            fail(f"{label} must not contain tabs or newlines.")
        return value

    fail(f"{label} must be a non-empty string or integer.")


def require_positive_int_string(value, label: str) -> str:
    if isinstance(value, bool):
        fail(f"{label} must be a positive integer.")

    if isinstance(value, int):
        if value <= 0:
            fail(f"{label} must be greater than zero.")
        return str(value)

    if isinstance(value, str) and value.strip().isdigit():
        if int(value.strip()) <= 0:
            fail(f"{label} must be greater than zero.")
        return value.strip()

    fail(f"{label} must be a positive integer.")


def require_positive_int_list(value, label: str):
    if value is None:
        return []
    if not isinstance(value, list) or not value:
        fail(f"{label} must be a non-empty list of positive integers.")

    result = []
    for index, item in enumerate(value):
        result.append(
            require_positive_int_string(
                item,
                f"{label}[{index}]",
            )
        )
    return result


def require_string_list(value, label: str):
    if value is None:
        return []
    if not isinstance(value, list):
        fail(f"{label} must be a list of strings.")

    result = []
    for index, item in enumerate(value):
        result.append(require_string(item, f"{label}[{index}]"))
    return result


def sanitize_host_id(raw_value: str) -> str:
    normalized = raw_value.strip().lower()
    normalized = re.sub(r"[^a-z0-9._-]+", "-", normalized)
    normalized = re.sub(r"-{2,}", "-", normalized).strip("-")
    if not normalized:
        fail("runtime.host_id resolved to an empty value after sanitization.")
    return normalized


def emit_line(*parts: str) -> None:
    print("\t".join(parts))


def load_yaml_payload(config_path: Path):
    if yaml is not None:
        try:
            with config_path.open("r", encoding="utf-8") as handle:
                return yaml.safe_load(handle)
        except OSError as exc:
            fail(f"unable to read config file: {exc}")
        except yaml.YAMLError as exc:
            fail(f"invalid YAML: {exc}")

    ruby_bin = "/usr/bin/ruby"
    if not Path(ruby_bin).is_file():
        fail(
            "unable to parse YAML: PyYAML is not installed and /usr/bin/ruby "
            "is unavailable for fallback parsing."
        )

    ruby_program = (
        "require 'yaml'; "
        "require 'json'; "
        "payload = YAML.safe_load("
        "File.read(ARGV[0]), permitted_classes: [], permitted_symbols: [], aliases: false"
        "); "
        "puts JSON.generate(payload)"
    )

    try:
        result = subprocess.run(
            [ruby_bin, "-e", ruby_program, str(config_path)],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        fail(f"unable to invoke Ruby YAML fallback: {exc}")

    if result.returncode != 0:
        stderr = result.stderr.strip() or "unknown Ruby parser failure"
        fail(
            "unable to parse YAML: PyYAML is not installed and the Ruby fallback "
            f"failed: {stderr}"
        )

    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        fail(f"Ruby YAML fallback returned invalid JSON: {exc}")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Validate and normalize backup config.")
    parser.add_argument("--config", required=True, help="Absolute path to the YAML config file.")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    config_path = Path(args.config)

    if not config_path.is_absolute():
        fail("--config must be an absolute path.")

    if not config_path.is_file():
        fail(f"Config file does not exist: {config_path}")

    payload = load_yaml_payload(config_path)

    if payload is None:
        fail("config file is empty.")

    config = require_mapping(payload, "root")
    aws = require_mapping(config.get("aws"), "aws")
    runtime = require_mapping(config.get("runtime", {}), "runtime")
    notifications = require_mapping(config.get("notifications", {}), "notifications")
    sources = config.get("sources")

    if not isinstance(sources, list) or not sources:
        fail("sources must be a non-empty list.")

    aws_profile = require_string(aws.get("profile"), "aws.profile")
    aws_bucket = require_string(aws.get("bucket"), "aws.bucket")
    aws_region = ""
    aws_storage_class = "STANDARD_IA"
    aws_s3 = require_mapping(aws.get("s3", {}), "aws.s3")
    aws_s3_max_concurrent_requests = ""
    aws_s3_max_queue_size = ""
    aws_s3_multipart_threshold = ""
    aws_s3_multipart_chunksize = ""
    aws_s3_max_bandwidth = ""
    notifications_sns_topic_arn = ""
    notifications_command = ""
    notifications_long_run_hours_csv = "12,48,120,168"
    notifications_max_hours_between_runs = "192"
    notifications_max_hours_since_success = "192"

    if aws.get("region") is not None:
        aws_region = require_string(aws.get("region"), "aws.region")

    if aws.get("storage_class") is not None:
        aws_storage_class = require_string(aws.get("storage_class"), "aws.storage_class")

    if aws_s3.get("max_concurrent_requests") is not None:
        aws_s3_max_concurrent_requests = require_positive_int_string(
            aws_s3.get("max_concurrent_requests"),
            "aws.s3.max_concurrent_requests",
        )

    if aws_s3.get("max_queue_size") is not None:
        aws_s3_max_queue_size = require_positive_int_string(
            aws_s3.get("max_queue_size"),
            "aws.s3.max_queue_size",
        )

    if aws_s3.get("multipart_threshold") is not None:
        aws_s3_multipart_threshold = require_scalar_string(
            aws_s3.get("multipart_threshold"),
            "aws.s3.multipart_threshold",
        )

    if aws_s3.get("multipart_chunksize") is not None:
        aws_s3_multipart_chunksize = require_scalar_string(
            aws_s3.get("multipart_chunksize"),
            "aws.s3.multipart_chunksize",
        )

    if aws_s3.get("max_bandwidth") is not None:
        aws_s3_max_bandwidth = require_scalar_string(
            aws_s3.get("max_bandwidth"),
            "aws.s3.max_bandwidth",
        )

    if notifications.get("sns_topic_arn") is not None:
        notifications_sns_topic_arn = require_string(
            notifications.get("sns_topic_arn"),
            "notifications.sns_topic_arn",
        )

    if notifications.get("command") is not None:
        notifications_command = require_absolute_path(
            notifications.get("command"),
            "notifications.command",
        )

    if notifications.get("long_run_hours") is not None:
        notifications_long_run_hours_csv = ",".join(
            require_positive_int_list(
                notifications.get("long_run_hours"),
                "notifications.long_run_hours",
            )
        )

    if notifications.get("max_hours_between_runs") is not None:
        notifications_max_hours_between_runs = require_positive_int_string(
            notifications.get("max_hours_between_runs"),
            "notifications.max_hours_between_runs",
        )

    if notifications.get("max_hours_since_success") is not None:
        notifications_max_hours_since_success = require_positive_int_string(
            notifications.get("max_hours_since_success"),
            "notifications.max_hours_since_success",
        )

    host_id_value = runtime.get("host_id") or socket.gethostname()
    host_id = sanitize_host_id(require_string(host_id_value, "runtime.host_id"))

    default_excludes = require_string_list(
        config.get("path_source_default_excludes"),
        "path_source_default_excludes",
    )

    emit_line("META", "aws_profile", aws_profile)
    emit_line("META", "aws_bucket", aws_bucket)
    emit_line("META", "aws_region", aws_region)
    emit_line("META", "aws_storage_class", aws_storage_class)
    emit_line("META", "aws_s3_max_concurrent_requests", aws_s3_max_concurrent_requests)
    emit_line("META", "aws_s3_max_queue_size", aws_s3_max_queue_size)
    emit_line("META", "aws_s3_multipart_threshold", aws_s3_multipart_threshold)
    emit_line("META", "aws_s3_multipart_chunksize", aws_s3_multipart_chunksize)
    emit_line("META", "aws_s3_max_bandwidth", aws_s3_max_bandwidth)
    emit_line("META", "notifications_sns_topic_arn", notifications_sns_topic_arn)
    emit_line("META", "notifications_command", notifications_command)
    emit_line("META", "notifications_long_run_hours_csv", notifications_long_run_hours_csv)
    emit_line("META", "notifications_max_hours_between_runs", notifications_max_hours_between_runs)
    emit_line("META", "notifications_max_hours_since_success", notifications_max_hours_since_success)
    emit_line("META", "host_id", host_id)

    for pattern in default_excludes:
        emit_line("DEFAULT_EXCLUDE", pattern)

    seen_labels = set()

    for index, source in enumerate(sources):
        source_mapping = require_mapping(source, f"sources[{index}]")
        label = require_string(source_mapping.get("label"), f"sources[{index}].label")
        kind = require_string(source_mapping.get("kind"), f"sources[{index}].kind")
        path = require_absolute_path(source_mapping.get("path"), f"sources[{index}].path")
        excludes = require_string_list(source_mapping.get("excludes"), f"sources[{index}].excludes")

        if label in seen_labels:
            fail(f"duplicate source label: {label}")
        seen_labels.add(label)

        if kind not in ALLOWED_SOURCE_KINDS:
            fail(
                f"sources[{index}].kind must be one of: "
                f"{', '.join(sorted(ALLOWED_SOURCE_KINDS))}."
            )

        delete_remote_value = source_mapping.get("delete_remote")
        if delete_remote_value is not None:
            delete_remote = require_bool(delete_remote_value, f"sources[{index}].delete_remote")
        else:
            delete_remote = False

        if kind == "path" and delete_remote:
            fail(f"sources[{index}].delete_remote cannot be true for path sources.")

        effective_delete_remote = "true" if kind == "timemachine_volume" else "false"
        emit_line("SOURCE", label, kind, path, effective_delete_remote)

        for pattern in excludes:
            emit_line("SOURCE_EXCLUDE", label, pattern)


if __name__ == "__main__":
    main()
