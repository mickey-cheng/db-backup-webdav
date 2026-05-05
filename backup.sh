#!/usr/bin/env bash
set -Eeuo pipefail

log() {
  local level="$1"
  shift
  local line
  line="[$(date '+%Y-%m-%d %H:%M:%S')] [$level] $*"
  echo "${line}"
  if [[ "${LOG_TO_FILE:-false}" == "true" ]]; then
    rotate_log_if_needed
    echo "${line}" >> "${LOG_FILE_PATH}"
  fi
}

required_envs=(
  DB_HOST
  DB_PORT
  DB_USER
  DB_PASSWORD
  BACKUP_SCHEDULE
  RETENTION_DAYS
)

for key in "${required_envs[@]}"; do
  if [[ -z "${!key:-}" ]]; then
    log ERROR "Missing required env: $key"
    exit 1
  fi
done

BACKUP_DIR="${BACKUP_DIR:-/backups}"
TZ="${TZ:-Asia/Shanghai}"
UPLOAD_WEBDAV="${UPLOAD_WEBDAV:-true}"
WEBDAV_PATH="${WEBDAV_PATH:-/}"
WEBDAV_ALLOW_INSECURE="${WEBDAV_ALLOW_INSECURE:-false}"

DB_MODE="${DB_MODE:-single}" # single | list | all
DB_NAME="${DB_NAME:-}"
DB_NAMES="${DB_NAMES:-}"     # comma-separated when DB_MODE=list

DUMP_TIMEOUT_SECONDS="${DUMP_TIMEOUT_SECONDS:-0}"
CURL_CONNECT_TIMEOUT_SECONDS="${CURL_CONNECT_TIMEOUT_SECONDS:-15}"
CURL_MAX_TIME_SECONDS="${CURL_MAX_TIME_SECONDS:-0}"
CURL_RETRY_COUNT="${CURL_RETRY_COUNT:-3}"
CURL_RETRY_DELAY_SECONDS="${CURL_RETRY_DELAY_SECONDS:-3}"
REMOTE_RETENTION_DAYS="${REMOTE_RETENTION_DAYS:-0}"
STARTUP_SELF_CHECK="${STARTUP_SELF_CHECK:-true}"

LOG_TO_FILE="${LOG_TO_FILE:-false}"
LOG_FILE_PATH="${LOG_FILE_PATH:-/backups/backup.log}"
LOG_MAX_SIZE_MB="${LOG_MAX_SIZE_MB:-10}"
LOG_MAX_FILES="${LOG_MAX_FILES:-5}"

mkdir -p "$BACKUP_DIR"
export TZ

validate_cron() {
  local c="$1"
  if [[ ! "$c" =~ ^([^[:space:]]+[[:space:]]+){4}[^[:space:]]+$ ]]; then
    log ERROR "Invalid BACKUP_SCHEDULE: $c"
    log ERROR "Example: 0 3 * * *"
    return 1
  fi
}

