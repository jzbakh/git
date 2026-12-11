#!/bin/sh
#
# drop!: run t1092 several times, one after the other, as the win+Meson
# test jobs run their slices, and report how many runs passed. Not part
# of Git.
#
. "$1"/GIT-BUILD-OPTIONS
. ${0%/*}/lib.sh
set +e
# --num-processes 1: repeats of one test must not run at the same time,
# as they would share its trash directory
meson test -C "$1" --no-rebuild --print-errorlogs --num-processes 1 \
	--test-args="$GIT_TEST_OPTS" --repeat "$2" \
	t1092-sparse-checkout-compatibility >t1092.log 2>&1
rc=$?
grep -E "t1092-sparse-checkout-compatibility +(OK|FAIL|TIMEOUT)|^Ok:|^Fail:|^Timeout:" t1092.log
echo "failed subtests:"
grep -E "^not ok " t1092.log | sort | uniq -c
# the trace of the first failed subtest, if any
sed -n '/^expecting success of 1092\.[0-9]*/{h;d};H;/^not ok /{x;p;q}' t1092.log | tail -n 80
echo "meson test exited with $rc"
cp t1092.log "$RUNNER_TEMP/t1092.log"
exit 0
