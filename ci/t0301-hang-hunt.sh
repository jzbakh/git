#!/bin/sh
#
# drop!: hunt for the hang of t0301-credential-cache.sh on Windows.
#
# usage: ci/t0301-hang-hunt.sh [<loops> [<minutes> [<stall-seconds>]]]
#
# Run t0301-credential-cache.sh over and over, in <loops> parallel loops
# (9 by default), for <minutes> minutes (45 by default), from the top of
# a built worktree, with the options of the Windows CI jobs. The loops
# take turns with three clients: loops 1, 4, 7... use the client as it
# was before the fix (GIT_TEST_CC_OLD_CLIENT=1), loops 2, 5, 8... the
# fixed client, and loops 3, 6, 9... the fixed client without its wait
# in select(), that is, with only the empty line at the end of the
# request (GIT_TEST_CC_NO_WAIT=1). Every git process writes its Trace2
# events into a directory of its iteration.
#
# GIT_TEST_CC_WATCHDOG (90 seconds unless set) arms the watchdog of
# builtin/credential-cache-debug.h: when an exchange between the client
# and the daemon is still not over after that long (half as long in the
# daemon), it records the state of the socket, then cancels the blocked
# read so that the test goes on.
#
# When a loop has made no progress for <stall-seconds> (30 by default, so
# before either watchdog fires), record the running processes and, if
# cdb.exe is installed, the stacks of the git processes of the iteration
# that have not exited. If the loop still makes no progress after
# $HANG_HUNT_KILL_AFTER seconds (300 by default), kill those processes.
#
# The results go to hang-hunt/ at the top of the worktree:
#
#   system.txt        the system, the build, the tools found
#   iterations.txt    one line per iteration
#   stalls.txt        the stalls, and the processes killed
#   summary.txt       the totals per client, then the iterations kept
#   iter-<loop>-<n>/  an iteration that failed, stalled or left processes
#                     behind, or in which a watchdog fired: the Trace2
#                     files of the git processes that talked to the daemon
#                     or did not exit (tr2/), their events in the order of
#                     time (events.txt), the output of the test (out.txt),
#                     and the processes and stacks when it stalled. Of an
#                     iteration in which the fixed client only waited for
#                     more than a second, only events.txt is kept.

loops=${1:-9}
minutes=${2:-45}
stall=${3:-30}
kill_after=${HANG_HUNT_KILL_AFTER:-300}
: "${GIT_TEST_CC_WATCHDOG:=90}"
export GIT_TEST_CC_WATCHDOG

top=$(pwd)
results="$top/hang-hunt"
if ! test -f "$top/t/t0301-credential-cache.sh" ||
   ! { test -x "$top/git" || test -x "$top/git.exe"; }
then
	echo "error: run this from the top of a built worktree" >&2
	exit 1
fi
rm -rf "$results"
mkdir -p "$results" || exit 1
: >"$results/iterations.txt"
: >"$results/stalls.txt"

case "$(uname -s)" in
MINGW*|MSYS*)
	windows=t
	sort=/usr/bin/sort # not the one of Windows
	;;
*)
	windows=
	sort=sort
	;;
esac

# the options of the Windows jobs in ci/lib.sh, without the markup
opts="--verbose-log -x --no-chain-lint --no-bin-wrappers"

now () {
	date +%s
}

stamp () {
	date -u +%H:%M:%S
}

say () {
	echo "$(stamp) $*" >>"$results/stalls.txt"
	echo "$(stamp) $*"
}

# a path that git.exe and powershell.exe understand
native_path () {
	if test -n "$windows"
	then
		(cd "$1" && pwd -W)
	else
		echo "$1"
	fi
}

test_out () {
	echo "$top/t/test-results/t0301-credential-cache.stress-$1.out"
}

# The pid of the git process that wrote a Trace2 file: the name of the
# file is the last part of the session id of the process, which ends in
# "-P<pid in hex>", then ".<n>" if that name was taken already.
file_pid () {
	hex=$(echo "${1##*/}" |
	      sed -n 's/.*-P\([0-9a-f][0-9a-f]*\)\(\.[0-9]*\)*$/\1/p')
	test -n "$hex" && echo $((0x$hex))
}

