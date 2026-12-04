#!/usr/bin/env bash
set -euo pipefail

revision=$1
shift
if [[ ! "$revision" =~ ^[0-9a-f]{40}$ || ! "$GH_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || "$#" -eq 0 ]]; then
  echo "::error::Expected a checkout SHA, repository, and artifact paths."
  exit 1
fi
evidence=$(mktemp -d)
bundles=$evidence/attestations.jsonl
trap 'rm -f -- "$bundles"; rmdir "$evidence"' EXIT
predicate_type=https://github.com/tylerbutler/slate/attestations/source-checkout/v1
for file in "$@"; do
  digest=$(sha256sum "$file")
  digest=${digest%% *}
  gh api --paginate --method GET "repos/$GH_REPO/attestations/sha256:$digest" \
    -f per_page=100 -f predicate_type="$predicate_type" \
    --jq '.attestations[].bundle | tojson' > "$bundles"
  verified=$(gh attestation verify "$file" --repo "$GH_REPO" \
    --bundle "$bundles" \
    --signer-workflow "$GH_REPO/.github/workflows/ci.yml" \
    --predicate-type "$predicate_type" \
    --format json --jq "any(.[]; .verificationResult.statement.predicate.repository == \"$GH_REPO\" and .verificationResult.statement.predicate.revision == \"$revision\")")
  if [[ "$verified" != true ]]; then
    echo "::error::Artifact attestation does not match the approved checkout: $file"
    exit 1
  fi
done
