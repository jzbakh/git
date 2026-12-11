#!/bin/sh
#
# drop!: run t1092 several times, one after the other, as the win+Meson
# test jobs run their slices, and report each run. Not part of Git.
#
build=$1 n=$2
. "$build"/GIT-BUILD-OPTIONS
. ci/lib.sh
set +e
pass=0 fail=0 i=1
while test $i -le $n
do
	meson test -C "$build" --no-rebuild --num-processes 1 \
		--test-args="$GIT_TEST_OPTS" \
		t1092-sparse-checkout-compatibility >meson-$i.log 2>&1
	rc=$?
	out=$(find "$build" t -path '*test-results*' \
		-name 't1092-sparse-checkout-compatibility.out' 2>/dev/null |
		head -n 1)
	if test $rc = 0
	then
		pass=$(($pass + 1))
		echo "run $i: ok"
	else
		fail=$(($fail + 1))
		echo "run $i: FAILED: $(grep '^not ok ' "$out" | tr '\n' ';')"
		cp "$out" "$RUNNER_TEMP/t1092-run$i.out"
	fi
	i=$(($i + 1))
done
echo "t1092: $pass passed, $fail failed"
for f in "$RUNNER_TEMP"/t1092-run*.out
do
	test -f "$f" || continue
	echo "::group::first failed subtest of ${f##*/}"
	sed -n '/^expecting success of 1092\.[0-9]*/{h;d};H;/^not ok /{x;p;q}' \
		"$f" | tail -n 120
	echo "::endgroup::"
done
exit 0
