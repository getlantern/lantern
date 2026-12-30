#!/usr/bin/env bash

set -euo pipefail

# Run the release tooling tests.
# Shared by the release preflight and the ci-config PR check,
# so both always run the same list.

python3 -m pip install -r scripts/requirements.txt
python3 -m unittest \
  scripts/ci/version_test.py \
  scripts/ci/generate_update_metadata_test.py \
  scripts/ci/sign_android_update_test.py \
  scripts/ci/verify_release_alignment_test.py \
  scripts/ci/verify_update_service_test.py \
  scripts/ci/release_workflow_test.py \
  scripts/ci/upload_testflight_test.py \
  scripts/ci/gitlab_jq_test.py
