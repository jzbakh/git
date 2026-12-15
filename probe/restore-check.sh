#!/bin/sh
#
# drop!: the placeholder mode that core.useChangeTime leaves in a Git
# process, as reported by the Trace2 events of the instrumented
# expose_placeholders(), for each way to set the setting. Not part of
# Git.
#
G="$GIT_BUILD/git.exe"
export GIT_CONFIG_NOSYSTEM=1
root="$(cygpath -u "$RUNNER_TEMP")/restore"
rm -rf "$root" && mkdir -p "$root" && cd "$root" || exit 1
"$G" -c init.defaultBranch=main init -q repo || exit 1
cd repo || exit 1
printf '[core]\n\tuseChangeTime = true\n' >"$root/global-true"
printf '[core]\n\tuseChangeTime = false\n' >"$root/global-false"
: >"$root/global-none"
fail=

# check LABEL EXPECTED GLOBAL REPO-VALUE [-c ...]
# EXPECTED: "none" (the mode was never set), "exposed" (2 at the end),
# or "restored" (back to the mode reported before exposing, at the end)
check () {
	label=$1 expected=$2 global=$3 repo=$4
	shift 4
	if test "$repo" = unset
	then
		"$G" config --unset core.useChangeTime
	else
		"$G" config core.useChangeTime "$repo"
	fi
	rm -f "$root/t2.json"
	GIT_CONFIG_GLOBAL="$root/global-$global" \
	GIT_TRACE2_EVENT="$root/t2.json" "$G" "$@" status --porcelain \
		>/dev/null || fail="$fail; $label: git status failed"
	# only the events of the top-level process
	modes=$(grep '"sid":"[^"/]*"' "$root/t2.json" |
		sed -n 's/.*"key":"placeholder_mode","value":"\(-*[0-9]*\)".*/\1/p' |
		tr '\n' ' ')
	before=$(grep '"sid":"[^"/]*"' "$root/t2.json" |
		sed -n 's/.*"key":"placeholder_previous_mode","value":"\(-*[0-9]*\)".*/\1/p' |
		head -n 1)
	modes=${modes% }
	last=${modes##* }
	case "$expected,$modes,$last" in
	none,,*) result=ok ;;
	exposed,?*,2) result=ok ;;
	restored,?*,"$before") test -n "$before" && test "$before" != 2 &&
		result=ok || result=WRONG ;;
	*) result=WRONG ;;
	esac
	echo "$label: modes set [$modes], mode before exposing [$before]," \
	     "expected $expected: $result"
	test $result = ok || fail="$fail; $label"
}

"$G" version
check "nothing set"                 none     none  unset
check "repo false"                  none     none  false
check "repo true"                   exposed  none  true
check "-c true"                     exposed  none  unset -c core.useChangeTime=true
check "repo true, -c false"         restored none  true  -c core.useChangeTime=false
check "-c true, -c false"           restored none  unset -c core.useChangeTime=true -c core.useChangeTime=false
check "global true, repo false"     restored true  false
check "global true, repo unset"     exposed  true  unset
check "global false, repo true"     exposed  false true
check "global true, repo true"      exposed  true  true
check "repo false, -c true"         exposed  none  false -c core.useChangeTime=true

if test -n "$fail"
then
	echo "FAILED${fail}"
	exit 1
fi
echo "The mode matched the final value of core.useChangeTime in every case."
