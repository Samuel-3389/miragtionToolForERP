#!/usr/bin/env bash
# ERPNext Item Import Script
#
# Usage examples:
#   export ERPNEXT_BASE_URL="https://erp.example.com"
#   export ERPNEXT_API_KEY="your_api_key"
#   export ERPNEXT_API_SECRET="your_api_secret"
#   ./import_erpnext_items.sh --input erpnext_item_import_staging.sql --output import_report.csv
#
#   ./import_erpnext_items.sh \
#     --base-url "https://erp.example.com" \
#     --api-key "$ERPNEXT_API_KEY" \
#     --api-secret "$ERPNEXT_API_SECRET" \
#     --input erpnext_item_import_staging.sql \
#     --output import_report.csv \
#     --dry-run
#
#   ./import_erpnext_items.sh --update-existing

set -u

# =====================
# Configurable defaults
# =====================
DEFAULT_ITEM_GROUP="Products"
DEFAULT_STOCK_UOM="Unit"
DEFAULT_IS_STOCK_ITEM=1
DEFAULT_DISABLED=0
DEFAULT_IS_PURCHASE_ITEM=1
DEFAULT_IS_SALES_ITEM=1
# Keep empty to avoid writing source image filename into ERPNext's default Item.image field.
IMAGE_FILENAME_FIELD=""
# Custom doctype used to store source image paths for external integrations.
IMAGE_PATH_DOCTYPE="External Item Image Path"
# If your ERPNext uses a custom UPC field instead of "barcodes", set it here (e.g. "custom_upc").
CUSTOM_UPC_FIELD=""

# Runtime config
ERPNEXT_BASE_URL="${ERPNEXT_BASE_URL:-}"
ERPNEXT_API_KEY="${ERPNEXT_API_KEY:-}"
ERPNEXT_API_SECRET="${ERPNEXT_API_SECRET:-}"
INPUT_SQL_FILE="erpnext_item_import_staging.sql"
OUTPUT_CSV="erpnext_import_report.csv"
DRY_RUN=0
UPDATE_EXISTING=0

TMPDIR_IMPORT=""
BRAND_CACHE_FILE=""
IMAGE_DOCTYPE_READY=0

usage() {
  cat <<EOF
Usage: $0 [options]

Options:
  --base-url URL           ERPNext base URL (or ERPNEXT_BASE_URL)
  --api-key KEY            ERPNext API key (or ERPNEXT_API_KEY)
  --api-secret SECRET      ERPNext API secret (or ERPNEXT_API_SECRET)
  --input PATH             Input staging SQL file (default: erpnext_item_import_staging.sql)
  --output PATH            Output CSV report (default: erpnext_import_report.csv)
  --dry-run                Do not perform write calls (POST/PUT)
  --update-existing        Update existing items instead of skipping
  -h, --help               Show this help
EOF
}

mask_secret() {
  local s="$1"
  if [[ -z "$s" ]]; then
    printf "(empty)"
  elif [[ ${#s} -le 6 ]]; then
    printf "***"
  else
    printf "%s***%s" "${s:0:3}" "${s: -2}"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: Required command not found: $1" >&2
    exit 1
  }
}

url_encode() {
  python3 - "$1" <<'PY'
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1], safe=''))
PY
}

log() {
  local level="$1"; shift
  printf '%s [%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ')" "$level" "$*"
}

csv_escape() {
  local v="$1"
  v="${v//\"/\"\"}"
  printf '"%s"' "$v"
}

append_report() {
  local item_code="$1" item_name="$2" brand="$3" status="$4" message="$5"
  {
    csv_escape "$item_code"; printf ','
    csv_escape "$item_name"; printf ','
    csv_escape "$brand"; printf ','
    csv_escape "$status"; printf ','
    csv_escape "$message"; printf '\n'
  } >> "$OUTPUT_CSV"
}

