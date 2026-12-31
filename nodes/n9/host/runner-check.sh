#!/usr/bin/env bash
# GitHub assigns from a queue, not by run ID. A label match alone is insufficient.
set -euo pipefail
read -r repo id run sha check < "$2"
if [[ ! $check =~ ^[1-9][0-9]*$ || $CI_CHECK_RUN_ID != "$check" ||
      $GITHUB_REPOSITORY != "$repo" || $GITHUB_REPOSITORY_ID != "$id" ||
      $GITHUB_SHA != "$sha" || $GITHUB_WORKFLOW_SHA != "$sha" ||
      $GITHUB_REF != refs/heads/main || $GITHUB_EVENT_NAME != workflow_dispatch ||
      $GITHUB_WORKFLOW_REF != "$repo/.github/workflows/runner-pilot.yml@refs/heads/main" ||
      $GITHUB_JOB != "$1" || $GITHUB_RUN_ATTEMPT != 1 || $GITHUB_RUN_ID != "$run" ]]; then
  echo 'Refused: not the approved pilot job. Reconcile this dispatch before issuing another.' >&2
  exit 1
fi
