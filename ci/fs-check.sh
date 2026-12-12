#!/bin/bash
#
# drop!: on NTFS, ReFS, FAT32 and exFAT volumes and on an SMB share,
# check that this branch with core.useChangeTime off computes the same
# stat data as main, and that with the setting on the FSCache and
# lstat() agree, to the nanosecond; show what Git sees of a rewrite
# that keeps size and mtime; on NTFS and ReFS, run t0010 with this
# branch and with main. Not part of Git.
#
ws=$(cygpath -u "$GITHUB_WORKSPACE")
NEW="$ws/git.exe"
OLD="$ws/main-build/git.exe"
TT="$ws/t/helper/test-tool.exe"
export GIT_CONFIG_NOSYSTEM=1 HOME="$(cygpath -u "$RUNNER_TEMP")/fs-home"
unset GIT_TEST_FSCACHE
mkdir -p "$HOME" &&
# FAT32 and exFAT do not record owners
printf '[safe]\n\tdirectory = *\n' >"$HOME/.gitconfig" || exit 1
fail=

note () {
	echo "UNEXPECTED: $*"
	fail="$fail; $*"
}

# the index entry of $2 in the dump $1, on one line
entry () {
	sed -n "/^$2\$/,/flags/p" "$1" | sed 1d | tr -s ' \t\n' ' '
}

# refresh the index with full precision: <git> <FSCache> [<options>]
refresh () {
	local git=$1 fsc=$2
	shift 2
	GIT_TEST_FSCACHE=$fsc "$git" -c core.useNanosec=true "$@" \
		update-index -q --really-refresh
}

same () {
	"$NEW" diff --no-index --quiet "$1" "$2"
}

check_volume () {
	local d=$1 fs=$2 root=/$1/fscheck fsc s c mt
	echo "::group::$fs (/$d)"
	if ! test -d /$d/
	then
		note "$fs: no volume /$d"
		echo "::endgroup::"
		return
	fi
	rm -rf "$root" && mkdir -p "$root" && cd "$root" &&
	"$OLD" -c init.defaultBranch=main init -q repo && cd repo &&
	"$OLD" config maintenance.auto false &&
	for i in 1 2 3 4; do echo "file $i" >f$i; done &&
	mkdir sub && echo sub >sub/f && : >empty &&
	"$OLD" add . &&
	"$OLD" -c user.name=t -c user.email=t@example.com commit -qm files &&
	# Git compares ctime to the second by default
	sleep 2 &&
	# metadata-only changes: f1 made read-only, an attribute of f2 set
	# and cleared, the mtime of f3 set back
	MSYS2_ARG_CONV_EXCL='*' attrib +R f1 &&
	MSYS2_ARG_CONV_EXCL='*' attrib +R f2 &&
	MSYS2_ARG_CONV_EXCL='*' attrib -R f2 &&
	"$TT" chmtime =1700000000 f3 || {
		note "$fs: setup failed"
		echo "::endgroup::"
		return
	}
	# write the index later than any change, and let the SMB client's
	# caches expire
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
	same "$root/main-false.txt" "$root/main-true.txt" &&
	echo "main: the FSCache and lstat() agree" ||
	echo "main: the FSCache and lstat() disagree"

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

	# a rewrite that keeps size and mtime, as in the issue
	mt=$("$TT" chmtime --get f4) &&
	sleep 2 &&
	echo "FILE 4" >f4 && "$TT" chmtime =$mt f4 &&
	sleep 12 || note "$fs: rewrite failed"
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

	# t0010 with this branch and with main, in a trash directory there;
	# elsewhere the test suite trips over the missing owners
	case $fs in NTFS|ReFS) ;; *) cd "$ws"; echo "::endgroup::"; return;; esac
	for fsc in false true
	do
		(
			cd "$ws/t" &&
			GIT_TEST_FSCACHE=$fsc sh t0010-racy-git.sh \
				--root="/$d/t0010-new-$fsc" >"$root/new-$fsc.out" 2>&1
		)
		echo "t0010 of this branch, FSCache $fsc: exit $?;" \
		     $(grep -c '^ok' "$root/new-$fsc.out") ok, \
		     $(grep '^not ok' "$root/new-$fsc.out" | cut -c1-60)
		(
			cd "$ws/main-build/t" &&
			GIT_TEST_FSCACHE=$fsc sh t0010-racy-git.sh \
				--root="/$d/t0010-main-$fsc" >"$root/main-$fsc.out" 2>&1
		)
		echo "t0010 of main, FSCache $fsc: exit $?;" \
		     $(grep -c '^ok' "$root/main-$fsc.out") ok, \
		     $(grep '^not ok' "$root/main-$fsc.out" | cut -c1-60)
	done
	grep -q '^ok' "$root/new-false.out" || tail -n 20 "$root/new-false.out"
	cd "$ws"
	echo "::endgroup::"
}

"$OLD" version && "$NEW" version || exit 1
check_volume p NTFS
check_volume q ReFS
check_volume r FAT32
check_volume s exFAT
check_volume z SMB

if test -n "$fail"
then
	echo "UNEXPECTED${fail}"
	exit 1
fi
echo "With the setting off, this branch computed the same stat data as"
echo "main everywhere; with it on, the FSCache and lstat() agreed."