pretty_error_message() {
  local body="$1"
  if [[ -z "$body" ]]; then
    echo "(empty response body)"
    return
  fi

  local parsed
  parsed=$(printf '%s' "$body" | jq -r '
    if type=="object" then
      if ._server_messages then
        (._server_messages // "")
      elif .exc then
        (.exc | tostring)
      elif .exception then
        (.exception | tostring)
      elif .message then
        (.message | tostring)
      else
        tostring
      end
    else
      tostring
    end
  ' 2>/dev/null || true)

  if [[ -z "$parsed" || "$parsed" == "null" ]]; then
    echo "$body" | sed 's/[[:space:]]\+/ /g' | cut -c1-500
    return
  fi

  # Frappe frequently returns JSON-as-string in _server_messages.
  if printf '%s' "$parsed" | jq -e . >/dev/null 2>&1; then
    printf '%s' "$parsed" | jq -r 'if type=="array" then .[] else . end' 2>/dev/null | sed 's/[[:space:]]\+/ /g' | paste -sd '; ' -
  else
    echo "$parsed" | sed 's/[[:space:]]\+/ /g' | cut -c1-800
  fi
}

http_request() {
  # Args: METHOD URL [JSON_BODY]
  local method="$1" url="$2" body="${3:-}"
  local attempt=0 max_attempts=5
  local status curl_exit

  while :; do
    attempt=$((attempt + 1))
    local resp_file hdr_file
    resp_file="${TMPDIR_IMPORT}/resp_${RANDOM}.json"
    hdr_file="${TMPDIR_IMPORT}/hdr_${RANDOM}.txt"

    if [[ -n "$body" ]]; then
      status=$(curl -sS -D "$hdr_file" -o "$resp_file" -w '%{http_code}' \
        -X "$method" "$url" \
        -H "Authorization: token ${ERPNEXT_API_KEY}:${ERPNEXT_API_SECRET}" \
        -H 'Content-Type: application/json' \
        --data "$body")
      curl_exit=$?
    else
      status=$(curl -sS -D "$hdr_file" -o "$resp_file" -w '%{http_code}' \
        -X "$method" "$url" \
        -H "Authorization: token ${ERPNEXT_API_KEY}:${ERPNEXT_API_SECRET}" \
        -H 'Content-Type: application/json')
      curl_exit=$?
    fi

    local resp_body
    resp_body="$(cat "$resp_file" 2>/dev/null || true)"

    if [[ $curl_exit -eq 0 ]]; then
      if [[ "$status" =~ ^(429|5[0-9][0-9])$ ]] && [[ $attempt -lt $max_attempts ]]; then
        local sleep_s=$((2 ** (attempt - 1)))
        log "WARN" "HTTP $status for $method $url (attempt $attempt/$max_attempts), retry in ${sleep_s}s"
        sleep "$sleep_s"
        continue
      fi
      printf '%s\n%s\n' "$status" "$resp_body"
      rm -f "$resp_file" "$hdr_file"
      return 0
    fi

    if [[ $attempt -lt $max_attempts ]]; then
      local sleep_s=$((2 ** (attempt - 1)))
      log "WARN" "Network error calling $method $url (attempt $attempt/$max_attempts), retry in ${sleep_s}s"
      sleep "$sleep_s"
      continue
    fi

    printf '000\n%s\n' "$resp_body"
    rm -f "$resp_file" "$hdr_file"
    return 1
  done
}

brand_cache_has() {
  local brand_lc
  brand_lc="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  grep -Fqx "$brand_lc" "$BRAND_CACHE_FILE" 2>/dev/null
}

brand_cache_add() {
  local brand_lc
  brand_lc="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  echo "$brand_lc" >> "$BRAND_CACHE_FILE"
}

ensure_brand_exists() {
  local brand="$1"
  if brand_cache_has "$brand"; then
    return 0
  fi

  local enc_brand url status body
  enc_brand="$(url_encode "$brand")"
  url="${ERPNEXT_BASE_URL%/}/api/resource/Brand/${enc_brand}"

  local result
  result="$(http_request GET "$url")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  body="$(printf '%s' "$result" | sed -n '2,$p')"

  if [[ "$status" == "200" ]]; then
    brand_cache_add "$brand"
    return 0
  fi

  if [[ "$status" == "404" ]]; then
    if [[ $DRY_RUN -eq 1 ]]; then
      log "INFO" "[DRY-RUN] Would create missing Brand: $brand"
      brand_cache_add "$brand"
      return 0
    fi

    local payload
    payload=$(jq -n --arg brand "$brand" '{brand: $brand}')
    result="$(http_request POST "${ERPNEXT_BASE_URL%/}/api/resource/Brand" "$payload")"
    status="$(printf '%s' "$result" | sed -n '1p')"
    body="$(printf '%s' "$result" | sed -n '2,$p')"
    if [[ "$status" =~ ^20[01]$ ]]; then
      log "INFO" "Created Brand: $brand"
      brand_cache_add "$brand"
      return 0
    fi

    log "ERROR" "Failed to create Brand '$brand' (HTTP $status): $(pretty_error_message "$body")"
    return 1
  fi

  log "ERROR" "Failed to fetch Brand '$brand' (HTTP $status): $(pretty_error_message "$body")"
  return 1
}

prime_brand_cache() {
  local start=0 page_size=500
  while :; do
    local fields url result status body count
    fields="$(url_encode "[\"name\"]")"
    url="${ERPNEXT_BASE_URL%/}/api/resource/Brand?fields=${fields}&limit_page_length=${page_size}&limit_start=${start}"
    result="$(http_request GET "$url")"
    status="$(printf '%s' "$result" | sed -n '1p')"
    body="$(printf '%s' "$result" | sed -n '2,$p')"

    if [[ "$status" != "200" ]]; then
      log "WARN" "Could not pre-load Brand list (HTTP $status): $(pretty_error_message "$body")"
      return 1
    fi

    count="$(printf '%s' "$body" | jq -r '.data | length' 2>/dev/null || echo 0)"
    if [[ "$count" == "0" ]]; then
      break
    fi

    printf '%s' "$body" | jq -r '.data[]?.name // empty' | while IFS= read -r b; do
      [[ -n "$b" ]] && brand_cache_add "$b"
    done
    start=$((start + page_size))
  done

  log "INFO" "Pre-loaded existing brands into cache"
  return 0
}

ensure_image_path_doctype_exists() {
  if [[ $IMAGE_DOCTYPE_READY -eq 1 ]]; then
    return 0
  fi

  local dt_enc dt_url result status body
  dt_enc="$(url_encode "$IMAGE_PATH_DOCTYPE")"
  dt_url="${ERPNEXT_BASE_URL%/}/api/resource/DocType/${dt_enc}"
  result="$(http_request GET "$dt_url")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  body="$(printf '%s' "$result" | sed -n '2,$p')"

  if [[ "$status" == "200" ]]; then
    IMAGE_DOCTYPE_READY=1
    return 0
  fi

  if [[ "$status" != "404" ]]; then
    log "ERROR" "Failed to check DocType '$IMAGE_PATH_DOCTYPE' (HTTP $status): $(pretty_error_message "$body")"
    return 1
  fi

  if [[ $DRY_RUN -eq 1 ]]; then
    log "INFO" "[DRY-RUN] Would create DocType: $IMAGE_PATH_DOCTYPE"
    IMAGE_DOCTYPE_READY=1
    return 0
  fi

  local payload
  payload="$(jq -n --arg dt "$IMAGE_PATH_DOCTYPE" '
    {
      name: $dt,
      module: "Custom",
      custom: 1,
      autoname: "field:item",
      engine: "InnoDB",
      fields: [
        {fieldname: "item", fieldtype: "Link", options: "Item", label: "Item", reqd: 1, unique: 1, in_list_view: 1},
        {fieldname: "image_path", fieldtype: "Data", label: "Image Path", reqd: 1, in_list_view: 1},
        {fieldname: "source_item_id", fieldtype: "Int", label: "Source Item ID"}
      ],
      permissions: [
        {role: "System Manager", read: 1, write: 1, create: 1, delete: 1}
      ]
    }'
  )"
  result="$(http_request POST "${ERPNEXT_BASE_URL%/}/api/resource/DocType" "$payload")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  body="$(printf '%s' "$result" | sed -n '2,$p')"
  if [[ "$status" =~ ^20[01]$ ]]; then
    log "INFO" "Created DocType: $IMAGE_PATH_DOCTYPE"
    IMAGE_DOCTYPE_READY=1
    return 0
  fi

  log "ERROR" "Failed to create DocType '$IMAGE_PATH_DOCTYPE' (HTTP $status): $(pretty_error_message "$body")"
  return 1
}

upsert_image_path_record() {
  local item_code="$1" image_path="$2" source_item_id="$3"
  [[ -z "$item_code" || -z "$image_path" ]] && return 0

  if ! ensure_image_path_doctype_exists; then
    return 1
  fi

  local dt_enc item_enc endpoint result status body payload
  dt_enc="$(url_encode "$IMAGE_PATH_DOCTYPE")"
  item_enc="$(url_encode "$item_code")"
  endpoint="${ERPNEXT_BASE_URL%/}/api/resource/${dt_enc}/${item_enc}"

  if [[ $DRY_RUN -eq 1 ]]; then
    log "INFO" "[DRY-RUN] Would upsert $IMAGE_PATH_DOCTYPE for item '$item_code' with image '$image_path'"
    return 0
  fi

  result="$(http_request GET "$endpoint")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  payload="$(jq -n --arg item "$item_code" --arg path "$image_path" --argjson sid "${source_item_id:-null}" '
    {
      item: $item,
      image_path: $path
    } + (if $sid == null then {} else {source_item_id: $sid} end)
  ')"

  if [[ "$status" == "200" ]]; then
    result="$(http_request PUT "$endpoint" "$payload")"
    status="$(printf '%s' "$result" | sed -n '1p')"
    body="$(printf '%s' "$result" | sed -n '2,$p')"
    [[ "$status" =~ ^20[01]$ ]] && return 0
    log "ERROR" "Failed to update image path record for '$item_code' (HTTP $status): $(pretty_error_message "$body")"
    return 1
  fi

  if [[ "$status" != "404" ]]; then
    body="$(printf '%s' "$result" | sed -n '2,$p')"
    log "ERROR" "Failed to fetch image path record for '$item_code' (HTTP $status): $(pretty_error_message "$body")"
    return 1
  fi

  result="$(http_request POST "${ERPNEXT_BASE_URL%/}/api/resource/${dt_enc}" "$payload")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  body="$(printf '%s' "$result" | sed -n '2,$p')"
  [[ "$status" =~ ^20[01]$ ]] && return 0

  log "ERROR" "Failed to create image path record for '$item_code' (HTTP $status): $(pretty_error_message "$body")"
  return 1
}

item_exists() {
  local item_code="$1"
  local enc_code url result status
  enc_code="$(url_encode "$item_code")"
  url="${ERPNEXT_BASE_URL%/}/api/resource/Item/${enc_code}"
  result="$(http_request GET "$url")"
  status="$(printf '%s' "$result" | sed -n '1p')"
  if [[ "$status" == "200" ]]; then
    return 0
  fi
  return 1
}

validate_item_json() {
  local item_json="$1"
  ITEM_VALIDATION_ERR=""

  local item_code item_name brand valuation_rate standard_rate opening_stock image_filename upc
  item_code="$(printf '%s' "$item_json" | jq -r '.item_code // empty')"
  item_name="$(printf '%s' "$item_json" | jq -r '.item_name // empty')"
  brand="$(printf '%s' "$item_json" | jq -r '.brand // empty')"
  valuation_rate="$(printf '%s' "$item_json" | jq -r '.valuation_rate // empty')"
  standard_rate="$(printf '%s' "$item_json" | jq -r '.standard_rate // empty')"
  opening_stock="$(printf '%s' "$item_json" | jq -r '.opening_stock // empty')"
  image_filename="$(printf '%s' "$item_json" | jq -r '.image_filename // empty')"
  upc="$(printf '%s' "$item_json" | jq -r '.upc // empty')"

  [[ -z "$item_code" ]] && ITEM_VALIDATION_ERR+="missing item_code; "
  [[ -z "$item_name" ]] && ITEM_VALIDATION_ERR+="missing item_name; "
  [[ -z "$brand" ]] && ITEM_VALIDATION_ERR+="missing brand; "

  [[ -z "$valuation_rate" || ! "$valuation_rate" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && ITEM_VALIDATION_ERR+="invalid valuation_rate; "
  [[ -z "$standard_rate" || ! "$standard_rate" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && ITEM_VALIDATION_ERR+="invalid price/standard_rate; "
  [[ -z "$opening_stock" || ! "$opening_stock" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && ITEM_VALIDATION_ERR+="invalid quantity/opening_stock; "

  [[ -z "$image_filename" ]] && ITEM_VALIDATION_ERR+="missing image filename; "

  if [[ -n "$upc" && ! "$upc" =~ ^[0-9]{8,14}$ ]]; then
    ITEM_VALIDATION_ERR+="invalid UPC format; "
  fi

  if [[ -n "$ITEM_VALIDATION_ERR" ]]; then
    ITEM_VALIDATION_ERR="${ITEM_VALIDATION_ERR%; }"
    return 1
  fi

  return 0
}

build_item_payload() {
  local item_json="$1"
  printf '%s' "$item_json" | jq -c \
    --arg default_group "$DEFAULT_ITEM_GROUP" \
    --arg default_uom "$DEFAULT_STOCK_UOM" \
    --arg image_field "$IMAGE_FILENAME_FIELD" \
    --arg custom_upc_field "$CUSTOM_UPC_FIELD" \
    --argjson default_is_stock_item "$DEFAULT_IS_STOCK_ITEM" \
    --argjson default_disabled "$DEFAULT_DISABLED" \
    --argjson default_is_purchase_item "$DEFAULT_IS_PURCHASE_ITEM" \
    --argjson default_is_sales_item "$DEFAULT_IS_SALES_ITEM" '
    . as $src |
    {
      item_code: ($src.item_code),
      item_name: ($src.item_name),
      item_group: ($src.item_group // $default_group),
      brand: ($src.brand),
      stock_uom: ($src.stock_uom // $default_uom),
      disabled: ($src.disabled // $default_disabled),
      is_stock_item: ($src.is_stock_item // $default_is_stock_item),
      is_purchase_item: ($src.is_purchase_item // $default_is_purchase_item),
      is_sales_item: ($src.is_sales_item // $default_is_sales_item),
      valuation_rate: ($src.valuation_rate | tonumber),
      standard_rate: ($src.standard_rate | tonumber),
      opening_stock: ($src.opening_stock | tonumber)
    }
    + (if ($image_field|length) > 0 and ($src.image_filename // "") != "" then {($image_field): $src.image_filename} else {} end)
    + (
        if (($src.upc // "") != "") then
          if ($custom_upc_field|length) > 0 then {($custom_upc_field): ($src.upc|tostring)}
          else {barcodes: [{barcode: ($src.upc|tostring), barcode_type: "UPC"}]}
          end
        else {}
      end)
  '
}

parse_sql_to_jsonl() {
  local sql_file="$1"
  python3 - "$sql_file" <<'PY'
import json
import re
import sys

path = sys.argv[1]
text = open(path, 'r', encoding='utf-8').read()

m = re.search(r"INSERT\s+INTO\s+`erpnext_item_import_staging`\s*\((.*?)\)\s*VALUES\s", text, re.IGNORECASE | re.DOTALL)
if not m:
    sys.exit("Could not find INSERT INTO `erpnext_item_import_staging` statement")

cols_raw = m.group(1)
columns = [c.strip().strip('`') for c in cols_raw.split(',')]

start = m.end()
end = text.find(';', start)
if end == -1:
    sys.exit("Could not find terminating ';' for INSERT statement")

vals_text = text[start:end]
rows = []
i = 0
n = len(vals_text)


def parse_string(s, i0):
    i = i0 + 1
    out = []
    while i < len(s):
        ch = s[i]
        if ch == "'":
            if i + 1 < len(s) and s[i + 1] == "'":
                out.append("'")
                i += 2
                continue
            return ''.join(out), i + 1
        out.append(ch)
        i += 1
    raise ValueError("Unterminated string literal")


def parse_value(s, i0):
    while i0 < len(s) and s[i0].isspace():
        i0 += 1
    if i0 >= len(s):
        return None, i0
    ch = s[i0]
    if ch == "'":
        return parse_string(s, i0)

    j = i0
    while j < len(s) and s[j] not in ',)':
        j += 1
    token = s[i0:j].strip()
    if token.upper() == 'NULL' or token == '':
        return None, j
    if re.fullmatch(r'-?\d+', token):
        return int(token), j
    if re.fullmatch(r'-?\d+\.\d+', token):
        return float(token), j
    return token, j

while i < n:
    while i < n and vals_text[i] not in '()':
        i += 1
    if i >= n:
        break
    if vals_text[i] != '(':
        i += 1
        continue

    i += 1
    values = []
    while i < n:
        v, i = parse_value(vals_text, i)
        values.append(v)
        while i < n and vals_text[i].isspace():
            i += 1
        if i < n and vals_text[i] == ',':
            i += 1
            continue
        if i < n and vals_text[i] == ')':
            i += 1
            break
    if len(values) != len(columns):
        continue
    row = dict(zip(columns, values))

    out = {
        "item_code": row.get("item_code"),
        "item_name": row.get("item_name"),
        "brand": row.get("brand"),
        "item_group": row.get("item_group"),
        "stock_uom": row.get("stock_uom"),
        "opening_stock": row.get("opening_stock"),
        "valuation_rate": row.get("valuation_rate"),
        "standard_rate": row.get("standard_rate") if row.get("standard_rate") is not None else row.get("retail_price"),
        "upc": (str(row.get("upc")) if row.get("upc") is not None else ""),
        "image_filename": row.get("image_filename"),
        "is_stock_item": row.get("is_stock_item"),
        "is_purchase_item": row.get("is_purchase_item"),
        "is_sales_item": row.get("is_sales_item"),
        "disabled": row.get("disabled"),
        "description": row.get("description"),
        "source_item_id": row.get("source_item_id"),
    }
    print(json.dumps(out, ensure_ascii=False))
PY
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --base-url) ERPNEXT_BASE_URL="$2"; shift 2 ;;
      --api-key) ERPNEXT_API_KEY="$2"; shift 2 ;;
      --api-secret) ERPNEXT_API_SECRET="$2"; shift 2 ;;
      --input) INPUT_SQL_FILE="$2"; shift 2 ;;
      --output) OUTPUT_CSV="$2"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      --update-existing) UPDATE_EXISTING=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) echo "Unknown argument: $1" >&2; usage; exit 1 ;;
    esac
  done
}

main() {
  parse_args "$@"

  require_cmd curl
  require_cmd jq
  require_cmd python3

  if [[ ! -f "$INPUT_SQL_FILE" ]]; then
    echo "ERROR: Input SQL file not found: $INPUT_SQL_FILE" >&2
    exit 1
  fi

  if [[ -z "$ERPNEXT_BASE_URL" || -z "$ERPNEXT_API_KEY" || -z "$ERPNEXT_API_SECRET" ]]; then
    echo "ERROR: Missing required ERPNext credentials/config (base URL, API key, API secret)." >&2
    usage
    exit 1
  fi

  TMPDIR_IMPORT="$(mktemp -d)"
  BRAND_CACHE_FILE="${TMPDIR_IMPORT}/brand_cache.txt"
  : > "$BRAND_CACHE_FILE"
  trap 'rm -rf "$TMPDIR_IMPORT"' EXIT

  {
    echo 'item_code,item_name,brand,status,message'
  } > "$OUTPUT_CSV"

  log "INFO" "Starting ERPNext item import"
  log "INFO" "Base URL: ${ERPNEXT_BASE_URL%/}"
  log "INFO" "Input SQL: $INPUT_SQL_FILE"
  log "INFO" "Output CSV: $OUTPUT_CSV"
  log "INFO" "Dry run: $DRY_RUN | Update existing: $UPDATE_EXISTING"
  log "INFO" "API key: $(mask_secret "$ERPNEXT_API_KEY") | API secret: $(mask_secret "$ERPNEXT_API_SECRET")"

  prime_brand_cache || true
  if ! ensure_image_path_doctype_exists; then
    log "ERROR" "Cannot continue without image path DocType support."
    exit 1
  fi

  local total=0 ok=0 skipped=0 failed=0 warned=0

  while IFS= read -r item_json; do
    [[ -z "$item_json" ]] && continue
    total=$((total + 1))

    local item_code item_name brand image_filename source_item_id
    item_code="$(printf '%s' "$item_json" | jq -r '.item_code // ""')"
    item_name="$(printf '%s' "$item_json" | jq -r '.item_name // ""')"
    brand="$(printf '%s' "$item_json" | jq -r '.brand // ""')"
    image_filename="$(printf '%s' "$item_json" | jq -r '.image_filename // ""')"
    source_item_id="$(printf '%s' "$item_json" | jq -r '.source_item_id // empty')"

    if ! validate_item_json "$item_json"; then
      warned=$((warned + 1))
      skipped=$((skipped + 1))
      log "WARN" "Skipping invalid row item_code='${item_code:-<missing>}' : $ITEM_VALIDATION_ERR"
      append_report "$item_code" "$item_name" "$brand" "SKIPPED" "$ITEM_VALIDATION_ERR"
      continue
    fi

    if ! ensure_brand_exists "$brand"; then
      failed=$((failed + 1))
      append_report "$item_code" "$item_name" "$brand" "FAILED" "Brand check/create failed"
      continue
    fi

    local exists=0
    if item_exists "$item_code"; then
      exists=1
    fi

    if [[ $exists -eq 1 && $UPDATE_EXISTING -eq 0 ]]; then
      if ! upsert_image_path_record "$item_code" "$image_filename" "$source_item_id"; then
        failed=$((failed + 1))
        append_report "$item_code" "$item_name" "$brand" "FAILED" "Image path upsert failed"
        continue
      fi
      skipped=$((skipped + 1))
      log "INFO" "Item exists, skipping: $item_code"
      append_report "$item_code" "$item_name" "$brand" "SKIPPED" "Item exists"
      continue
    fi

    local payload
    payload="$(build_item_payload "$item_json")"

    if [[ $DRY_RUN -eq 1 ]]; then
      ok=$((ok + 1))
      if [[ $exists -eq 1 ]]; then
        log "INFO" "[DRY-RUN] Would update Item: $item_code"
        append_report "$item_code" "$item_name" "$brand" "DRY_RUN" "Would update item"
      else
        log "INFO" "[DRY-RUN] Would create Item: $item_code"
        append_report "$item_code" "$item_name" "$brand" "DRY_RUN" "Would create item"
      fi
      continue
    fi

    local result status body endpoint method
    if [[ $exists -eq 1 ]]; then
      method="PUT"
      endpoint="${ERPNEXT_BASE_URL%/}/api/resource/Item/$(url_encode "$item_code")"
    else
      method="POST"
      endpoint="${ERPNEXT_BASE_URL%/}/api/resource/Item"
    fi

    result="$(http_request "$method" "$endpoint" "$payload")"
    status="$(printf '%s' "$result" | sed -n '1p')"
    body="$(printf '%s' "$result" | sed -n '2,$p')"

    if [[ "$status" =~ ^20[01]$ ]]; then
      if ! upsert_image_path_record "$item_code" "$image_filename" "$source_item_id"; then
        failed=$((failed + 1))
        append_report "$item_code" "$item_name" "$brand" "FAILED" "Image path upsert failed"
        continue
      fi
      ok=$((ok + 1))
      if [[ $exists -eq 1 ]]; then
        log "INFO" "Updated Item: $item_code"
        append_report "$item_code" "$item_name" "$brand" "UPDATED" "Updated successfully"
      else
        log "INFO" "Created Item: $item_code"
        append_report "$item_code" "$item_name" "$brand" "CREATED" "Created successfully"
      fi
    else
      failed=$((failed + 1))
      local msg
      msg="$(pretty_error_message "$body")"
      log "ERROR" "Failed to import item '$item_code' (HTTP $status): $msg"
      append_report "$item_code" "$item_name" "$brand" "FAILED" "$msg"
    fi
  done < <(parse_sql_to_jsonl "$INPUT_SQL_FILE")

  log "INFO" "Import complete. Total=$total Success=$ok Skipped=$skipped Warn=$warned Failed=$failed"
  log "INFO" "CSV report saved at: $OUTPUT_CSV"
}

main "$@"
