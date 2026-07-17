#!/bin/bash
set -eo pipefail

echo "========================================="
echo "Starting SailPoint CLI Config Deployment"
echo "========================================="

TARGET_ENV="${ENV_NAME:-DEV}"
TARGET_ENV_LOWER=$(echo "$TARGET_ENV" | tr '[:upper:]' '[:lower:]')
ENV_FILE="environments/${TARGET_ENV_LOWER}.json"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "❌ Error: Environment file '$ENV_FILE' not found."
  exit 1
fi

echo "Target Environment: $TARGET_ENV"
echo "Using variables from: $ENV_FILE"

if [[ -z "$SAIL_BASE_URL" || -z "$SAIL_CLIENT_ID" || -z "$SAIL_CLIENT_SECRET" ]]; then
  echo "❌ Error: Missing credentials. Ensure SAIL_BASE_URL, SAIL_CLIENT_ID, and SAIL_CLIENT_SECRET are set."
  exit 1
fi

SAIL_BASE_URL="${SAIL_BASE_URL%/}"

# Authenticate via curl to get token for branding endpoint
echo "Authenticating for branding deployment..."
HTTP_RESPONSE=$(curl -s -w "\n%{http_code}" -X POST "${SAIL_BASE_URL}/oauth/token"   -d "grant_type=client_credentials"   -d "client_id=${SAIL_CLIENT_ID}"   -d "client_secret=${SAIL_CLIENT_SECRET}")

HTTP_BODY=$(echo "$HTTP_RESPONSE" | sed '$d')
HTTP_STATUS=$(echo "$HTTP_RESPONSE" | tail -n1)

if [[ "$HTTP_STATUS" -ne 200 ]]; then
  echo "❌ Error: Authentication failed with status $HTTP_STATUS"
  exit 1
fi

ACCESS_TOKEN=$(echo "$HTTP_BODY" | jq -r '.access_token')

# 1. Deploy Branding Configurations
if [[ -f "config/branding/branding-meta.json" && -s "config/branding/branding-meta.json" ]]; then
  echo "Deploying Branding Config..."
  CURL_ARGS=()
  while IFS= read -r key; do
    val=$(jq -r --arg k "\$key" '.[$k]' config/branding/branding-meta.json)
    if [[ "$val" != "null" ]]; then
      CURL_ARGS+=("-F" "$key=$val")
    fi
  done < <(jq -r 'keys[]' config/branding/branding-meta.json)
  
  if [[ -f "config/branding/logo.png" ]]; then
    echo "Attaching logo file config/branding/logo.png"
    CURL_ARGS+=("-F" "fileStandard=@config/branding/logo.png")
  fi
  
  BRANDING_DEP_URL="${SAIL_BASE_URL}/v3/brandings/default"
  BRANDING_RESP=$(curl -s -X PUT "$BRANDING_DEP_URL"     -H "Authorization: Bearer $ACCESS_TOKEN"     -H "X-SailPoint-Experimental: true"     "${CURL_ARGS[@]}")
    
  if echo "$BRANDING_RESP" | grep -q "Error"; then
    echo "❌ Error deploying branding: $BRANDING_RESP"
    exit 1
  fi
  echo "✔ Branding configuration deployed successfully."
else
  echo "ℹ No branding configuration found or file is empty. Skipping."
fi

# 2. Tokenize and Compile Configurations
echo "Compiling and tokenizing configuration files..."
mkdir -p exports
MERGED_OBJECTS_FILE="exports/merged_objects.json"
echo '{"objects":[]}' > "$MERGED_OBJECTS_FILE"

declare -A REPLACEMENTS
while IFS="=" read -r key val; do
  if [[ -n "$key" ]]; then
    REPLACEMENTS["$key"]="$val"
  fi
done < <(jq -r 'to_entries[] | "\(.key)=\(.value)"' "$ENV_FILE")

echo "Running incremental deployment (changed files only)..."
if git rev-parse --verify HEAD~1 >/dev/null 2>&1; then
  CONFIG_FILES=$(git diff --name-only --diff-filter=d HEAD~1 HEAD | grep -E '^config/.*\.json$' | grep -v '^config/branding/' || echo "")
else
  CONFIG_FILES=$(git diff --name-only --diff-filter=d HEAD | grep -E '^config/.*\.json$' | grep -v '^config/branding/' || echo "")
fi
if [[ -z "$CONFIG_FILES" ]]; then
  echo "ℹ No configuration files changed in the last commit."
fi

for FILE in $CONFIG_FILES; do
  echo "Processing $FILE..."
  FILE_CONTENT=$(cat "$FILE")
  
  for KEY in "${!REPLACEMENTS[@]}"; do
    VAL="${REPLACEMENTS[$KEY]}"
    FILE_CONTENT="${FILE_CONTENT//\\{\\{\$KEY\\}\\}/$VAL}"
    FILE_CONTENT="${FILE_CONTENT//\\$\\{\$KEY\\}/$VAL}"
  done
  
  if jq -e '.self and .object' <<< "$FILE_CONTENT" >/dev/null 2>&1; then
    echo "$FILE_CONTENT" > temp_object.json
    jq --slurpfile new_obj temp_object.json '.objects += $new_obj' "$MERGED_OBJECTS_FILE" > "${MERGED_OBJECTS_FILE}.tmp"
    mv "${MERGED_OBJECTS_FILE}.tmp" "$MERGED_OBJECTS_FILE"
    rm -f temp_object.json
  else
    echo "⚠️ Warning: File $FILE does not match standard sp-config structure. Skipping."
  fi
done

OBJECT_COUNT=$(jq '.objects | length' "$MERGED_OBJECTS_FILE")
if [[ $OBJECT_COUNT -eq 0 ]]; then
  echo "ℹ No configuration objects to deploy. Deployment complete."
  exit 0
fi

echo "✔ Compiled $OBJECT_COUNT objects to deploy."

# 3. Perform sp-config import via SailPoint CLI
echo "Submitting import package via SailPoint CLI..."
export SAIL_CLIENT_ID
export SAIL_CLIENT_SECRET
export SAIL_BASE_URL

# Run the CLI import command
sail spconfig import --file "$MERGED_OBJECTS_FILE"

echo "========================================="
echo "Deployment Completed Successfully!"
echo "========================================="
