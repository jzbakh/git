#!/bin/sh
#
# drop!: compare what the installed Git and this branch report for tracked
# files whose ACLs deny access, after the files were committed. Not part
# of Git.
#
NEW="$(cygpath -u "$GITHUB_WORKSPACE")/bin-wrappers/git"
OLD="/c/Program Files/Git/cmd/git.exe"
root="$(cygpath -u "$RUNNER_TEMP")/acl"
out="$root.out"
acl () {
	MSYS2_ARG_CONV_EXCL='*' icacls "$@" >/dev/null || echo "icacls $* failed"
}
rm -rf "$root" "$out" && mkdir -p "$root" "$out" && cd "$root" || exit 1
"$NEW" -c init.defaultBranch=main init -q repo && cd repo || exit 1
echo a >readable.txt
echo b >deny_ra.txt
echo c >deny_f.txt
echo d >noace.txt
mkdir dlist dall
echo e >dlist/inner.txt
echo f >dall/inner.txt
"$NEW" add . &&
"$NEW" -c user.name=t -c user.email=t@example.com commit -qm init || exit 1
sleep 2
"$NEW" update-index -q --refresh
acl deny_ra.txt /deny "$USERNAME:(RA)"
acl deny_f.txt /deny "$USERNAME:F"
acl noace.txt /inheritance:r
acl dlist /deny "$USERNAME:(RD)"
acl dall /deny "$USERNAME:F"
# keep the index as committed: each run starts from the same copy
cp .git/index "$root/index.saved"

run () {
	label=$1
	shift
	for cmd in "status --porcelain" "diff-files --name-status" \
		   "ls-files -m"
	do
		cp "$root/index.saved" .git/index
		f="$out/$label.$(echo $cmd | tr ' ' '_')"
		"$@" $cmd >"$f.stdout" 2>"$f.stderr"
		echo "exit $?" >>"$f.stdout"
	done
}

fail=
for fsc in true false
do
	run "old-fscache=$fsc" "$OLD" -c core.fscache=$fsc
	run "new-fscache=$fsc" "$NEW" -c core.fscache=$fsc
	run "on-fscache=$fsc" "$NEW" -c core.fscache=$fsc \
		-c core.useChangeTime=true
	for f in "$out"/old-fscache=$fsc.*
	do
		g="$out/new${f#$out/old}"
		if ! cmp -s "$f" "$g"
		then
			echo "DIFFERENT: ${f#$out/} and ${g#$out/}"
			diff "$f" "$g"
			fail=t
		fi
	done
done
for f in "$out"/*.stdout "$out"/*.stderr
do
	echo "== ${f#$out/}"
	cat "$f"
done
if test -n "$fail"
then
	echo "::error::this branch reports something else than the installed Git"
	exit 1
fi
echo "Same output, errors and exit codes as the installed Git, with and without the FSCache."
