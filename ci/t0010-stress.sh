#!/bin/sh
#
# drop!: run t0010 N times without and with the FSCache, and report the
# failed runs. Not part of Git.
#
n=$1
cd t || exit 1
rc=0
for fsc in false true
do
	fail=0 i=1
	while test $i -le $n
	do
		if ! GIT_TEST_FSCACHE=$fsc sh t0010-racy-git.sh -v -x \
			>out-$fsc-$i.txt 2>&1
		then
			fail=$(($fail + 1))
			echo "GIT_TEST_FSCACHE=$fsc, run $i failed:" \
			     "$(grep '^not ok' out-$fsc-$i.txt | tr '\n' ';')"
		fi
		i=$(($i + 1))
	done
	echo "GIT_TEST_FSCACHE=$fsc: $(($n - $fail)) of $n runs passed"
	test $fail = 0 || rc=1
done
for f in out-*.txt
do
	grep -q '^not ok' "$f" || continue
	echo "::group::$f"
	cat "$f"
	echo "::endgroup::"
	break
done
exit $rc
