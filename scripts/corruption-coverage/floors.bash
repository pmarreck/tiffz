# shellcheck shell=bash
# Sourced by ./corruption-coverage; not run on its own.
# The --floors case set: reading it, comparing a run with it, and
# rewriting it with --write-floors.

# Read --floors, the case-set file --write-floors writes (see usage).
# Identity lines are kept verbatim for the stale check. A master or trial
# count given on the command line must agree with the file's, except with
# --write-floors, where it replaces it. --write-floors may start a new file.
load_floors() {
	if [ "$write_floors" -eq 1 ] && [ ! -e "$floors_file" ]; then
		return 0
	fi
	[ -r "$floors_file" ] || die "cannot read floors file: $floors_file"
	floors_exists=1
	local tab line kind a b c f_master="" f_trials="" profile
	tab="$(printf '\t')"
	local -a ident=() pins=()
	while IFS= read -r line || [ -n "$line" ]; do
		case "$line" in
			''|'#'*) continue ;;
		esac
		IFS="$tab" read -r kind a b c <<<"$line"
		case "$kind" in
			master)
				f_master="$a"
				ident+=("$line")
				;;
			trials)
				[[ "$a" =~ ^[0-9]+$ ]] || die "floors: cannot parse line: $line"
				f_trials="$a"
				ident+=("$line")
				;;
			generator|rng|case_derivation|profile|seed)
				ident+=("$line")
				;;
			plan)
				case " ${profiles[*]} " in
					*" $a "*) ;;
					*) die "floors: unknown profile $a" ;;
				esac
				[[ "$b" =~ ^per=([0-9]+)$ ]] || die "floors: cannot parse line: $line"
				plan_per["$a"]="${BASH_REMATCH[1]}"
				[[ "$c" =~ ^batches=([0-9]+)$ ]] || die "floors: cannot parse line: $line"
				plan_batches["$a"]="${BASH_REMATCH[1]}"
				;;
			detect)
				case " ${profiles[*]} " in
					*" $a "*) ;;
					*) die "floors: unknown profile $a" ;;
				esac
				{ [ -n "$b" ] && [[ "$c" =~ ^[0-9]+$ ]]; } || die "floors: cannot parse line: $line"
				pins+=("$a$tab$b$tab$c")
				;;
			*)
				die "floors: cannot parse line: $line"
				;;
		esac
	done <"$floors_file"
	{ [ -n "$f_master" ] && [ -n "$f_trials" ]; } || die "floors: missing master or trials line"
	if [ "$write_floors" -eq 0 ]; then
		if [ "$master_set" -eq 1 ] && [ "$master" != "$f_master" ]; then
			die "floors: --master $master disagrees with master $f_master"
		fi
		if [ "$trials_set" -eq 1 ] && [ "$trials" != "$f_trials" ]; then
			die "floors: --trials $trials disagrees with trials $f_trials"
		fi
		for profile in "${profiles[@]}"; do
			[ -n "${plan_batches[$profile]:-}" ] || die "floors: no plan for $profile"
		done
	fi
	[ "$master_set" -eq 1 ] && [ "$write_floors" -eq 1 ] || master="$f_master"
	[ "$trials_set" -eq 1 ] && [ "$write_floors" -eq 1 ] || trials="$f_trials"
	floors_identity="$(printf '%s\n' "${ident[@]}")"
	if [ "${#pins[@]}" -gt 0 ]; then
		floors_pinned="$(printf '%s\n' "${pins[@]}" | LC_ALL=C sort -u)"
	fi
}

# The detected cases of a ledger as "profile<TAB>seed<TAB>round", sorted.
detected_cases() {
	awk -F '\t' '$2 == "detect" && NF >= 6 { print $1 "\t" $5 "\t" $6 }' "$1" | LC_ALL=C sort -u
}

# Count the cases in list $1 for profile $2 whose seed is in class $3.
cell_count() {
	local p sd r n=0
	while IFS="$(printf '\t')" read -r p sd r; do
		[ "$p" = "$2" ] && [ "${seed_class[$sd]:-}" = "$3" ] && n=$((n + 1))
	done <<EOF
$1
EOF
	printf '%s' "$n"
}

# Print a "floor" line per profile: decisive trials against the trial
# count, and "crash" for a crash or harness failure.
profile_floor() {
	awk -v profile="$1" -v want="$trials" -F '\t' '
		$1 == profile && ($2 == "detect" || $2 == "accept") { n++ }
		$1 == profile && ($2 == "crash" || $2 == "harness") { bad++ }
		END {
			verdict = "ok"
			if (bad > 0) verdict = "crash"
			else if (n < want) verdict = "short"
			printf "floor %s decisive=%d trials=%d %s\n", profile, n, want, verdict
		}
	' "$2"
}

# Print each case of list $2 as "case $1 PROFILE SEED round ROUND".
print_cases() {
	local p sd r
	while IFS="$(printf '\t')" read -r p sd r; do
		[ -n "$p" ] || continue
		printf 'case %s %s %s round %s\n' "$1" "$p" "$sd" "$r"
	done <<EOF
$2
EOF
}

