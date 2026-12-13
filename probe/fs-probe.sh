#!/bin/bash
#
# drop!: in a directory on some file system, check that this branch with
# core.useChangeTime off computes the same stat data as main, and that
# with the setting on the FSCache and lstat() agree, to the nanosecond;
# show what Git sees of a rewrite that keeps size and mtime.
# Not part of Git.
#
# usage: fs-probe.sh LABEL DIRECTORY
# FS_NEW, FS_OLD, FS_TT: git.exe of this branch and of main, test-tool
# FS_BIG: make the files 1 MB of identical data each
# FS_PRESEEDED: DIRECTORY/fscheck/repo exists and has the files
# FS_HOOK: command to run once the files are committed
#
fs=$1 root=$2/fscheck
NEW=$FS_NEW OLD=$FS_OLD TT=$FS_TT
export GIT_CONFIG_NOSYSTEM=1 HOME="$(cygpath -u "$RUNNER_TEMP")/fs-home"
# some file systems do not record owners
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
unset GIT_TEST_FSCACHE
mkdir -p "$HOME" || exit 1
fail=

note () {
	echo "UNEXPECTED: $*"
	fail="$fail; $*"
}

entry () {
	sed -n "/^$2\$/,/flags/p" "$1" | sed 1d | tr -s ' \t\n' ' '
}

refresh () {
	local git=$1 fsc=$2
	shift 2
	GIT_TEST_FSCACHE=$fsc "$git" -c core.useNanosec=true "$@" \
		update-index -q --really-refresh
}

same () {
	"$NEW" diff --no-index --quiet "$1" "$2"
}

show () {
	echo "-- $1"
	if test -n "$FS_ATTR"
	then
		"$FS_ATTR" f1 f2 f3 f4 2>&1 | sed 's/^/   exposed: /'
	fi
	if command -v fsutil >/dev/null 2>&1
	then
		MSYS2_ARG_CONV_EXCL='*' fsutil reparsepoint query f1 2>&1 |
		head -n 2 | sed 's/^/   f1: /'
	fi
}

mkfile () {
	echo "file $1" >f$1 &&
	if test -n "$FS_BIG"
	then
		"$TT" genrandom 3707 1048576 >>f$1
	fi
}

echo "== $fs ($2)"
"$OLD" version && "$NEW" version || exit 1
if test -n "$FS_PRESEEDED"
then
	cd "$root/repo" || exit 1
else
	rm -rf "$root" && mkdir -p "$root/repo" && cd "$root/repo" &&
	for i in 1 2 3 4; do mkfile $i || exit 1; done &&
	mkdir sub && echo sub >sub/f && : >empty || exit 1
fi
ls -la
show "before git init"
"$OLD" -c init.defaultBranch=main init -q . &&
"$OLD" config maintenance.auto false &&
show "before git add" &&
"$OLD" add f1 f2 f3 f4 sub empty &&
"$OLD" -c user.name=t -c user.email=t@example.com commit -qm files ||
{ echo "UNEXPECTED: $fs: setup failed"; exit 1; }
show "after commit"
if test -n "$FS_HOOK"
then
	eval "$FS_HOOK"
	show "after the hook"
fi
sleep 2
MSYS2_ARG_CONV_EXCL='*' attrib +R f1 &&
MSYS2_ARG_CONV_EXCL='*' attrib +R f2 &&
MSYS2_ARG_CONV_EXCL='*' attrib -R f2 &&
"$TT" chmtime =1700000000 f3 || note "$fs: metadata changes failed"
show "after metadata changes"
sleep 12

for fsc in false true
do
	refresh "$OLD" $fsc &&
	"$NEW" ls-files --debug >"$root/main-$fsc.txt" &&
	refresh "$NEW" $fsc &&
	"$NEW" ls-files --debug >"$root/off-$fsc.txt" ||
	note "$fs: refresh failed"
	if same "$root/main-$fsc.txt" "$root/off-$fsc.txt"
	then
		echo "setting off, FSCache $fsc: same stat data as main"
	else
		note "$fs: setting off, FSCache $fsc: not the stat data of main"
		"$NEW" diff --no-index "$root/main-$fsc.txt" \
			"$root/off-$fsc.txt" | head -n 40
	fi
done
if same "$root/main-false.txt" "$root/main-true.txt"
then
	echo "main: the FSCache and lstat() agree"
else
	echo "main: the FSCache and lstat() disagree"
	"$NEW" diff --no-index "$root/main-false.txt" "$root/main-true.txt" |
	head -n 40
fi

for fsc in true false
do
	refresh "$NEW" $fsc -c core.useChangeTime=true &&
	"$NEW" ls-files --debug >"$root/on-$fsc.txt" ||
	note "$fs: refresh failed"
done
if same "$root/on-true.txt" "$root/on-false.txt"
then
	echo "setting on: the FSCache and lstat() agree"
else
	note "$fs: setting on: the FSCache and lstat() disagree"
	"$NEW" diff --no-index "$root/on-true.txt" "$root/on-false.txt" |
	head -n 40
fi
for f in f1 f2 f3 f4
do
	echo "$f, setting off: $(entry "$root/off-true.txt" $f)"
	echo "$f, setting on:  $(entry "$root/on-true.txt" $f)"
done
# stable: a second look with the setting on must find nothing to do
for fsc in true false
do
	c=$(GIT_TEST_FSCACHE=$fsc "$NEW" -c core.useChangeTime=true \
		diff-files --name-only)
	echo "setting on, FSCache $fsc, stat-dirty files: [$c]"
	test -z "$c" || note "$fs: stat data not stable"
done

# a rewrite that keeps size and mtime, as in the issue
mt=$("$TT" chmtime --get f4) &&
sleep 2 &&
{ echo "FILE 4"; tail -c +8 f4; } >"$root/tmp4" && cat "$root/tmp4" >f4 &&
"$TT" chmtime =$mt f4 &&
sleep 12 || note "$fs: rewrite failed"
show "after the rewrite of f4"
for s in false true
do
	for fsc in false true
	do
		c=$(GIT_TEST_FSCACHE=$fsc "$NEW" \
			-c core.useChangeTime=$s status --porcelain f4)
		echo "rewrite of f4, setting $s, FSCache $fsc: [$c]"
	done
done
c=$("$OLD" status --porcelain f4)
echo "rewrite of f4, main: [$c]"

if test -n "$fail"
then
	echo "UNEXPECTED${fail}"
	exit 1
fi
echo "$fs: with the setting off, the same stat data as main; with it"
echo "on, the FSCache and lstat() agreed."