# The events of a Trace2 file that matter here, one per line, as
# "<time> <pid> <what>": the command line, the cc-debug data as
# <key>=<value>, and the end as exit=<code> or signal=<number>.
compact () {
	p=$(file_pid "$1")
	e='^{"event":"'
	t='",.*"time":"[^T]*T\([^"]*\)Z".*'
	k='"category":"cc-debug","key":"\([^"]*\)","value":"\([^"]*\)"'
	sed -n -e "s/${e}start$t\"argv\":\[\(.*\)\]}/\1 $p start \2/p" \
		-e "s/${e}data$t$k}/\1 $p \2=\3/p" \
		-e "s/${e}exit$t\"code\":\([-0-9]*\)}/\1 $p exit=\2/p" \
		-e "s/${e}signal$t\"signo\":\([0-9]*\)}/\1 $p signal=\2/p" \
		"$1"
}

# The git processes of an iteration that have not exited, according to
# their Trace2 files, as "<pid> <file>".
live_processes () {
	for f in "$1"/tr2/*
	do
		test -f "$f" || continue
		grep -q '^{"event":"\(exit\|atexit\|signal\)"' "$f" && continue
		p=$(file_pid "$f") && echo "$p ${f##*/}"
	done
}

count_events () {
	cat "$1"/tr2/* 2>/dev/null | grep -c "\"key\":\"$2\""
}

if test -n "$windows"
then
	powershell=powershell.exe
	command -v $powershell >/dev/null ||
	powershell=/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe

	cdb=
	for c in "/c/Program Files (x86)" "/c/Program Files"
	do
		c="$c/Windows Kits/10/Debuggers/x64/cdb.exe"
		test -f "$c" && cdb=$c && break
	done

	cat >"$results/system.ps1" <<-\EOF
	$os = Get-CimInstance Win32_OperatingSystem
	'{0}, version {1}' -f $os.Caption, $os.Version
	$key = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
	$cv = Get-ItemProperty $key
	'build {0}.{1}' -f $cv.CurrentBuild, $cv.UBR
	'processors: {0}' -f [Environment]::ProcessorCount
	$files = 'drivers\afunix.sys', 'drivers\afd.sys', 'mswsock.dll',
	  'ws2_32.dll', 'ucrtbase.dll'
	foreach ($f in $files) {
	  $v = (Get-Item "$env:SystemRoot\System32\$f").VersionInfo
	  '{0}: {1}.{2}.{3}.{4}' -f $f, $v.FileMajorPart, $v.FileMinorPart,
	    $v.FileBuildPart, $v.FilePrivatePart
	}
	EOF

	cat >"$results/processes.ps1" <<-\EOF
	Get-CimInstance Win32_Process | Sort-Object ProcessId | ForEach-Object {
	  $created = ''
	  if ($_.CreationDate) {
	    $created = $_.CreationDate.ToString('HH:mm:ss.fff')
	  }
	  '{0,6} {1,6} {2,12} {3,-24} {4}' -f $_.ProcessId, $_.ParentProcessId,
	    $created, $_.Name, $_.CommandLine
	}
	Get-Process -Name git -ErrorAction SilentlyContinue | ForEach-Object {
	  ''
	  'threads of git.exe {0}, started {1}' -f $_.Id,
	    $_.StartTime.ToString('HH:mm:ss.fff')
	  $_.Threads | ForEach-Object {
	    $reason = '-'
	    try { $reason = $_.WaitReason } catch { }
	    '{0,6} {1,-12} {2}' -f $_.Id, $_.ThreadState, $reason
	  }
	}
	EOF
fi

run_ps1 () {
	"$powershell" -NoProfile -NonInteractive -ExecutionPolicy Bypass \
		-File "$(native_path "$results")/$1"
}

pid_is_git () {
	if test -n "$windows"
	then
		tasklist //FI "PID eq $1" //NH 2>/dev/null |
		grep -qi '^git\.exe'
	else
		ps -o comm= -p "$1" 2>/dev/null | grep -q '^git'
	fi
}

# kill a git process, if that pid is still the one of a git process
kill_git () {
	pid_is_git "$1" || return 0
	say "$3: killing git $1 ($2)"
	if test -n "$windows"
	then
		taskkill //F //PID "$1" >/dev/null 2>&1
	else
		kill -9 "$1" 2>/dev/null
	fi
}

list_processes () {
	if test -n "$windows"
	then
		run_ps1 processes.ps1
	else
		ps -eo pid,ppid,lstart,stat,wchan:24,args
	fi
}

# The stacks of the threads of a process: attach without stopping the
# process for good (-pv), then detach. Give up after two minutes.
run_cdb () {
	MSYS2_ARG_CONV_EXCL='*' "$cdb" -pv -p "$1" \
		-c '.symfix c:\symcache;.reload;~*kn;qd' \
		</dev/null >"$2" 2>&1 &
	c=$!
	t=0
	while kill -0 $c 2>/dev/null
	do
		if test $t -ge 120
		then
			echo "cdb did not finish in $t seconds" >>"$2"
			w=$(cat /proc/$c/winpid 2>/dev/null) &&
			taskkill //F //PID "$w" >/dev/null 2>&1
			kill -9 $c 2>/dev/null
			break
		fi
		sleep 1
		t=$(($t + 1))
	done
	wait $c 2>/dev/null
}

# Record what a stalled iteration is doing (in the background). The
# names of the files end in the time when the loop stopped making
# progress, in case it stalls again later in the same iteration.
on_stall () {
	l=$1 it=$2 s=$4
	say "loop $l: no progress for $3 seconds in ${it##*/}"
	tail -n 60 "$(test_out $l)" >"$it/out-at-stall.$s.txt" 2>&1
	live_processes "$it" >"$it/live-at-stall.$s.txt"
	list_processes >"$it/processes.$s.txt" 2>&1
	if test -n "$windows" && test -n "$cdb"
	then
		while read pid file
		do
			pid_is_git $pid && run_cdb $pid "$it/stack-$pid.$s.txt"
		done <"$it/live-at-stall.$s.txt"
	fi
	say "loop $l: recorded the processes of ${it##*/}"
}