# The gate: each profile reaches the trial count without a crash, every
# pinned case is still detected ("case lost" otherwise), no unpinned case
# is ("case new"), and no free case is detected. A "floor" line per
# profile and class compares detections with the pinned count; equal
# counts can still hide a loss offset by a gain, which the case lines
# name. Exit 1 on any failure.
check_floors() {
	local ledger="$1" profile class status=0 line got lost new
	got="$(detected_cases "$ledger")"
	lost="$(LC_ALL=C comm -23 <(printf '%s\n' "$floors_pinned" | awk 'NF') <(printf '%s\n' "$got" | awk 'NF'))"
	new="$(LC_ALL=C comm -13 <(printf '%s\n' "$floors_pinned" | awk 'NF') <(printf '%s\n' "$got" | awk 'NF'))"
	for profile in "${profiles[@]}"; do
		line="$(profile_floor "$profile" "$ledger")"
		printf '%s\n' "$line"
		case "$line" in *" ok") ;; *) status=1 ;; esac
		for class in "${classes[@]}"; do
			line="$(awk -v profile="$profile" -v class="$class" -v pinned="$(cell_count "$floors_pinned" "$profile" "$class")" -F '\t' '
				$1 == profile && $3 == class && $2 == "detect" { k++; if ($4 == "free") fa++ }
				END {
					verdict = "ok"
					if (fa > 0) verdict = "false_alarm"
					else if (k < pinned) verdict = "below"
					else if (k > pinned) verdict = "above"
					printf "floor %s %s detect=%d pinned=%d false_alarm=%d %s\n", profile, class, k, pinned, fa, verdict
				}
			' "$ledger")"
			printf '%s\n' "$line"
			case "$line" in *" ok") ;; *) status=1 ;; esac
		done
	done
	if [ -n "$lost" ]; then
		print_cases lost "$lost"
		status=1
	fi
	if [ -n "$new" ]; then
		print_cases new "$new"
		printf 'new detections are not pinned: regenerate with --write-floors\n'
		status=1
	fi
	return "$status"
}

# --write-floors: refuse on a crash, a false alarm or a short profile.
# Otherwise print the cases added and removed against the old file and the
# old and new count per profile and class, then replace the file.
write_floors_file() {
	local ledger="$1" identity="$2" per="$3" profile class status=0 line got fa tab
	tab="$(printf '\t')"
	for profile in "${profiles[@]}"; do
		line="$(profile_floor "$profile" "$ledger")"
		printf '%s\n' "$line"
		case "$line" in *" ok") ;; *) status=1 ;; esac
	done
	fa="$(awk -F '\t' '$2 == "detect" && $4 == "free" { n++ } END { print n + 0 }' "$ledger")"
	if [ "$fa" -gt 0 ]; then
		printf 'floor false_alarm=%s\n' "$fa"
		status=1
	fi
	if [ "$status" -ne 0 ]; then
		printf 'floors not written: %s\n' "$floors_file"
		return 1
	fi
	got="$(detected_cases "$ledger")"
	if [ "$floors_exists" -eq 1 ]; then
		print_cases added "$(LC_ALL=C comm -13 <(printf '%s\n' "$floors_pinned" | awk 'NF') <(printf '%s\n' "$got" | awk 'NF'))"
		print_cases removed "$(LC_ALL=C comm -23 <(printf '%s\n' "$floors_pinned" | awk 'NF') <(printf '%s\n' "$got" | awk 'NF'))"
	fi
	for profile in "${profiles[@]}"; do
		for class in "${classes[@]}"; do
			printf 'cell %s %s old=%s new=%s\n' "$profile" "$class" \
				"$(cell_count "$floors_pinned" "$profile" "$class")" "$(cell_count "$got" "$profile" "$class")"
		done
	done
	local tmp="$floors_file.tmp.$$"
	{
		printf '# Corruption detection floors: the exact set of detected cases.\n'
		printf '# Written by ./corruption-coverage --write-floors (nix run .#corruption-floors).\n'
		printf '# Never edit by hand; see docs/corruption_coverage.md.\n'
		printf '%s\n' "$identity"
		for profile in "${profiles[@]}"; do
			printf 'plan\t%s\tper=%s\tbatches=%s\n' "$profile" "$per" "${drawn_batches[$profile]}"
		done
		printf '%s\n' "$got" | awk 'NF' | LC_ALL=C sort -t "$tab" -k1,1 -k2,2 -k3,3n | sed "s/^/detect$tab/"
	} >"$tmp" || { rm -f -- "$tmp"; die "cannot write $tmp"; }
	mv -f -- "$tmp" "$floors_file" || die "cannot replace $floors_file"
	printf 'wrote %s: %s cases\n' "$floors_file" "$(printf '%s\n' "$got" | awk 'NF { n++ } END { print n + 0 }')"
}
