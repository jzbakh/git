#!/bin/sh
#
# drop!: run one test slice as ci/run-test-slice.sh does (or the test
# scripts listed in $WATCH_TESTS_FILE), but if it is still running after
# $3 minutes, show which test scripts have not
# finished, the end of their output, and the running processes.
#

. ${0%/*}/lib.sh

set +x
if test -n "$WATCH_TESTS_FILE"
then
	# the same list of test scripts in every tree (the file may have
	# CRLF line endings: "git archive" honors core.autocrlf)
	TESTS=$(tr -d '\r' <"$WATCH_TESTS_FILE")
else
	TESTS=$(cd t && ./helper/test-tool path-utils slice-tests "$1" "$2" t[0-9]*.sh)
fi
echo "running $(echo "$TESTS" | wc -l) test scripts"
limit=$(($3 * 60))

make --quiet -C t T="$(echo "$TESTS" | tr '\n' ' ')" >slice.out 2>&1 &
pid=$!
elapsed=0
while kill -0 $pid 2>/dev/null && test $elapsed -lt $limit
do
	sleep 30
	elapsed=$(($elapsed + 30))
	echo "$(date -u +%H:%M:%S) running, $(ls t/test-results/*.exit 2>/dev/null | wc -l) of $(echo "$TESTS" | wc -l) scripts finished"
done

if kill -0 $pid 2>/dev/null
then
	echo "::error::still running after $3 minutes"
	for t in $TESTS
	do
		b=${t%.sh}
		if test -f t/test-results/$b.out && ! test -f t/test-results/$b.exit
		then
			echo "::group::$b has not finished: end of its output"
			tail -n 80 t/test-results/$b.out
			echo "::endgroup::"
		fi
	done
	echo "::group::processes"
	ps -W
	echo "::endgroup::"
	echo "::group::output of make so far"
	cat slice.out
	echo "::endgroup::"
	exit 1
fi

rc=0
wait $pid || rc=$?
cat slice.out
echo "make exited with $rc after about $elapsed seconds"
exit $rc
