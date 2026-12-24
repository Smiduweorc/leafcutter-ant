#!/usr/bin/env sh
#
# Checks that the files listed in .shared-files still match the repo they were
# copied from, and says why when one does not:
#
#   behind   an exact copy of an older version; lists the commits it lacks
#   edited   matches no version; shows the edits against the closest one
#   missing  listed in .shared-files, absent here
#   mode     the executable bit differs
#
# To change a shared file, change it in the repo it comes from, then copy it
# here. A project that means to differ removes that line from .shared-files.
#
# .shared-files has one file per line, and # starts a comment line:
#
#   <owner/repo> <kind> <path there> <path here>
#
# kind is "file" for a whole file, or "head" or "tail" when the source is only
# the start or the end of the local file.
#
# Usage: check-shared.sh [ref]     ref defaults to master
#
# SHARED_BASE_URL replaces https://github.com, so tests can use local repos.
#
# Exit status: 0 all match, 1 something drifted, 2 the check could not run.
#
# No `set -e`: every check runs, and the exit status is the verdict.

set -u

cd "$(dirname "$0")/.." || exit 2

ref="${1:-master}"
base_url="${SHARED_BASE_URL:-https://github.com}"
list=.shared-files

stop() { printf 'error: %s\n' "$*" >&2; exit 2; }

[ -f "$list" ] || stop "$list not found"

tmp="$(mktemp -d)" || exit 2
trap 'rm -rf "$tmp"' EXIT

fail=0
checked=0
ok() { printf '  ok       %s\n' "$*"; }
bad() {
	printf '  %-8s %s\n' "$1" "$2"
	# Shows the reason on the pull request as well as in the log.
	[ -z "${GITHUB_ACTIONS:-}" ] || printf '::error file=%s::%s: %s\n' "$here" "$1" "$2"
	fail=1
}
indent() { sed 's/^/             /'; }

# Writes version $1 of the source to $tmp/theirs, and the part of the local
# file it should equal to $tmp/ours.
load() {
	git -C "$src" show "$1:$there" >"$tmp/theirs" 2>/dev/null || return 1
	if [ "$kind" = tail ]; then
		# build.sh in black-garden-ants fills these in for each runner.
		if [ -f justfile ]; then
			runner=just example="just release v1.2.3"
		else
			runner=make example="make release V=v1.2.3"
		fi
		sed -e "s|<RUNNER>|$runner|g" -e "s|<RELEASE_EXAMPLE>|$example|g" \
			"$tmp/theirs" >"$tmp/filled" && mv "$tmp/filled" "$tmp/theirs"
	fi
	case "$kind" in
		file) cp "$here" "$tmp/ours" ;;
		head) head -n "$(wc -l <"$tmp/theirs")" "$here" >"$tmp/ours" ;;
		tail) tail -n "$(wc -l <"$tmp/theirs")" "$here" >"$tmp/ours" ;;
	esac
}

# Prints the commits that changed the source after $1.
commits_since() {
	git -C "$src" log --date=short --format='%h %ad %s' "$1..$commit" -- "$there" | indent
}

# Says why the local file differs, from the history of its source.
explain() {
	closest=
	closest_lines=
	for version in $(git -C "$src" log --format=%H "$commit" -- "$there"); do
		load "$version" || continue
		if cmp -s "$tmp/theirs" "$tmp/ours"; then
			bad behind "$label matches $repo@$(git -C "$src" rev-parse --short "$version"); it lacks:"
			commits_since "$version"
			return
		fi
		lines="$(diff "$tmp/theirs" "$tmp/ours" | grep -c '^[<>]')"
		if [ -z "$closest" ] || [ "$lines" -lt "$closest_lines" ]; then
			closest="$version"
			closest_lines="$lines"
		fi
	done

	short="$(git -C "$src" rev-parse --short "$closest")"
	bad edited "$label matches no version of $repo; closest is $short"
	# A shallow clone would blame the last commit for every line.
	if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = false ]; then
		git log -1 --date=short --format='last changed here by %h %ad %s' -- "$here" | indent
	fi
	missed="$(commits_since "$closest")"
	if [ -n "$missed" ]; then
		printf 'it also lacks:\n' | indent
		printf '%s\n' "$missed"
	fi
	load "$closest"
	diff -u "$tmp/theirs" "$tmp/ours" | sed -e '1s/.*/--- source/' -e '2s/.*/+++ here/' | indent
}

while read -r repo kind there here extra || [ -n "$repo" ]; do
	case "$repo" in '' | '#'*) continue ;; esac
	[ -n "$here" ] || stop "$list: '$repo $kind $there' needs four fields"
	[ -z "$extra" ] || stop "$list: too many fields for $here"
	case "$kind" in file | head | tail) ;; *) stop "$list: unknown kind '$kind' for $here" ;; esac

	src="$tmp/$repo"
	if [ ! -d "$src" ]; then
		git clone --quiet --no-checkout -- "$base_url/$repo" "$src" </dev/null ||
			stop "could not clone $base_url/$repo"
	fi
	commit="$(git -C "$src" rev-parse --verify --quiet "origin/$ref^{commit}" ||
		git -C "$src" rev-parse --verify --quiet "$ref^{commit}")" ||
		stop "$repo has no ref '$ref'"
	git -C "$src" cat-file -e "$commit:$there" 2>/dev/null ||
		stop "$repo has no $there at $ref; update $list"

	checked=$((checked + 1))
	label="$here"
	[ "$kind" = file ] || label="$here ($kind)"

	if [ ! -f "$here" ]; then
		bad missing "$label comes from $repo $there"
		continue
	fi
	load "$commit" || stop "could not read $there from $repo"
	if ! cmp -s "$tmp/theirs" "$tmp/ours"; then
		explain
	elif [ "$kind" = file ]; then
		case "$(git -C "$src" ls-tree "$commit" -- "$there")" in 100755*) want=yes ;; *) want=no ;; esac
		if [ -x "$here" ]; then have=yes; else have=no; fi
		if [ "$want" = "$have" ]; then
			ok "$label"
		else
			bad mode "$label executable: $have here, $want in $repo"
		fi
	else
		ok "$label"
	fi
done <"$list"

[ "$checked" -gt 0 ] || stop "$list lists no files"

if [ "$fail" = 0 ]; then
	echo "All $checked shared files match."
else
	echo "Shared files have drifted. Copy the current version here, or change it at the source first." >&2
fi
exit "$fail"
