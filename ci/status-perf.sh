#!/bin/bash
#
# drop!: time "git status" in a worktree of 50000 files: main, and this
# branch with core.useChangeTime off and on, with and without the
# FSCache. The variants take turns in each round. Then measure what the
# setting costs once, after a change of the attributes of all files.
# Not part of Git.
#
ws=$(cygpath -u "$GITHUB_WORKSPACE")
NEW="$ws/git.exe"
OLD="$ws/main-build/git.exe"
root=$(cygpath -u "$RUNNER_TEMP")/perf
rounds=${1:-21}
rm -rf "$root" && mkdir -p "$root/home" "$root/repo" && cd "$root/repo" ||
exit 1
export HOME="$root/home" GIT_CONFIG_NOSYSTEM=1
unset GIT_TEST_FSCACHE

"$OLD" version && "$NEW" version &&
"$NEW" -c init.defaultBranch=main init -q &&
"$NEW" config maintenance.auto false &&
"$NEW" config gc.auto 0 || exit 1
d=0
while test $d -lt 400
do
	printf -v dir 'd%04d' $d
	mkdir "$dir" || exit 1
	f=0
	while test $f -lt 125
	do
		echo "$d $f" >"$dir/f$f.txt"
		f=$((f + 1))
	done
	d=$((d + 1))
done
"$NEW" -c core.fscache=true add . &&
"$NEW" -c core.fscache=true -c user.name=t -c user.email=t@example.com \
	commit -qm files || exit 1
echo "files in the index: $("$NEW" ls-files | wc -l)"

# prints the time "git status" takes, in ms
run () {
	local v=${1%,*} f=${1#*,} s e rc
	case $v in
	main) set -- "$OLD" -c core.fscache=$f;;
	off) set -- "$NEW" -c core.fscache=$f;;
	on) set -- "$NEW" -c core.fscache=$f -c core.useChangeTime=true;;
	esac
	s=${EPOCHREALTIME//[!0-9]/}
	"$@" status --porcelain >"$root/out.txt" 2>&1
	rc=$?
	e=${EPOCHREALTIME//[!0-9]/}
	if test $rc != 0 || test -s "$root/out.txt"
	then
		echo "unexpected: $1, core.fscache=$f, exit code $rc" >&2
		head -n 5 "$root/out.txt" >&2
	fi
	echo $(( (e - s) / 1000 ))
}

variants="main,true main,false off,true off,false on,true on,false"
for w in 1 2
do
	for v in $variants; do run $v >/dev/null; done
done
for r in $(seq 1 $rounds)
do
	for v in $variants
	do
		run $v >>"$root/${v%,*}-fscache-${v#*,}.txt"
	done
done
echo "git status, median and minimum of $rounds rounds, in ms:"
for v in $variants
do
	sort -n "$root/${v%,*}-fscache-${v#*,}.txt" >"$root/sorted.txt"
	printf '  %-4s core.fscache=%-5s median %5d, minimum %5d\n' \
		${v%,*} ${v#*,} \
		$(sed -n "$(( (rounds + 1) / 2 ))p" "$root/sorted.txt") \
		$(head -n 1 "$root/sorted.txt")
done

# change the ChangeTime of all files, but not their contents or times
MSYS2_ARG_CONV_EXCL='*' attrib.exe +R '*.txt' /S >/dev/null &&
MSYS2_ARG_CONV_EXCL='*' attrib.exe -R '*.txt' /S >/dev/null || exit 1
"$NEW" ls-files --debug | grep ctime >"$root/ctime-0.txt"
step () {
	local t=$(run $2)
	"$NEW" ls-files --debug | grep ctime >"$root/ctime-$1.txt"
	printf '  %-40s %6d ms, index entries with a new ctime: %d\n' \
		"$3" $t \
		$(paste -d'|' "$root/ctime-$(($1 - 1)).txt" "$root/ctime-$1.txt" |
		  grep -vc '^\(.*\)|\1$')
}
echo "after a change of the attributes of all files, with the FSCache:"
step 1 main,true "main"
step 2 off,true "setting off"
step 3 on,true "setting on, first run"
step 4 on,true "setting on, second run"
step 5 off,true "setting off, first run after it was on"
step 6 off,true "setting off, second run"
step 7 main,true "main"
