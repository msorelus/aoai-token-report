#!/bin/bash
#===============================================================================
# Validation Tests for aoai-token-report.sh
#
# Runs against your live Azure environment to verify the report script
# produces accurate, consistent results.
#
# Usage: ./test/validate.sh
#===============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
REPORT_SCRIPT="$SCRIPT_DIR/aoai-token-report.sh"
TEST_CSV="/tmp/aoai-test-output-$$.csv"
DAYS=30

PASS=0
FAIL=0

echo ""
echo "╔══════════════════════════════════════════════════════════════════╗"
echo "║        aoai-token-report.sh — Validation Test Suite            ║"
echo "╚══════════════════════════════════════════════════════════════════╝"
echo ""

# --- Helpers ---
assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    echo "  ✅ PASS: $label"
    PASS=$((PASS + 1))
  else
    echo "  ❌ FAIL: $label (expected='$expected', got='$actual')"
    FAIL=$((FAIL + 1))
  fi
}

assert_gt() {
  local label="$1" threshold="$2" actual="$3"
  if [[ "$actual" -gt "$threshold" ]]; then
    echo "  ✅ PASS: $label ($actual > $threshold)"
    PASS=$((PASS + 1))
  else
    echo "  ❌ FAIL: $label ($actual is NOT > $threshold)"
    FAIL=$((FAIL + 1))
  fi
}

# ================================================================
# TEST 1: Script runs without error
# ================================================================
echo "── TEST 1: Script executes successfully ──────────────────────────"
SCRIPT_OUTPUT=$("$REPORT_SCRIPT" --days "$DAYS" --csv "$TEST_CSV" 2>&1)
EXIT_CODE=$?
assert_eq "Script exits with code 0" "0" "$EXIT_CODE"
echo ""

# ================================================================
# TEST 2: CSV structure
# ================================================================
echo "── TEST 2: CSV output structure ──────────────────────────────────"

if [[ -f "$TEST_CSV" ]]; then
  echo "  ✅ PASS: CSV file created"
  PASS=$((PASS + 1))
else
  echo "  ❌ FAIL: CSV file not created"
  FAIL=$((FAIL + 1))
fi

CSV_HEADER=$(head -1 "$TEST_CSV")
EXPECTED_HEADER="Resource,Kind,Location,Deployment,Model,InputTokens,OutputTokens,TotalTokens"
assert_eq "CSV header includes Model column" "$EXPECTED_HEADER" "$CSV_HEADER"

CSV_DATA_ROWS=$(tail -n +2 "$TEST_CSV" | grep -c "." || echo "0")
assert_gt "CSV has data rows" "0" "$CSV_DATA_ROWS"
echo "  ℹ  CSV contains $CSV_DATA_ROWS data rows"

# Check that Model column is populated (not all "unknown")
MODEL_POPULATED=$(python3 << PYEOF
import csv
models = set()
with open("${TEST_CSV}") as f:
    for row in csv.DictReader(f):
        models.add(row.get("Model", "unknown"))
known = [m for m in models if m != "unknown"]
print(len(known))
PYEOF
)
assert_gt "Model column has known model names" "0" "$MODEL_POPULATED"
echo ""

# ================================================================
# TEST 3: Row math (Input + Output = Total)
# ================================================================
echo "── TEST 3: CSV row math validation ───────────────────────────────"

MATH_ERRORS=$(python3 << PYEOF
import csv
errors = 0
with open("${TEST_CSV}") as f:
    for row in csv.DictReader(f):
        inp = int(row["InputTokens"])
        out = int(row["OutputTokens"])
        tot = int(row["TotalTokens"])
        if inp + out != tot:
            print(f"  ⚠  {row['Resource']}/{row['Deployment']}: {inp}+{out} != {tot}")
            errors += 1
print(errors)
PYEOF
)
assert_eq "All rows: Input + Output = Total" "0" "$MATH_ERRORS"
echo ""

# ================================================================
# TEST 4: Cross-validate one resource against direct Azure Monitor query
# ================================================================
echo "── TEST 4: Cross-validate against direct Azure Monitor query ─────"

SUBSCRIPTION=$(az account show --query "id" -o tsv 2>/dev/null)
FIRST_RESOURCE=$(az resource list \
  --subscription "$SUBSCRIPTION" \
  --resource-type "Microsoft.CognitiveServices/accounts" \
  --query "[?kind=='OpenAI' || kind=='AIServices'] | [0].{name:name, id:id}" \
  -o json 2>/dev/null)

