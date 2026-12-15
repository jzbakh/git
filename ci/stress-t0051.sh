#!/bin/sh
#
# Run slice 1 of 10 the way "win+VS test (0)" does, with copies of t0051
# running one after the other beside it, and report every copy for which
# prove did not see a passing test.
#

. ${0%/*}/lib.sh

# lib.sh turns on "set -e" and "set -x"; the loops below report failures
# themselves and would drown the log in trace lines.
set +ex

N=${STRESS_COPIES:-100}
name=t0051-windows-named-pipe

cd t || exit 1
TESTS=$(./helper/test-tool path-utils slice-tests 1 10 t[0-9]*.sh |
	grep -v "^$name" | tr '\n' ' ')
copies=
i=1
while test $i -le $N
do
	cp $name.sh $name-$i.sh || exit 1
	copies="$copies $name-$i.sh"
	i=$(($i + 1))
done
cd ..

# The copies share one pipe name, so they must not overlap: "seq" keeps
# them in one lane while everything else stays parallel.
rules="--rules='seq=$name-*' --rules='par=**'"
make --quiet -C t prove TEST_LINT= \
	GIT_PROVE_OPTS="$GIT_PROVE_OPTS $rules" \
	T="$copies $TESTS" >prove.log 2>&1 &
make_pid=$!

# A copy hangs for good if its pipe server starts more than a second
# late, so do not wait forever.
waited=0
hung=
while kill -0 $make_pid 2>/dev/null
do
	sleep 10
	waited=$(($waited + 10))
	if test $waited -ge ${STRESS_TIMEOUT:-2400} && test -z "$hung"
	then
		hung=t
		echo "=== still running after $waited seconds"
		echo "=== processes:"
		ps -ef
		tasklist | grep -i -E 'test-tool|git|sh\.exe|perl|tee|make'
		echo "=== copies without an exit file:"
		i=1
		while test $i -le $N
		do
			test -f t/test-results/$name-$i.exit ||
			echo "$name-$i"
			i=$(($i + 1))
		done
		echo "=== killing test-tool.exe to let prove go on"
		taskkill //F //IM test-tool.exe
	fi
	if test $waited -ge $((${STRESS_TIMEOUT:-2400} + 600))
	then
		echo "=== giving up on prove"
		break
	fi
done
if kill -0 $make_pid 2>/dev/null
then
	res=still-running
else
	wait $make_pid
	res=$?
fi

echo "=== prove.log"
cat prove.log
echo "=== end of prove.log; make returned $res${hung:+ (after the hang)}"

ok=0
bad=0
i=1
while test $i -le $N
do
	c=$name-$i
	line=$(grep -F "] $c.sh " prove.log)
	exit_file=$(cat t/test-results/$c.exit 2>/dev/null)
	out=t/test-results/$c.out
	out_ok=$(grep -c '^ok 1 ' "$out" 2>/dev/null)
	out_plan=$(grep -c '^1\.\.1$' "$out" 2>/dev/null)
	case "$line" in
	*" ok "*)
		ok=$(($ok + 1))
		;;
	*)
		bad=$(($bad + 1))
		echo "=== ANOMALY: $c"
		echo "prove: ${line:-<no line>}"
		grep -F -A2 "] $c.sh " prove.log | tail -n +2
		echo "exit file: ${exit_file:-<missing>}"
		echo "'ok 1' lines in .out: ${out_ok:-<no file>}," \
			"'1..1' lines: ${out_plan:-<no file>}"
		ls -l t/test-results/$c.* 2>&1
		echo "--- $out (at most 300 lines)"
		head -n 300 "$out" 2>&1
		echo "--- end of $out"
		;;
	esac
	i=$(($i + 1))
done
echo "=== SUMMARY: $N copies, $ok passed in prove, $bad anomalies;" \
	"make returned $res${hung:+ (after the hang)}"

test $bad = 0 && test "$res" = 0
