#!/bin/sh
#
# drop!: build Git with a wrong ctime rule in one code path, to check
# that t0010 notices it. Not part of Git.
#
set -e
# replace FROM by TO in FILE, which must contain FROM exactly once
subst () {
	file=$1 from=$2 to=$3
	test "$(grep -c -F "$from" "$file")" = 1 || {
		echo "::error::'$from' is not in $file exactly once"
		exit 1
	}
	FROM="$from" TO="$to" perl -pi -e 's/\Q$ENV{FROM}\E/$ENV{TO}/' "$file"
}
case "$1" in
"as is"|"as is, GIT_TEST_FSCACHE=1")
	;;
"on by default, GIT_TEST_FSCACHE=1")
	subst compat/mingw.c "int core_use_change_time;" \
		"int core_use_change_time = 1;"
	subst compat/mingw.c "	adjust_symlink_flags();" \
		"	adjust_symlink_flags(); expose_placeholders(1);"
	;;
"FSCache ignores the setting"|"FSCache ignores the setting, old test")
	subst compat/win32/fscache.c \
		"filetimes_to_ctim(&(fdata->ChangeTime), &(fdata->CreationTime)," \
		"filetimes_to_ctim(&(fdata->CreationTime), &(fdata->CreationTime),"
	;;
"FSCache ignores LastWriteTime")
	subst compat/win32/fscache.c \
		"&(fdata->LastWriteTime), fdata->FileAttributes," \
		"&(fdata->CreationTime), fdata->FileAttributes,"
	;;
"lstat() ignores the setting")
	subst compat/mingw.c \
		"filetimes_to_ctim(&(fdata.ChangeTime), &(fdata.CreationTime)," \
		"filetimes_to_ctim(&(fdata.CreationTime), &(fdata.CreationTime),"
	;;
"lstat() ignores LastWriteTime")
	subst compat/mingw.c \
		"&(fdata.LastWriteTime), fdata.FileAttributes," \
		"&(fdata.CreationTime), fdata.FileAttributes,"
	;;
*)
	echo "::error::unknown variant '$1'"
	exit 1
	;;
esac
case "$1" in
*"old test")
	cp ci/t0010-old.sh t/t0010-racy-git.sh
	;;
esac
git diff --stat
git diff