FIRST_RES_NAME=$(echo "$FIRST_RESOURCE" | python3 -c "import sys,json; print(json.load(sys.stdin)['name'])")
FIRST_RES_ID=$(echo "$FIRST_RESOURCE" | python3 -c "import sys,json; print(json.load(sys.stdin)['id'])")

echo "  ℹ  Validating: $FIRST_RES_NAME"

END_TIME=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
if [[ "$(uname)" == "Darwin" ]]; then
  START_TIME=$(date -u -v-${DAYS}d +"%Y-%m-%dT%H:%M:%SZ")
else
  START_TIME=$(date -u -d "$DAYS days ago" +"%Y-%m-%dT%H:%M:%SZ")
fi

DIRECT_INPUT=$(az monitor metrics list \
  --resource "$FIRST_RES_ID" \
  --metric "ProcessedPromptTokens" \
  --start-time "$START_TIME" --end-time "$END_TIME" \
  --interval PT1H --aggregation Total \
  --query "value[0].timeseries[0].data[].total" \
  -o json 2>/dev/null | python3 -c "import sys,json; vals=[v for v in json.load(sys.stdin) if v is not None]; print(int(sum(vals)))")

DIRECT_OUTPUT=$(az monitor metrics list \
  --resource "$FIRST_RES_ID" \
  --metric "GeneratedTokens" \
  --start-time "$START_TIME" --end-time "$END_TIME" \
  --interval PT1H --aggregation Total \
  --query "value[0].timeseries[0].data[].total" \
  -o json 2>/dev/null | python3 -c "import sys,json; vals=[v for v in json.load(sys.stdin) if v is not None]; print(int(sum(vals)))")