validate_numeric_envs() {
  if [[ ! "${RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
    log ERROR "RETENTION_DAYS must be a non-negative integer, got: ${RETENTION_DAYS}"
    return 1
  fi
  if [[ ! "${DUMP_TIMEOUT_SECONDS}" =~ ^[0-9]+$ ]]; then
    log ERROR "DUMP_TIMEOUT_SECONDS must be a non-negative integer, got: ${DUMP_TIMEOUT_SECONDS}"
    return 1
  fi
  if [[ ! "${CURL_CONNECT_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]]; then
    log ERROR "CURL_CONNECT_TIMEOUT_SECONDS must be a positive integer, got: ${CURL_CONNECT_TIMEOUT_SECONDS}"
    return 1
  fi
  if [[ ! "${CURL_RETRY_COUNT}" =~ ^[0-9]+$ ]]; then
    log ERROR "CURL_RETRY_COUNT must be a non-negative integer, got: ${CURL_RETRY_COUNT}"
    return 1
  fi
  if [[ ! "${CURL_RETRY_DELAY_SECONDS}" =~ ^[1-9][0-9]*$ ]]; then
    log ERROR "CURL_RETRY_DELAY_SECONDS must be a positive integer, got: ${CURL_RETRY_DELAY_SECONDS}"
    return 1
  fi
  if [[ ! "${CURL_MAX_TIME_SECONDS}" =~ ^[0-9]+$ ]]; then
    log ERROR "CURL_MAX_TIME_SECONDS must be a non-negative integer, got: ${CURL_MAX_TIME_SECONDS}"
    return 1
  fi
  if [[ ! "${REMOTE_RETENTION_DAYS}" =~ ^[0-9]+$ ]]; then
    log ERROR "REMOTE_RETENTION_DAYS must be a non-negative integer, got: ${REMOTE_RETENTION_DAYS}"
    return 1
  fi
  if [[ ! "${LOG_MAX_SIZE_MB}" =~ ^[1-9][0-9]*$ ]]; then
    log ERROR "LOG_MAX_SIZE_MB must be a positive integer, got: ${LOG_MAX_SIZE_MB}"
    return 1
  fi
  if [[ ! "${LOG_MAX_FILES}" =~ ^[1-9][0-9]*$ ]]; then
    log ERROR "LOG_MAX_FILES must be a positive integer, got: ${LOG_MAX_FILES}"
    return 1
  fi
}

rotate_log_if_needed() {
  local max_bytes current_size i
  if [[ "${LOG_TO_FILE:-false}" != "true" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "${LOG_FILE_PATH}")"
  [[ -f "${LOG_FILE_PATH}" ]] || touch "${LOG_FILE_PATH}"

  max_bytes=$((LOG_MAX_SIZE_MB * 1024 * 1024))
  current_size="$(wc -c < "${LOG_FILE_PATH}" 2>/dev/null || echo 0)"
  if [[ "${current_size}" -lt "${max_bytes}" ]]; then
    return 0
  fi

  i="${LOG_MAX_FILES}"
  while [[ "${i}" -gt 1 ]]; do
    if [[ -f "${LOG_FILE_PATH}.$((i - 1))" ]]; then
      mv -f "${LOG_FILE_PATH}.$((i - 1))" "${LOG_FILE_PATH}.${i}"
    fi
    i=$((i - 1))
  done
  mv -f "${LOG_FILE_PATH}" "${LOG_FILE_PATH}.1"
  : > "${LOG_FILE_PATH}"
}

startup_self_check() {
  local remote_base remote_dir_url
  local -a insecure_opt
  if [[ "${STARTUP_SELF_CHECK}" != "true" ]]; then
    log INFO "Startup self-check skipped (STARTUP_SELF_CHECK=${STARTUP_SELF_CHECK})"
    return 0
  fi

  log INFO "Startup self-check started"
  if [[ ! -w "${BACKUP_DIR}" ]]; then
    log ERROR "Startup self-check failed: BACKUP_DIR not writable (${BACKUP_DIR})"
    return 1
  fi

  if ! mysql -h "${DB_HOST}" -P "${DB_PORT}" -u "${DB_USER}" -p"${DB_PASSWORD}" -e "SELECT 1;" >/dev/null 2>&1; then
    log ERROR "Startup self-check failed: cannot connect to database"
    return 1
  fi
  log INFO "Startup self-check passed: database connection"

  if [[ "${UPLOAD_WEBDAV}" == "true" ]]; then
    if [[ -z "${WEBDAV_URL:-}" || -z "${WEBDAV_USERNAME:-}" || -z "${WEBDAV_PASSWORD:-}" ]]; then
      log ERROR "Startup self-check failed: WebDAV config incomplete"
      return 1
    fi
    remote_base="${WEBDAV_URL%/}"
    remote_dir_url="${remote_base}${WEBDAV_PATH%/}/"
    insecure_opt=()
    if [[ "${WEBDAV_ALLOW_INSECURE}" == "true" ]]; then
      insecure_opt+=(-k)
    fi
    if ! curl -fsS -X PROPFIND -H "Depth: 0" -u "${WEBDAV_USERNAME}:${WEBDAV_PASSWORD}" \
      "${insecure_opt[@]}" \
      "${remote_dir_url}" >/dev/null 2>&1; then
      log ERROR "Startup self-check failed: cannot access WebDAV path (${remote_dir_url})"
      return 1
    fi
    log INFO "Startup self-check passed: WebDAV access"
  fi

  log INFO "Startup self-check completed"
}

build_target_databases() {
  case "${DB_MODE}" in
    single)
      if [[ -z "${DB_NAME}" ]]; then
        log ERROR "DB_NAME is required when DB_MODE=single"
        return 1
      fi
      echo "${DB_NAME}"
      ;;
    list)
      if [[ -z "${DB_NAMES}" ]]; then
        log ERROR "DB_NAMES is required when DB_MODE=list"
        return 1
      fi
      echo "${DB_NAMES}" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | sed '/^$/d'
      ;;
    all)
      echo "__ALL_DATABASES__"
      ;;
    *)
      log ERROR "Invalid DB_MODE: ${DB_MODE}. Allowed: single | list | all"
      return 1
      ;;
  esac
}

dump_one_target() {
  local target="$1"
  local ts file_prefix file_path latest_link
  local -a dump_cmd

  ts="$(date '+%Y%m%d_%H%M%S')"
  file_prefix="${target}"
  if [[ "${target}" == "__ALL_DATABASES__" ]]; then
    file_prefix="all_databases"
  fi

  file_path="${BACKUP_DIR}/${file_prefix}_${ts}.sql.gz"
  latest_link="${BACKUP_DIR}/latest_${file_prefix}.sql.gz"

  dump_cmd=(
    mysqldump
    "--host=${DB_HOST}"
    "--port=${DB_PORT}"
    "--user=${DB_USER}"
    "--password=${DB_PASSWORD}"
    --single-transaction
    --quick
    --routines
    --events
    --triggers
  )

  if [[ "${target}" == "__ALL_DATABASES__" ]]; then
    dump_cmd+=(--all-databases)
    log INFO "Backup started for all databases"
  else
    dump_cmd+=("${target}")
    log INFO "Backup started for database: ${target}"
  fi

  if [[ "${DUMP_TIMEOUT_SECONDS}" =~ ^[1-9][0-9]*$ ]]; then
    log INFO "Backup timeout enabled: ${DUMP_TIMEOUT_SECONDS}s"
    if ! timeout "${DUMP_TIMEOUT_SECONDS}" "${dump_cmd[@]}" | gzip > "${file_path}"; then
      log ERROR "Backup failed: mysqldump timeout or execution error (${target})"
      rm -f "${file_path}" || true
      return 1
    fi
  else
    if ! "${dump_cmd[@]}" | gzip > "${file_path}"; then
      log ERROR "Backup failed: mysqldump execution error (${target})"
      rm -f "${file_path}" || true
      return 1
    fi
  fi

  if [[ ! -s "${file_path}" ]]; then
    log ERROR "Backup failed: output file is empty (${file_path})"
    rm -f "${file_path}" || true
    return 1
  fi

  if ! gzip -t "${file_path}"; then
    log ERROR "Backup failed: gzip integrity check failed (${file_path})"
    rm -f "${file_path}" || true
    return 1
  fi

  ln -sfn "${file_path}" "${latest_link}" || true
  log INFO "Backup completed: ${file_path}"

  if [[ "${UPLOAD_WEBDAV}" == "true" ]]; then
    upload_webdav "${file_path}" || return 1
  else
    log INFO "Skipped WebDAV upload (UPLOAD_WEBDAV=${UPLOAD_WEBDAV})"
  fi
}

upload_webdav() {
  local file_path filename remote_base remote_url
  local -a curl_cmd
  file_path="$1"
  filename="$(basename "${file_path}")"

  if [[ -z "${WEBDAV_URL:-}" || -z "${WEBDAV_USERNAME:-}" || -z "${WEBDAV_PASSWORD:-}" ]]; then
    log ERROR "WebDAV upload failed: WEBDAV_URL / WEBDAV_USERNAME / WEBDAV_PASSWORD not fully set"
    return 1
  fi

  remote_base="${WEBDAV_URL%/}"
  remote_url="${remote_base}${WEBDAV_PATH%/}/${filename}"

  curl_cmd=(
    curl
    -fsS
    "--connect-timeout" "${CURL_CONNECT_TIMEOUT_SECONDS}"
    "--retry" "${CURL_RETRY_COUNT}"
    "--retry-delay" "${CURL_RETRY_DELAY_SECONDS}"
    -u "${WEBDAV_USERNAME}:${WEBDAV_PASSWORD}"
    -T "${file_path}"
  )

  if [[ "${WEBDAV_ALLOW_INSECURE}" == "true" ]]; then
    curl_cmd+=(-k)
    log INFO "WebDAV insecure TLS mode enabled (self-signed cert allowed)"
  fi
  if [[ "${CURL_MAX_TIME_SECONDS}" =~ ^[1-9][0-9]*$ ]]; then
    curl_cmd+=("--max-time" "${CURL_MAX_TIME_SECONDS}")
  fi

  log INFO "WebDAV upload started: ${remote_url}"
  if ! "${curl_cmd[@]}" "${remote_url}"; then
    log ERROR "WebDAV upload failed: ${remote_url}"
    return 1
  fi
  log INFO "WebDAV upload completed: ${remote_url}"
}

cleanup_remote_backups() {
  local remote_base remote_dir_url threshold_ts propfind_xml
  local -a insecure_opt
  local old_count=0

  if [[ "${UPLOAD_WEBDAV}" != "true" ]]; then
    return 0
  fi
  if [[ "${REMOTE_RETENTION_DAYS}" -eq 0 ]]; then
    log INFO "Remote cleanup skipped (REMOTE_RETENTION_DAYS=0)"
    return 0
  fi
  if [[ -z "${WEBDAV_URL:-}" || -z "${WEBDAV_USERNAME:-}" || -z "${WEBDAV_PASSWORD:-}" ]]; then
    log ERROR "Remote cleanup skipped: WEBDAV config is incomplete"
    return 1
  fi

  remote_base="${WEBDAV_URL%/}"
  remote_dir_url="${remote_base}${WEBDAV_PATH%/}/"
  threshold_ts="$(date -d "-${REMOTE_RETENTION_DAYS} days" '+%Y%m%d_%H%M%S')"
  insecure_opt=()
  if [[ "${WEBDAV_ALLOW_INSECURE}" == "true" ]]; then
    insecure_opt+=(-k)
  fi

  log INFO "Remote cleanup started for files older than ${REMOTE_RETENTION_DAYS} days"

  propfind_xml="$(curl -fsS -X PROPFIND \
    -H "Depth: 1" \
    -u "${WEBDAV_USERNAME}:${WEBDAV_PASSWORD}" \
    "${insecure_opt[@]}" \
    "${remote_dir_url}" 2>/dev/null || true)"

  if [[ -z "${propfind_xml}" ]]; then
    log ERROR "Remote cleanup failed: cannot list WebDAV directory ${remote_dir_url}"
    return 1
  fi

  while IFS= read -r href; do
    local fname file_ts delete_url
    fname="$(basename "${href}")"
    if [[ ! "${fname}" =~ \.sql\.gz$ ]]; then
      continue
    fi
    file_ts="$(echo "${fname}" | sed -n 's/.*_\([0-9]\{8\}_[0-9]\{6\}\)\.sql\.gz$/\1/p')"
    if [[ -z "${file_ts}" ]]; then
      continue
    fi
    if [[ "${file_ts}" < "${threshold_ts}" ]]; then
      delete_url="${remote_dir_url}${fname}"
      if curl -fsS -X DELETE \
        -u "${WEBDAV_USERNAME}:${WEBDAV_PASSWORD}" \
        "${insecure_opt[@]}" \
        "${delete_url}" >/dev/null; then
        old_count=$((old_count + 1))
        log INFO "Remote deleted: ${fname}"
      else
        log ERROR "Remote delete failed: ${delete_url}"
      fi
    fi
  done < <(echo "${propfind_xml}" | grep -oE '<[^>]*href>[^<]+' | sed -E 's/^<[^>]*href>//')

  log INFO "Remote cleanup completed, deleted=${old_count}"
}

cleanup_old_backups() {
  log INFO "Cleanup started for backups older than ${RETENTION_DAYS} days"
  find "${BACKUP_DIR}" -type f -name '*.sql.gz' -mtime +"${RETENTION_DAYS}" -print -delete || true
  log INFO "Cleanup completed"
}

do_backup() {
  local targets ok_count fail_count
  validate_numeric_envs || return 1

  targets="$(build_target_databases)" || return 1
  ok_count=0
  fail_count=0

  while IFS= read -r db; do
    [[ -z "${db}" ]] && continue
    if dump_one_target "${db}"; then
      ok_count=$((ok_count + 1))
    else
      fail_count=$((fail_count + 1))
    fi
  done <<< "${targets}"

  cleanup_old_backups
  cleanup_remote_backups || true
  log INFO "Backup summary: success=${ok_count}, failed=${fail_count}"
  if [[ "${fail_count}" -gt 0 ]]; then
    return 1
  fi
}

run_loop() {
  validate_cron "${BACKUP_SCHEDULE}" || exit 1
  validate_numeric_envs || exit 1
  startup_self_check || exit 1

  local cron_file="/tmp/backup.cron"
  cat > "${cron_file}" <<EOF
SHELL=/bin/bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
TZ=${TZ}
${BACKUP_SCHEDULE} bash /app/backup.sh run >> /proc/1/fd/1 2>> /proc/1/fd/2
EOF

  crontab "${cron_file}"
  log INFO "Cron installed: ${BACKUP_SCHEDULE}"
  log INFO "Service started, waiting for schedule..."
  exec crond -f -l 8
}

case "${1:-}" in
  run)
    do_backup
    ;;
  *)
    run_loop
    ;;
esac
