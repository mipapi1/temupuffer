#!/usr/bin/env bash
# Post-deployment checks against the cluster, from my Mac (the console's load balancer only lets
# my IP in). Like turbopuffer's sanity.sh:
#
#   TEMUPUFFER_URL=http://<console-ip>/api TEMUPUFFER_API_KEY=<key> scripts/sanity.sh
set -euo pipefail
url=${TEMUPUFFER_URL:?set TEMUPUFFER_URL, e.g. http://<console-ip>/api}
key=${TEMUPUFFER_API_KEY:?set TEMUPUFFER_API_KEY to the key generate-secrets.py printed}
ns="sanity-$(date +%s)"
auth=(-H "Authorization: Bearer $key" -H "Content-Type: application/json")
fails=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1 (got $2, want $3)"; fails=$((fails + 1)); fi; }

code=$(curl -s -o /dev/null -w '%{http_code}' "$url/v1/namespaces")
check "no key is refused" "$code" 401
code=$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer wrong" "$url/v1/namespaces")
check "a wrong key is refused" "$code" 401

code=$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" -X POST "$url/v2/namespaces/$ns" -d '{
  "distance_metric": "cosine_distance",
  "upsert_rows": [{"id": 1, "vector": [1, 0], "title": "puffer"}, {"id": 2, "vector": [0, 1], "title": "fish"}],
  "schema": {"title": {"type": "string", "full_text_search": true}}}')
check "write 2 rows to $ns" "$code" 200

body=$(curl -s "${auth[@]}" -X POST "$url/v2/namespaces/$ns/query" \
  -d '{"rank_by": ["vector", "ANN", [1, 0.1]], "top_k": 1, "include_attributes": ["title"]}')
check "vector query finds the nearest row" "$(grep -o '"title": *"[a-z]*"' <<<"$body" | head -1 | tr -d ' ')" '"title":"puffer"'

body=$(curl -s "${auth[@]}" -X POST "$url/v2/namespaces/$ns/query" \
  -d '{"rank_by": ["title", "BM25", "fish"], "top_k": 1, "include_attributes": ["title"]}')
check "full-text query finds the row" "$(grep -o '"title": *"[a-z]*"' <<<"$body" | head -1 | tr -d ' ')" '"title":"fish"'

code=$(curl -s -o /dev/null -w '%{http_code}' "${auth[@]}" -X DELETE "$url/v2/namespaces/$ns")
check "delete $ns" "$code" 200

[ "$fails" = 0 ] && echo "All checks passed." || { echo "$fails check(s) failed."; exit 1; }
