#!/usr/bin/env bash
set -euo pipefail
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
source "$script_dir/env.sh"
# An explicit list selects the CI gate. Preserve the original no-argument entry point.
if (( $# == 0 )); then set -- core persistence; fi
for package in "$@"; do
  case "$package" in
    core) package_dir=Packages/ErosCore ;;
    persistence) package_dir=Packages/ErosPersistence ;;
    networking) package_dir=Packages/ErosNetworking ;;
    session) package_dir=Packages/ErosSession ;;
    services) package_dir=Packages/ErosServices ;;
    f21) package_dir=Prototypes/F21ArchiveExtraction ;;
    *) echo 'Unknown package; choose core persistence networking session services f21' >&2; exit 64 ;;
  esac
  test_options=()
  if [[ "$package" == services ]]; then
    # Keep unrelated suites from starving the explicit gates in the reader concurrency tests.
    test_options+=(--no-parallel)
  fi
  swift test --package-path "$script_dir/../$package_dir" --force-resolved-versions --jobs "${EROS_TEST_JOBS:-4}" "${test_options[@]}"
done
