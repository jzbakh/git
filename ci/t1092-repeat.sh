#!/bin/sh
#
# drop!: run t1092 several times, as the win+Meson test jobs run their
# slices, and report how many runs passed. Not part of Git.
#
. "$1"/GIT-BUILD-OPTIONS
. ${0%/*}/lib.sh
set +e
meson test -C "$1" --no-rebuild --print-errorlogs \
	--test-args="$GIT_TEST_OPTS" --repeat "$2" \
	t1092-sparse-checkout-compatibility >t1092.log 2>&1
rc=$?
grep -E "t1092-sparse-checkout-compatibility +(OK|FAIL|TIMEOUT)|^Ok:|^Fail:|^Timeout:|^not ok " t1092.log
echo "meson test exited with $rc"
cp t1092.log "$RUNNER_TEMP/t1092.log"
exit 0
