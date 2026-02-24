#!/usr/bin/env bash

# ============================================================
# fetch_clips_json.sh
# ============================================================
# Given a raw satsang MP4, ensure the associated clips JSON exists.
#
# Behaviour:
# - Auto-loads ".env" from the script directory if present (exporting vars).
# - Derive STAMP by delegating to ./file-created-stamp.sh
#   (prefers filename "YYYY-MM-DD HHH", else creation time).
# - If a clips JSON already exists in the same directory for that stamp,
#   exit success early. (We treat any "<STAMP> [CLIPS]"*.json as existing.)
# - Otherwise, fetch clips JSON from n8n via cURL using:
#     header: X-API-Key: $CURL_CLIPS_API_KEY
# - If HTTP non-200: print body, exit non-zero.
# - If HTTP 200 and JSON {success:false}: print error, exit non-zero.
# - If HTTP 200 and JSON {success:true}:
#     - The returned "filename" may optionally begin with "~" (WIP).
#       If so, strip the leading "~" for all local handling.
#     - Confirm the stamp embedded in the (possibly stripped) filename matches
#       the derived stamp for the raw recording.
#     - If it matches, create the JSON file locally using the exact "filename"
#       returned by the response (with any leading "~" stripped), in the same
#       directory as the raw recording.
#
# Output formatting:
# - Writes ONLY the response ".data" field to disk (not wrapper fields),
#   pretty-printed with stable key ordering:
#     jq -S '.data'
#
# Options:
#   --strict-filename-only   Pass through to helper: stamp must come from filename.
#   --creation-only          Pass through to helper: stamp must come from creation time.
#   --debug                  Use n8n "webhook-test" endpoint (staging/testing).
#   -v, --verbose            Verbose logging to stderr.
#   -h, --help               Show help.
#
# Env:
#   CURL_CLIPS_API_KEY   (required) API key for X-API-Key header
#   N8N_CLIPS_URL        (optional) override base URL (prod)
#                        default: https://n8n.premrohan.net/webhook/recordings/clips/
#   N8N_CLIPS_URL_DEBUG  (optional) override debug base URL
#                        default: https://n8n.premrohan.net/webhook-test/recordings/clips/
# ============================================================

# ----------------------------
# Top-level globals (minimal)
# ----------------------------
VERBOSE=0
USE_DEBUG=0
TMP_BODY=""
TMP_OUT=""
RESP_FILENAME=""

# ----------------------------
# Logging helpers
# ----------------------------
ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*" >&2; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*" >&2; }
die() {
  printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2
  exit 1
}
vlog() { [ "$VERBOSE" = "1" ] && log "INFO: $*" || true; }

cleanup() {
  [ -n "${TMP_BODY:-}" ] && [ -f "$TMP_BODY" ] && rm -f -- "$TMP_BODY" || true
  [ -n "${TMP_OUT:-}" ] && [ -f "$TMP_OUT" ] && rm -f -- "$TMP_OUT" || true
}

usage() {
  cat >&2 <<'EOF'
Usage:
  fetch_clips_json.sh [OPTIONS] <raw_satsang.mp4>

Options:
  --strict-filename-only   Stamp must come from filename (passes to helper).
  --creation-only          Stamp must come from creation time (passes to helper).
  --debug                  Use n8n "webhook-test" endpoint (staging/testing).
  -v, --verbose            Verbose logging to stderr.
  -h, --help               Show help.
EOF
  exit 2
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

ensure_trailing_newline() {
  local f="$1"
  [ -f "$f" ] || return 0
  [ -s "$f" ] || return 0

  if [ "$(tail -c 1 -- "$f" 2>/dev/null || true)" != "$(printf '\n')" ]; then
    printf '\n' >> "$f"
  fi
}

script_dir() {
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 || exit 1
  pwd
}

script_path() {
  local dir
  dir="$(script_dir)"
  printf '%s/%s\n' "$dir" "$(basename -- "${BASH_SOURCE[0]}")"
}

load_env_if_present() {
  local env_file
  env_file="$(script_dir)/.env"

  if [ -f "$env_file" ]; then
    vlog "Loading env file: $env_file"
    set -a
    # shellcheck disable=SC1090
    . "$env_file"
    set +a
  else
    vlog "No .env file found at: $env_file (skipping auto-load)"
  fi
}

validate_stamp() {
  local s="$1"
  [[ "$s" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ H[0-9]{2}$ ]]
}

urlencode_stamp() {
  local s="$1"
  printf '%s\n' "${s// /%20}"
}

strip_leading_tilde() {
  local s="$1"
  case "$s" in
  "~"*) printf '%s\n' "${s#\~}" ;;
  *) printf '%s\n' "$s" ;;
  esac
}

