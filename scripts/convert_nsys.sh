#!/usr/bin/env bash
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "Usage: $0 REPORT.nsys-rep [REPORT.qdrep ...]" >&2
  exit 2
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "Error: cargo is required but was not found in PATH. Install Rust/Cargo separately, then retry." >&2
  exit 1
fi

: "${HOME:?Error: HOME is not set}"
output_root=${NSYS_WORKSPACE_ROOT:-$HOME/.nsys-workspace}
cache_root=${XDG_CACHE_HOME:-$HOME/.cache}/nsys-parquet-perfetto-skill
converter_crate=nsys2perfetto-datafusion
minimum_converter_version=0.2.2
cargo_registry_root=${CARGO_HOME:-$HOME/.cargo}/registry/src
export CARGO_TARGET_DIR="$cache_root/target"

validate_perfetto_health() {
  local json_path=$1
  local trace_processor_bin=${PERFETTO_TRACE_PROCESSOR:-}
  local health_output health_count

  if [[ -n "$trace_processor_bin" ]]; then
    if [[ ! -x "$trace_processor_bin" ]]; then
      echo "Error: PERFETTO_TRACE_PROCESSOR is not executable: $trace_processor_bin" >&2
      return 1
    fi
  elif command -v trace_processor_shell >/dev/null 2>&1; then
    trace_processor_bin=$(command -v trace_processor_shell)
  elif command -v trace_processor >/dev/null 2>&1; then
    trace_processor_bin=$(command -v trace_processor)
  else
    echo "Perfetto Trace Health: skipped (set PERFETTO_TRACE_PROCESSOR or install trace_processor_shell)"
    return 0
  fi

  if ! health_output=$("$trace_processor_bin" query "$json_path" \
    "SELECT COUNT(*) AS severe_trace_health_indicators FROM stats WHERE value != 0 AND severity IN ('error', 'data_loss');"); then
    echo "Error: Perfetto Trace Processor could not import $json_path" >&2
    return 1
  fi
  health_count=$(tail -n 1 <<<"$health_output" | tr -d '\r\"')
  if [[ ! "$health_count" =~ ^[0-9]+$ ]]; then
    echo "Error: could not parse Perfetto Trace Health result: $health_count" >&2
    return 1
  fi
  if (( health_count != 0 )); then
    echo "Error: Perfetto reported $health_count severe Trace Health indicator(s):" >&2
    "$trace_processor_bin" query "$json_path" \
      "SELECT name, severity, value FROM stats WHERE value != 0 AND severity IN ('error', 'data_loss') ORDER BY severity, name;" >&2
    return 1
  fi
  echo "Perfetto Trace Health: passed (0 error/data-loss indicators)"
}

converter_spec=$converter_crate
if [[ -n ${NSYS2PERFETTO_VERSION:-} ]]; then
  converter_spec="$converter_crate@$NSYS2PERFETTO_VERSION"
fi
if ! converter_info=$(cargo info "$converter_spec"); then
  echo "Error: failed to query $converter_spec from crates.io." >&2
  exit 1
fi
converter_version=$(awk '/^version: / { print $2; exit }' <<<"$converter_info")
if [[ -z "$converter_version" ]]; then
  echo "Error: crates.io metadata did not report a version for $converter_spec." >&2
  exit 1
fi
if [[ $(printf '%s\n' "$minimum_converter_version" "$converter_version" | sort -V | head -n 1) != "$minimum_converter_version" ]]; then
  if [[ -n ${NSYS2PERFETTO_VERSION:-} ]]; then
    echo "Warning: explicitly selected converter v$converter_version predates the v$minimum_converter_version Trace Health fixes." >&2
  else
    echo "Error: latest converter v$converter_version predates the required v$minimum_converter_version Trace Health fixes." >&2
    exit 1
  fi
fi

project_dir=$(find "$cargo_registry_root" -mindepth 2 -maxdepth 2 -type d \
  -name "$converter_crate-$converter_version" -print -quit 2>/dev/null || true)
if [[ -z "$project_dir" ]]; then
  cargo info "$converter_crate@$converter_version" >/dev/null
  project_dir=$(find "$cargo_registry_root" -mindepth 2 -maxdepth 2 -type d \
    -name "$converter_crate-$converter_version" -print -quit 2>/dev/null || true)
fi
echo "Using $converter_crate v$converter_version from crates.io"
if [[ -z "$project_dir" || ! -f "$project_dir/Cargo.toml" ]]; then
  echo "Error: Cargo cached $converter_crate v$converter_version, but its manifest could not be located." >&2
  exit 1
fi

mkdir -p "$output_root" "$cache_root"

nsys_candidates=()
while IFS= read -r candidate; do
  nsys_candidates+=("$candidate")
done < <(find /opt/nvidia/nsight-systems -type f -path '*/target-linux-x64/nsys' -perm -u+x 2>/dev/null | sort -V)

if [[ ${#nsys_candidates[@]} -gt 0 ]]; then
  nsys_bin=${nsys_candidates[${#nsys_candidates[@]}-1]}
else
  nsys_bin=$(command -v nsys || true)
fi

if [[ -z "$nsys_bin" ]]; then
  echo "No usable nsys CLI was found." >&2
  exit 1
fi
"$nsys_bin" --version

for input in "$@"; do
  if [[ ! -f "$input" ]]; then
    echo "Report does not exist: $input" >&2
    exit 1
  fi

  absolute_input=$(realpath "$input")
  filename=${absolute_input##*/}
  case "$filename" in
    *.nsys-rep) report_name=${filename%.nsys-rep} ;;
    *.qdrep) report_name=${filename%.qdrep} ;;
    *)
      echo "Unsupported report extension: $absolute_input" >&2
      exit 1
      ;;
  esac

  report_dir="$output_root/$report_name"
  parquet_dir="$report_dir/parquet"
  json_path="$report_dir/$report_name.perfetto.json.gz"
  event_parquet="$report_dir/$report_name.perfetto.parquet"
  dependency_parquet="$report_dir/$report_name.kernel_dependencies.parquet"
  mkdir -p "$report_dir"

  echo "Exporting Nsight Parquet: $absolute_input -> $parquet_dir"
  "$nsys_bin" export \
    --type=parquetdir \
    --ts-normalize=true \
    --force-overwrite=true \
    --quiet=true \
    --output="$parquet_dir" \
    "$absolute_input"

  echo "Converting with cargo run + Rust/DataFusion $converter_version: $report_name"
  cargo run --locked --release --manifest-path "$project_dir/Cargo.toml" -- \
    --parquet-dir "$parquet_dir" \
    --report "$report_name" \
    --output-json "$json_path" \
    --output-parquet "$event_parquet" \
    --output-dependencies "$dependency_parquet"

  gzip -t "$json_path"
  if command -v jq >/dev/null 2>&1; then
    gzip -cd "$json_path" | jq -e 'type == "array" and length > 0' >/dev/null
  fi
  validate_perfetto_health "$json_path"

  echo "Perfetto JSON: $json_path"
  echo "Event Parquet: $event_parquet"
  echo "Dependency Parquet: $dependency_parquet"
  du -h "$json_path" "$event_parquet" "$dependency_parquet"
done
