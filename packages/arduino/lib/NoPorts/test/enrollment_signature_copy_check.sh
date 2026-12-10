#!/bin/sh
# Fails unless the library's enrollment signature check is the C daemon's,
# with only its names changed, so the C daemon's unit tests cover both.
# Usage: enrollment_signature_copy_check.sh <C daemon file> <library file>
set -eu
sed -e 's|#include <\(atchops/[a-z_0-9]*\.h\)>|#include "\1"|' \
  -e 's|#include <sshnpd/enrollment_signature.h>|#include "noports/noports_enrollment_signature.h"|' \
  -e 's/enum enrollment_signature_result verify_enrollment_signature/enum noports_enrollment_signature noports_verify_enrollment_signature/' \
  -e 's/enum enrollment_signature_result/enum noports_enrollment_signature/g' \
  -e 's/ enrollment_signature_lookup_fn/ noports_enrollment_signature_lookup_fn/' \
  -e 's/ENROLLMENT_SIGNATURE_/NOPORTS_ENROLLMENT_SIGNATURE_/g' \
  -e 's/enum public_lookup_result/enum noports_lookup_result/' \
  -e 's/PUBLIC_LOOKUP_/NOPORTS_LOOKUP_/g' "$1" | diff - "$2"