kill_iteration () {
	l=$1 it=$2 s=$3
	live_processes "$it" >"$it/live-at-kill.$s.txt"
	test -s "$it/live-at-kill.$s.txt" ||
	say "loop $l: no git process of ${it##*/} is left to kill"
	while read pid file
	do
		echo $pid >>"$it/killed-pids"
		kill_git $pid "$file" "loop $l, still no progress"
	done <"$it/live-at-kill.$s.txt"
}

# Called at the end of each iteration, in the loop: record how it went,
# and keep what tells more about a problem.
finish_iteration () {
	# the git processes that did not exit by themselves...
	live_processes "$it" >"$it/live.txt"
	# ... and of those, the ones that this script has not killed yet
	while read pid file
	do
		grep -qx $pid "$it/killed-pids" 2>/dev/null ||
		echo "$pid $file"
	done <"$it/live.txt" >"$it/leftover.txt"

	# Kill them first: a daemon left behind would keep the trash
	# directory busy, and on Windows, the Trace2 file of a process can
	# be neither moved nor deleted while the process is running.
	if test -s "$it/leftover.txt"
	then
		while read pid file
		do
			kill_git $pid "$file" "loop $loop, ${it##*/} is over"
		done <"$it/leftover.txt"
		sleep 2
	fi

	ops=$(count_events "$it" client/action)
	cw=$(count_events "$it" client/watchdog-step)
	dw=$(count_events "$it" daemon/watchdog-step)
	wt=$(count_events "$it" client/wait-timeout)
	live=$(grep -c . "$it/live.txt")
	left=$(grep -c . "$it/leftover.txt")
	st=$(ls "$it" | grep -c '^stalled\.')
	kl=$(ls "$it" | grep -c '^killed\.')
	echo "loop=$loop iter=$n old=$old nowait=$nowait rc=$rc" \
	     "secs=$secs ops=$ops" \
	     "client-watchdog=$cw daemon-watchdog=$dw wait-timeouts=$wt" \
	     "live=$live leftover=$left stalled=$st killed=$kl" \
		>>"$results/iterations.txt"

	if test $rc != 0 || test $cw != 0 || test $dw != 0 ||
	   test $live != 0 || test $st != 0
	then
		keep=all
	elif test $wt != 0
	then
		keep=events
	else
		rm -rf "$it"
		return
	fi

	# keep the Trace2 files of the processes that talked to the daemon
	# and of those that did not exit
	live_files=" $(cut -d' ' -f2 "$it/live.txt" | tr '\n' ' ') "
	grep -L '"category":"cc-debug"' "$it"/tr2/* 2>/dev/null |
	while read f
	do
		case "$live_files" in
		*" ${f##*/} "*) ;;
		*) echo "$f" ;;
		esac
	done >"$it/unwanted"
	(IFS='
' && set -f && rm -f $(cat "$it/unwanted"))
	rm -f "$it/unwanted"
	for f in "$it"/tr2/*
	do
		test -f "$f" && compact "$f"
	done | $sort >"$it/events.txt"
	if test $keep = all
	then
		cp "$(test_out $loop)" "$it/out.txt"
	else
		rm -rf "$it/tr2"
	fi
}

run_loop () {
	loop=$1
	old=$(($loop % 3 == 1))
	nowait=$(($loop % 3 == 0))
	n=0
	cd "$top/t" || exit 1
	while test $(now) -lt $deadline
	do
		n=$(($n + 1))
		it="$results/iter-$loop-$n"
		mkdir -p "$it/tr2" || exit 1
		echo $n >"$results/.iter-$loop"
		start=$(now)
		GIT_TEST_CC_OLD_CLIENT=$old GIT_TEST_CC_NO_WAIT=$nowait \
		GIT_TRACE2_EVENT="$(native_path "$it/tr2")" \
		GIT_TEST_STRESS_STARTED="done" GIT_TEST_STRESS_JOB_NR=$loop \
			sh ./t0301-credential-cache.sh $opts >"$it/tap.txt" 2>&1
		rc=$?
		secs=$(($(now) - $start))
		finish_iteration
	done
}

# whether a loop has made progress since the last look, and if not, for
# how long
check_loop () {
	l=$1
	n=$(cat "$results/.iter-$l" 2>/dev/null) || return 0
	it="$results/iter-$l-$n"
	key="$n:$(wc -c 2>/dev/null <"$(test_out $l)")"
	if test "$key" != "$(cat "$results/.key-$l" 2>/dev/null)"
	then
		echo "$key" >"$results/.key-$l"
		now >"$results/.since-$l"
		return 0
	fi
	test -d "$it" || return 0
	since=$(cat "$results/.since-$l")
	idle=$(($(now) - $since))
	if test $idle -ge $kill_after && ! test -f "$it/killed.$since"
	then
		: >"$it/killed.$since"
		kill_iteration $l "$it" $since
	elif test $idle -ge $stall && ! test -f "$it/stalled.$since"
	then
		: >"$it/stalled.$since"
		on_stall $l "$it" $idle $since &
	fi
}

summarize () {
	for variant in 1:0 0:0 0:1
	do
		old=${variant%:*}
		nowait=${variant#*:}
		case $variant in
		1:0) echo "== the old client (GIT_TEST_CC_OLD_CLIENT=1)" ;;
		0:0) echo "== the fixed client" ;;
		0:1) echo "== the empty line only (GIT_TEST_CC_NO_WAIT=1)" ;;
		esac
		n=0 failed=0 ops=0 cwi=0 cwn=0 dwi=0 dwn=0 wti=0 wtn=0
		lvi=0 lfi=0 sti=0 kli=0
		while read line
		do
			eval "$(echo "$line" |
				sed -e 's/-/_/g' -e 's/\([a-z_]*\)=/v_\1=/g')"
			test $v_old = $old || continue
			test $v_nowait = $nowait || continue
			n=$(($n + 1))
			test $v_rc = 0 || failed=$(($failed + 1))
			ops=$(($ops + $v_ops))
			test $v_client_watchdog = 0 || cwi=$(($cwi + 1))
			cwn=$(($cwn + $v_client_watchdog))
			test $v_daemon_watchdog = 0 || dwi=$(($dwi + 1))
			dwn=$(($dwn + $v_daemon_watchdog))
			test $v_wait_timeouts = 0 || wti=$(($wti + 1))
			wtn=$(($wtn + $v_wait_timeouts))
			test $v_live = 0 || lvi=$(($lvi + 1))
			test $v_leftover = 0 || lfi=$(($lfi + 1))
			test $v_stalled = 0 || sti=$(($sti + 1))
			test $v_killed = 0 || kli=$(($kli + 1))
		done <"$results/iterations.txt"
		echo "iterations: $n, failed: $failed, client calls: $ops"
		echo "iterations in which..."
		echo "  the client's watchdog fired: $cwi ($cwn times)"
		echo "  the daemon's watchdog fired: $dwi ($dwn times)"
		echo "  the client waited more than 1 second: $wti ($wtn times)"
		echo "  no progress was made for a while: $sti"
		echo "  this script had to kill git: $kli"
		echo "  git did not exit by itself: $lvi (left running: $lfi)"
		echo
	done

	# one line per iteration kept, with the steps in which the
	# watchdogs found the client and the daemon, so that all of them
	# fit in the log of the job
	echo "== the iterations kept"
	for it in "$results"/iter-*
	do
		test -d "$it" || continue
		l=${it##*/iter-}
		n=${l#*-}
		l=${l%%-*}
		line=$(grep "^loop=$l iter=$n " "$results/iterations.txt")
		steps=$(grep -o '[a-z]*/watchdog-step=[0-9]*' \
				"$it/events.txt" 2>/dev/null |
			$sort | uniq -c | tr -s ' ' | tr '\n' ' ')
		echo "${it##*/}: ${line#loop=* iter=* } | $steps"
	done
	echo

	for it in "$results"/iter-*
	do
		test -d "$it" || continue
		l=${it##*/iter-}
		n=${l#*-}
		l=${l%%-*}
		line=$(grep "^loop=$l iter=$n " "$results/iterations.txt")
		echo "==== ${it##*/}: $line"
		grep '^not ok' "$it/tap.txt" 2>/dev/null
		test -f "$it/events.txt" || continue
		# the events of the git processes that had trouble
		pids=$({
			grep 'watchdog\|wait-timeout' "$it/events.txt" |
			cut -d' ' -f2
			cut -d' ' -f1 "$it/live.txt" 2>/dev/null
		} | $sort -nu)
		for p in $pids
		do
			echo "-- git $p"
			grep "^[^ ]* $p " "$it/events.txt" >"$results/.events"
			e=$(grep -c . "$results/.events")
			if test $e -le 60
			then
				cat "$results/.events"
			else
				head -n 30 "$results/.events"
				echo "... ($(($e - 60)) more in events.txt)"
				tail -n 30 "$results/.events"
			fi
		done
	done
}

{
	echo "$(date -u): $loops loops of t0301 for $minutes minutes," \
	     "stall after $stall seconds, kill after $kill_after seconds," \
	     "GIT_TEST_CC_WATCHDOG=$GIT_TEST_CC_WATCHDOG"
	uname -a
	"$top/git" version --build-options
	if test -n "$windows"
	then
		cmd //c ver
		run_ps1 system.ps1
		echo "powershell: $(command -v "$powershell")"
		echo "tasklist: $(command -v tasklist)"
		echo "taskkill: $(command -v taskkill)"
		echo "cdb: ${cdb:-not found}"
	fi
} >"$results/system.txt" 2>&1
cat "$results/system.txt"

deadline=$(($(now) + 60 * $minutes))
give_up=$(($deadline + 900))
pids=
loop=1
while test $loop -le $loops
do
	run_loop $loop &
	pids="$pids $!"
	loop=$(($loop + 1))
done

# watch the loops until they are all done
last_report=$(now)
while :
do
	running=0
	for pid in $pids
	do
		kill -0 $pid 2>/dev/null && running=$(($running + 1))
	done
	test $running = 0 && break
	if test $(now) -ge $give_up
	then
		say "giving up on the $running loops still running"
		break
	fi
	sleep 10

	l=1
	while test $l -le $loops
	do
		check_loop $l
		l=$(($l + 1))
	done

	if test $(($(now) - $last_report)) -ge 60
	then
		last_report=$(now)
		done_nr=$(grep -c . "$results/iterations.txt")
		failed_nr=$(grep -c ' rc=[1-9]' "$results/iterations.txt")
		stalls_nr=$(grep -c ': no progress for' "$results/stalls.txt")
		echo "$(stamp) $running loops running, $done_nr iterations" \
		     "done, $failed_nr failed, $stalls_nr stalls"
	fi
done
test $running = 0 && wait

summarize >"$results/summary.txt" 2>&1
rm -f "$results"/.iter-* "$results"/.key-* "$results"/.since-* \
	"$results"/.events
head -n 600 "$results/summary.txt"
