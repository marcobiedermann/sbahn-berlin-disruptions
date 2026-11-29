#!/usr/bin/env bash
# Regenerates data/sbahn-lines.json: every S-Bahn Berlin line with its stations in route order.
# Run it by hand when the S-Bahn lines or stations change; the workflow never calls it.
#
# Usage: refresh-topology.sh [--output <file>] [--api-url <url>]
# Each entry is {title, ring, stations}; stations keep the API's prefixed titles ("S+U Pankow").
# Ring lines (S41, S42) list the stations once; the closing stretch from the last back to the first is implied.
set -euo pipefail

lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib"
# shellcheck source=/dev/null # the lib files are linted on their own
source "$lib/common.sh"

output="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/data/sbahn-lines.json"
api_url="https://api.sbahn.berlin/construction-api/query"
tmp=""
trap 'rm -f "$tmp"' EXIT

while [ $# -gt 0 ]; do
  case "$1" in
    --output) output="${2:?--output needs a value}"; shift 2 ;;
    --api-url) api_url="${2:?--api-url needs a value}"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done

command -v curl >/dev/null || die "curl is required"
command -v jq >/dev/null || die "jq is required"

query() {
  curl --silent --show-error --fail --location --max-time 30 --retry 2 --retry-delay 5 \
    --request POST "$api_url" \
    --header 'content-type: application/json' \
    --header 'accept: application/json' \
    --header 'origin: https://sbahn.berlin' \
    --header 'referer: https://sbahn.berlin/' \
    --header 'user-agent: Mozilla/5.0 (compatible; sbahn-berlin-disruptions)' \
    --data "$1" || die "could not fetch $api_url"
}

# shellcheck disable=SC2016 # $t3Id is a GraphQL variable, not a shell one
line_query='query Line($t3Id: String!) { line(filter: { t3Id: $t3Id }) { title stations { title } } }'

index="$(query '{"query":"{ lines { t3Id title } }"}')"
jq -e '(.errors // []) | length == 0' <<<"$index" >/dev/null || die "line list failed: $(jq -r '.errors[0].message' <<<"$index")"

tmp="$(mktemp "$(dirname "$output")/.topology.XXXXXX")"
entries=()
while IFS= read -r t3id; do
  response="$(query "$(jq -n -c --arg q "$line_query" --arg id "$t3id" '{query: $q, variables: {t3Id: $id}}')")"
  jq -e '((.errors // []) | length == 0) and ((.data.line.stations | length) > 1)' <<<"$response" >/dev/null \
    || die "no stations for line t3Id $t3id: $(jq -r '.errors[0].message? // "empty response"' <<<"$response")"
  entries+=("$(jq -c '.data.line | {title, ring: (.title | IN("S41", "S42")), stations: [.stations[].title]}' <<<"$response")")
done < <(jq -r '.data.lines | sort_by(.title | ltrimstr("S") | tonumber)[] | .t3Id' <<<"$index")

printf '%s\n' "${entries[@]}" | jq -s '.' >"$tmp"
mv "$tmp" "$output"
echo "wrote ${#entries[@]} lines to $output"