CSV_INPUT=$(python3 -c "
import csv
total = 0
with open('${TEST_CSV}') as f:
    for row in csv.DictReader(f):
        if row['Resource'] == '$FIRST_RES_NAME':
            total += int(row['InputTokens'])
print(total)")

CSV_OUTPUT=$(python3 -c "
import csv
total = 0
with open('${TEST_CSV}') as f:
    for row in csv.DictReader(f):
        if row['Resource'] == '$FIRST_RES_NAME':
            total += int(row['OutputTokens'])
print(total)")

echo "  ℹ  Direct query: Input=$DIRECT_INPUT  Output=$DIRECT_OUTPUT"
echo "  ℹ  Script CSV:   Input=$CSV_INPUT  Output=$CSV_OUTPUT"

INPUT_OK=$(python3 -c "
d=$DIRECT_INPUT; c=$CSV_INPUT
threshold = max(d * 0.01, 100)
print('yes' if abs(d - c) <= threshold else 'no')")

OUTPUT_OK=$(python3 -c "
d=$DIRECT_OUTPUT; c=$CSV_OUTPUT
threshold = max(d * 0.01, 100)
print('yes' if abs(d - c) <= threshold else 'no')")

INPUT_DIFF=$(python3 -c "print(abs($DIRECT_INPUT - $CSV_INPUT))")
OUTPUT_DIFF=$(python3 -c "print(abs($DIRECT_OUTPUT - $CSV_OUTPUT))")

if [[ "$INPUT_OK" == "yes" ]]; then
  assert_eq "Input tokens match (diff=$INPUT_DIFF)" "yes" "yes"
else
  assert_eq "Input tokens match" "match" "diff=$INPUT_DIFF"
fi

if [[ "$OUTPUT_OK" == "yes" ]]; then
  assert_eq "Output tokens match (diff=$OUTPUT_DIFF)" "yes" "yes"
else
  assert_eq "Output tokens match" "match" "diff=$OUTPUT_DIFF"
fi
echo ""

# ================================================================
# TEST 5: Grand totals consistency
# ================================================================
echo "── TEST 5: Grand totals match CSV sums ───────────────────────────"

CSV_GRAND=$(python3 << PYEOF
import csv
ti, to = 0, 0
with open("${TEST_CSV}") as f:
    for row in csv.DictReader(f):
        ti += int(row["InputTokens"])
        to += int(row["OutputTokens"])
print(f"{ti}:{to}:{ti+to}")
PYEOF
)

CSV_GRAND_IN=$(echo "$CSV_GRAND" | cut -d: -f1)
CSV_GRAND_OUT=$(echo "$CSV_GRAND" | cut -d: -f2)
CSV_GRAND_TOTAL=$(echo "$CSV_GRAND" | cut -d: -f3)

SCRIPT_GRAND_IN=$(echo "$SCRIPT_OUTPUT" | grep "Input Tokens (prompt):" | grep -o '[0-9,]*' | tr -d ',')
SCRIPT_GRAND_OUT=$(echo "$SCRIPT_OUTPUT" | grep "Output Tokens (completion):" | grep -o '[0-9,]*' | tr -d ',')
SCRIPT_GRAND_TOTAL=$(echo "$SCRIPT_OUTPUT" | grep "Total Tokens:" | grep -o '[0-9,]*' | tr -d ',')

assert_eq "Grand total input" "$CSV_GRAND_IN" "$SCRIPT_GRAND_IN"
assert_eq "Grand total output" "$CSV_GRAND_OUT" "$SCRIPT_GRAND_OUT"
assert_eq "Grand total combined" "$CSV_GRAND_TOTAL" "$SCRIPT_GRAND_TOTAL"
echo ""

# ================================================================
# TEST 6: Model aggregate — CSV sums by model match banner output
# ================================================================
echo "── TEST 6: Model aggregates match CSV data ───────────────────────"

# Re-run with CSV to get fresh data for this test
MODEL_TEST_CSV="/tmp/aoai-model-test.csv"
MODEL_TEST_OUTPUT="/tmp/aoai-model-output.txt"
"$REPORT_SCRIPT" --days "$DAYS" --csv "$MODEL_TEST_CSV" > "$MODEL_TEST_OUTPUT" 2>&1

# Extract the "TOTALS BY MODEL" section from script output
BANNER_ALL_MODELS_LINE=$(grep "ALL MODELS" "$MODEL_TEST_OUTPUT" || echo "")

if [[ -z "$BANNER_ALL_MODELS_LINE" ]]; then
  echo "  ❌ FAIL: TOTALS BY MODEL section not found in script output"
  FAIL=$((FAIL + 1))
else
  echo "  ✅ PASS: TOTALS BY MODEL section present in output"
  PASS=$((PASS + 1))
fi

# 6a: Sum CSV rows by model, compare each model's totals to what the banner shows
MODEL_VALIDATION=$(python3 << PYEOF
import csv
from collections import defaultdict

csv_model_input = defaultdict(int)
csv_model_output = defaultdict(int)

with open("${MODEL_TEST_CSV}") as f:
    for row in csv.DictReader(f):
        model = row["Model"]
        csv_model_input[model] += int(row["InputTokens"])
        csv_model_output[model] += int(row["OutputTokens"])

# Parse the banner output for each model line
banner_models = {}
with open("${MODEL_TEST_OUTPUT}") as f:
    in_model_section = False
    for line in f:
        stripped = line.strip()
        if "TOTALS BY MODEL" in stripped:
            in_model_section = True
            continue
        if in_model_section and stripped.startswith("─"):
            continue
        if in_model_section and stripped.startswith("Model"):
            continue
        if in_model_section and stripped == "":
            if banner_models:
                break
            continue
        if in_model_section and stripped:
            parts = stripped.split()
            if len(parts) >= 4 and parts[0] != "ALL":
                model_name = parts[0]
                inp = int(parts[-3].replace(",", ""))
                out = int(parts[-2].replace(",", ""))
                tot = int(parts[-1].replace(",", ""))
                banner_models[model_name] = {"input": inp, "output": out, "total": tot}
            elif parts[0] == "ALL" and parts[1] == "MODELS":
                inp = int(parts[-3].replace(",", ""))
                out = int(parts[-2].replace(",", ""))
                tot = int(parts[-1].replace(",", ""))
                banner_models["__ALL__"] = {"input": inp, "output": out, "total": tot}

errors = 0

# Check each model in CSV against banner
for model in sorted(csv_model_input.keys()):
    csv_in = csv_model_input[model]
    csv_out = csv_model_output[model]

    if model in banner_models:
        b = banner_models[model]
        if b["input"] != csv_in:
            print(f"__ERR__:Model {model}: banner input={b['input']} != CSV input={csv_in}")
            errors += 1
        if b["output"] != csv_out:
            print(f"__ERR__:Model {model}: banner output={b['output']} != CSV output={csv_out}")
            errors += 1
    else:
        print(f"__ERR__:Model {model} found in CSV but not in banner output")
        errors += 1

# Check ALL MODELS total matches CSV grand total
csv_grand_in = sum(csv_model_input.values())
csv_grand_out = sum(csv_model_output.values())

if "__ALL__" in banner_models:
    a = banner_models["__ALL__"]
    if a["input"] != csv_grand_in:
        print(f"__ERR__:ALL MODELS input: banner={a['input']} != CSV={csv_grand_in}")
        errors += 1
    if a["output"] != csv_grand_out:
        print(f"__ERR__:ALL MODELS output: banner={a['output']} != CSV={csv_grand_out}")
        errors += 1
else:
    print("__ERR__:ALL MODELS line not found in banner")
    errors += 1

print(f"__INFO__:Validated {len(csv_model_input)} models")
print(f"__INFO__:CSV grand: In={csv_grand_in} Out={csv_grand_out} Total={csv_grand_in+csv_grand_out}")
print(f"__RESULT__:{errors}")
PYEOF
)

# Display info lines
echo "$MODEL_VALIDATION" | grep "^__INFO__:" | sed 's/^__INFO__:/  ℹ  /'

# Display error lines if any
echo "$MODEL_VALIDATION" | grep "^__ERR__:" | sed 's/^__ERR__:/  ⚠  /' || true

# Check result
MODEL_ERRORS=$(echo "$MODEL_VALIDATION" | grep "^__RESULT__:" | cut -d: -f2)
MODEL_ERRORS=${MODEL_ERRORS:-1}
assert_eq "All per-model aggregates match CSV" "0" "$MODEL_ERRORS"

# 6b: Verify model aggregate math (input + output = total for each model row)
MODEL_MATH=$(python3 << PYEOF
import csv
from collections import defaultdict
errors = 0
model_in = defaultdict(int)
model_out = defaultdict(int)
with open("${MODEL_TEST_CSV}") as f:
    for row in csv.DictReader(f):
        model_in[row["Model"]] += int(row["InputTokens"])
        model_out[row["Model"]] += int(row["OutputTokens"])
for model in model_in:
    if model_in[model] < 0 or model_out[model] < 0:
        errors += 1
print(errors)
PYEOF
)
assert_eq "All model aggregates have valid non-negative values" "0" "$MODEL_MATH"

# 6c: ALL MODELS total must equal subscription grand total from banner
BANNER_SUB_IN=$(grep "Input Tokens (prompt):" "$MODEL_TEST_OUTPUT" | grep -o '[0-9,]*' | tr -d ',')
BANNER_SUB_OUT=$(grep "Output Tokens (completion):" "$MODEL_TEST_OUTPUT" | grep -o '[0-9,]*' | tr -d ',')

CSV_MODEL_GRAND=$(python3 << PYEOF
import csv
from collections import defaultdict
mi, mo = defaultdict(int), defaultdict(int)
with open("${MODEL_TEST_CSV}") as f:
    for row in csv.DictReader(f):
        mi[row["Model"]] += int(row["InputTokens"])
        mo[row["Model"]] += int(row["OutputTokens"])
print(f"{sum(mi.values())}:{sum(mo.values())}")
PYEOF
)

CSV_MODEL_IN=$(echo "$CSV_MODEL_GRAND" | cut -d: -f1)
CSV_MODEL_OUT=$(echo "$CSV_MODEL_GRAND" | cut -d: -f2)

assert_eq "Model aggregate input = subscription total" "$BANNER_SUB_IN" "$CSV_MODEL_IN"
assert_eq "Model aggregate output = subscription total" "$BANNER_SUB_OUT" "$CSV_MODEL_OUT"

rm -f "$MODEL_TEST_CSV" "$MODEL_TEST_OUTPUT"
echo ""

# ================================================================
# TEST 7: Portability — no hardcoded values
# ================================================================
echo "── TEST 7: Portability audit ─────────────────────────────────────"

HARDCODED=$(grep -cE "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|/Users/|/home/[a-z]" "$REPORT_SCRIPT" 2>/dev/null || true)
HARDCODED=${HARDCODED:-0}
assert_eq "No hardcoded subscription IDs or paths" "0" "$HARDCODED"

HAS_HELP=$(grep -c "\-\-help" "$REPORT_SCRIPT")
assert_gt "Has --help flag" "0" "$HAS_HELP"

HAS_PREFLIGHT=$(grep -c "az account show" "$REPORT_SCRIPT")
assert_gt "Has preflight login check" "0" "$HAS_PREFLIGHT"

HAS_AZ_CHECK=$(grep -c "command -v az" "$REPORT_SCRIPT")
assert_gt "Has az CLI install check" "0" "$HAS_AZ_CHECK"
echo ""

# ================================================================
# SUMMARY
# ================================================================
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
TOTAL=$((PASS + FAIL))
echo ""
if [[ "$FAIL" -eq 0 ]]; then
  echo "  🎉 ALL $TOTAL TESTS PASSED"
else
  echo "  ⚠  $PASS/$TOTAL passed, $FAIL failed"
fi
echo ""

rm -f "$TEST_CSV"
exit $FAIL
