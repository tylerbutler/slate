#!/usr/bin/env bash
set -euo pipefail

revision=$1
shift
if [[ ! "$revision" =~ ^[0-9a-f]{40}$ || ! "$GH_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || "$#" -eq 0 ]]; then
  echo "::error::Expected a checkout SHA, repository, and artifact paths."
  exit 1
fi
for file in "$@"; do
  verified=$(gh attestation verify "$file" --repo "$GH_REPO" \
    --signer-workflow "$GH_REPO/.github/workflows/ci.yml" \
    --predicate-type https://github.com/tylerbutler/slate/attestations/source-checkout/v1 \
    --format json --jq "any(.[]; .verificationResult.statement.predicate.repository == \"$GH_REPO\" and .verificationResult.statement.predicate.revision == \"$revision\")")
  if [[ "$verified" != true ]]; then
    echo "::error::Artifact attestation does not match the approved checkout: $file"
    exit 1
  fi
done
