#!/bin/sh
#
# drop!: run t0010 several times and check which of its tests fail.
# Not part of Git.
#
variant=$1 runs=$2
case "$variant" in
*GIT_TEST_FSCACHE=1*) export GIT_TEST_FSCACHE=1;;
esac
cd t || exit 1
caught=0 bad=
i=1
while test $i -le $runs
do
	sh t0010-racy-git.sh -v -x >t0010-$i.out 2>&1
	echo "run $i: exit $?, failed: [$(sed -n 's/^not ok \([0-9]*\) .*/\1/p' t0010-$i.out | tr '\n' ' ')]"
	fails=$(grep -c '^not ok ' t0010-$i.out)
	grep -q '^not ok 12 ' t0010-$i.out && caught=$(($caught + 1))
	case "$variant" in
	"as is"*|"on by default"*)
		test $fails = 0 || bad="$bad $i" ;;
	*"old test")
		;;
	*)
		grep -q '^not ok 12 ' t0010-$i.out || bad="$bad $i" ;;
	esac
	i=$(($i + 1))
done
echo "test 12 failed in $caught of $runs runs"
if test -n "$bad"
then
	echo "::error::unexpected results in runs$bad"
	for i in $bad
	do
		echo "::group::output of run $i"
		cat t0010-$i.out
		echo "::endgroup::"
	done
	exit 1
fi