# ------------------------------------------------------------
# curl_fetch_json_or_die
# ------------------------------------------------------------
# Fetch JSON from URL into TMP_BODY; validates:
# - HTTP 200
# - Valid JSON
# - .success == true
# - .data exists and is an object
# On failure, prints appropriate error message and exits non-zero.
# On success, sets global RESP_FILENAME (from .filename).
# ------------------------------------------------------------
curl_fetch_json_or_die() {
  local url="$1"
  local api_key="$2"
  local out_dir="$3"

  TMP_BODY="$(mktemp "${out_dir}/.clips_fetch.body.XXXXXX")"

  local http_code
  http_code="$(
    curl -sS -L \
      -H 'Accept: application/json' \
      -H "X-API-Key: ${api_key}" \
      -o "$TMP_BODY" \
      -w '%{http_code}' \
      "$url" || true
  )"

  if [ "$http_code" != "200" ]; then
    warn "Non-200 response: HTTP $http_code"
    log "Response body:"
    cat -- "$TMP_BODY" >&2 || true
    exit 1
  fi
  vlog "HTTP 200 received"

  jq -e . "$TMP_BODY" >/dev/null 2>&1 || {
    warn "Response was not valid JSON"
    log "Response body:"
    cat -- "$TMP_BODY" >&2 || true
    exit 1
  }

  local success
  success="$(jq -r '.success // empty' "$TMP_BODY")"
  if [ "$success" != "true" ]; then
    local err_msg err_code
    err_msg="$(jq -r '.error // "Unknown error"' "$TMP_BODY")"
    err_code="$(jq -r '.code // empty' "$TMP_BODY")"
    if [ -n "$err_code" ]; then
      die "$err_msg (code: $err_code)"
    fi
    die "$err_msg"
  fi

  RESP_FILENAME="$(jq -r '.filename // empty' "$TMP_BODY")"
  [ -n "$RESP_FILENAME" ] && [ "$RESP_FILENAME" != "null" ] || die "Success response missing .filename"

  # Ensure .data exists and is an object (so we can write it as the file root)
  jq -e '.data and (.data | type == "object")' "$TMP_BODY" >/dev/null 2>&1 || die "Success response missing .data object"
}

resolve_base_url() {
  # Priority:
  # 1) --debug flag switches to debug base (with optional env override)
  # 2) otherwise use prod base (with optional env override)
  if [ "$USE_DEBUG" = "1" ]; then
    printf '%s\n' "${N8N_CLIPS_URL_DEBUG:-https://n8n.premrohan.net/webhook-test/recordings/clips/}"
  else
    printf '%s\n' "${N8N_CLIPS_URL:-https://n8n.premrohan.net/webhook/recordings/clips/}"
  fi
}

main() {
  trap cleanup EXIT

  local helper_args=()
  local mp4=""

  # Parse args (IMPORTANT: do NOT pass --verbose to helper; it would pollute stdout)
  local arg
  while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
    --strict-filename-only)
      helper_args+=("--strict-filename-only")
      shift
      ;;
    --creation-only)
      helper_args+=("--creation-only")
      shift
      ;;
    --debug)
      USE_DEBUG=1
      shift
      ;;
    -v | --verbose)
      VERBOSE=1
      shift
      ;;
    -h | --help)
      usage
      ;;
    --)
      shift
      break
      ;;
    -*)
      die "Unknown option: $arg (use --help)"
      ;;
    *)
      break
      ;;
    esac
  done

  [ $# -eq 1 ] || usage
  mp4="$1"

  step "1/6 Inputs"
  [ -f "$mp4" ] || die "Input file not found: $mp4"

  need_cmd curl
  need_cmd jq

  load_env_if_present

  [ -n "${CURL_CLIPS_API_KEY:-}" ] || die "CURL_CLIPS_API_KEY is not set. Define it in .env (script dir) or export it."

  local base_url
  base_url="$(resolve_base_url)"

  local input_dir
  input_dir="$(cd -- "$(dirname -- "$mp4")" >/dev/null 2>&1 && pwd)" || die "Failed to resolve input dir"

  ok "Input MP4: $mp4"
  ok "Input dir: $input_dir"
  if [ "$USE_DEBUG" = "1" ]; then
    ok "Endpoint: $base_url (DEBUG webook-test)"
  else
    ok "Endpoint: $base_url"
  fi
  vlog "Helper args: ${helper_args[*]:-(none)}"

  step "2/6 Derive stamp (via helper)"
  local helper stamp self
  helper="$(script_dir)/file-created-stamp.sh"
  [ -x "$helper" ] || die "Helper not found or not executable: $helper (chmod +x file-created-stamp.sh)"

  self="$(script_path)"
  if [ "$(basename -- "$helper")" = "$(basename -- "$self")" ]; then
    die "Helper appears to be this script (recursion). Ensure file-created-stamp.sh is the stamp helper, not fetch_clips_json.sh."
  fi

  stamp="$("$helper" "${helper_args[@]}" "$mp4")" || die "Failed to derive stamp via helper"
  validate_stamp "$stamp" || die "Derived stamp is invalid: '$stamp' (expected 'YYYY-MM-DD HHH')"
  ok "Derived stamp: $stamp"

  step "3/6 Exit early if clips JSON already exists"
  local existing=()
  local f
  shopt -s nullglob
  existing=("$input_dir/$stamp [CLIPS]"*.json)
  shopt -u nullglob

  if [ "${#existing[@]}" -gt 0 ]; then
    ok "Clips JSON already exists for stamp; skipping:"
    for f in "${existing[@]}"; do
      log "  - $f"
    done
    exit 0
  fi
  ok "No existing clips JSON found for stamp"

  step "4/6 Fetch clips JSON from n8n"
  local stamp_q url
  stamp_q="$(urlencode_stamp "$stamp")"
  url="${base_url}?stamp=${stamp_q}"
  ok "Request URL: $url"

  curl_fetch_json_or_die "$url" "$CURL_CLIPS_API_KEY" "$input_dir"
  ok "Received success response"
  vlog "Response filename (raw): $RESP_FILENAME"

  local local_filename
  local_filename="$(strip_leading_tilde "$RESP_FILENAME")"
  if [ "$local_filename" != "$RESP_FILENAME" ]; then
    vlog "Stripped leading '~' for local filename: $local_filename"
  fi

  step "5/6 Validate response stamp matches request stamp"
  local resp_stamp=""
  if [[ "$local_filename" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}\ H[0-9]{2}) ]]; then
    resp_stamp="${BASH_REMATCH[1]}"
  fi
  validate_stamp "$resp_stamp" || die "Could not extract a valid stamp from response filename: '$local_filename'"

  if [ "$resp_stamp" != "$stamp" ]; then
    die "Safety check failed: request stamp '$stamp' but response filename stamp '$resp_stamp'. Refusing to write."
  fi
  ok "Safety check OK: response filename stamp matches request stamp"

  step "6/6 Write JSON file (atomic) using filename (leading '~' stripped)"
  local out_path
  out_path="$input_dir/$local_filename"

  if [ -e "$out_path" ]; then
    ok "Output already exists (not overwriting): $out_path"
    exit 0
  fi

  TMP_OUT="$(mktemp "${out_path}.tmp.XXXXXX")"

  # Write ONLY the ".data" object
  # -S: stable key ordering
  jq -S '.data' "$TMP_BODY" >"$TMP_OUT" || die "Failed to extract/format .data via jq"

  ensure_trailing_newline "$TMP_OUT"

  mv -f -- "$TMP_OUT" "$out_path"
  TMP_OUT=""

  ok "Wrote: $out_path"
  ok "JSON saved as response .data (jq -S '.data')"
  ok "DONE"
}

main "$@"
