# shellcheck shell=bash
# Sourced by ./corruption-coverage; not run on its own.
# The campaign: the --floors identity and the draw loop that collects
# decisive trials per profile, then summarizes or gates on the floors.

# Print the --floors identity of this run, one tab-separated line each.
# Any difference from the file's identity makes its case set stale.
current_identity() {
	local about first rec profile hash seed
	about="$("$cr_bin" --about 2>/dev/null)" || die "corruption-reader --about failed"
	# Drop the platform suffix, e.g. " (linux/x86_64)": draws are the same
	# on every platform.
	about="${about% (*)}"
	first="$(printf '%s\n' "$seeds" | awk 'NF { print; exit }')"
	rec="$("$cr_bin" draw sniper --master "$master" --round 0 -- "$first" 2>/dev/null)" ||
		die "corruption-reader draw failed on $first"
	printf 'master\t%s\n' "$master"
	printf 'trials\t%s\n' "$target"
	printf 'generator\t%s\t%s\n' "$about" "${generator_rev:-unpinned}"
	printf '%s\n' "$rec" | awk '
		function field(key,    pat, i, rest, q) {
			pat = "\"" key "\":\""
			i = index($0, pat)
			if (i == 0) return "missing"
			rest = substr($0, i + length(pat))
			q = index(rest, "\"")
			return substr(rest, 1, q - 1)
		}
		NR == 1 { printf "rng\t%s\ncase_derivation\t%s\n", field("rng"), field("case_derivation") }
	'
	for profile in "${profiles[@]}"; do
		hash="$("$cr_bin" profile show "$(reader_profile "$profile")" 2>/dev/null | sha256sum | awk '{ print $1 }')"
		printf 'profile\t%s\t%s\n' "$profile" "$hash"
	done
	while IFS= read -r seed; do
		[ -n "$seed" ] || continue
		printf 'seed\t%s\t%s\n' "$seed" "${seed_sha[$seed]}"
	done <<EOF
$seeds
EOF
}

campaign() {
	local seeds nseeds target cap seed profile
	local accepted=0 rejected=0
	resolve_tools
	seeds="$(load_seeds)"
	if [ -z "$seeds" ]; then
		die "no seeds"
	fi
	nseeds="$(printf '%s\n' "$seeds" | awk 'NF { n++ } END { print n+0 }')"
	if [ -n "$trials" ]; then
		target="$trials"
	else
		target="$(worst_case_trials "$margin")" || die "margin must be in (0, 1]"
	fi
	case "$target" in
		''|*[!0-9]*) die "trials must be a positive integer" ;;
	esac
	if [ "$target" -lt 1 ]; then
		die "trials must be a positive integer"
	fi
	cap=$((target * 4))
	printf 'mutation_definition=validate-mutation-v3\n'
	printf 'shotgun_profile=shotgun_variable\n'
	printf 'master=%s margin=%.6f confidence=0.95 trials=%s\n' "$master" "$margin" "$target"
	if [ -n "$layouts_out" ]; then
		: >"$layouts_out" || die "cannot write $layouts_out"
	fi
	if [ -n "$ledger_out" ]; then
		: >"$ledger_out" || die "cannot write $ledger_out"
	fi
	printf 'reader=%s\n' "$("$cr_bin" --about 2>/dev/null || printf 'unknown\n')"
	printf 'tiffz=%s\n' "$tiffz_bin"

	while IFS= read -r seed; do
		[ -n "$seed" ] || continue
		local st=0
		if [ ! -f "$seed" ]; then
			rejected=$((rejected + 1))
			printf 'specificity reject %s missing\n' "$seed"
			continue
		fi
		local spec_json="$work/spec.json"
		: >"$spec_json"
		validate_limited "$seed" "$spec_json" || st=$?
		if [ "$st" -eq 0 ]; then
			local hash bytes
			hash="$(sha256sum -- "$seed" | awk '{ print $1 }')"
			bytes="$(wc -c <"$seed" | tr -d '[:space:]')"
			printf 'specificity sha256=%s bytes=%s\n' "$hash" "$bytes"
			seed_sha["$seed"]="$hash"
			local key
			key="$(finding_key "$spec_json")"
			seed_non16["$seed"]="${key%|*}"
			seed_code16["$seed"]="${key##*|}"
			seed_bytes["$seed"]="$bytes"
			local ranges="$work/ranges.$accepted" zlib="$work/zlib.$accepted" class
			: >"$ranges"
			: >"$zlib"
			class="$(seed_layout "$seed" "$ranges" "$zlib")" || exit 2
			seed_class["$seed"]="$class"
			seed_ranges["$seed"]="$ranges"
			seed_zlib["$seed"]="$zlib"
			libtiff_diag "$seed"
			seed_diag["$seed"]="$diag"
			printf 'layout %s class=%s free_bytes=%s bytes=%s\n' "$seed" "$class" "$(free_bytes "$ranges" "$bytes")" "$bytes"
			if [ -n "$layouts_out" ]; then
				{
					printf 'seed\t%s\t%s\t%s\n' "$seed" "$bytes" "$class"
					awk -v s="$seed" '{ printf "free\t%s\t%s\t%s\n", s, $1, $2 }' "$ranges"
				} >>"$layouts_out" || die "cannot write $layouts_out"
			fi
			accepted=$((accepted + 1))
		else
			rejected=$((rejected + 1))
			printf 'specificity reject %s exit %s\n' "$seed" "$st"
		fi
	done <<EOF
$seeds
EOF
	printf 'specificity seeds=%s accepted=%s rejected=%s\n' "$nseeds" "$accepted" "$rejected"
	if [ "$rejected" -ne 0 ]; then
		return 1
	fi

	local fixed_per=$(((target + nseeds - 1) / nseeds))
	if [ -n "$floors_file" ]; then
		local identity
		identity="$(current_identity)" || exit 2
		if [ "$write_floors" -eq 0 ]; then
			local plan_ok=1
			for profile in "${profiles[@]}"; do
				[ "${plan_per[$profile]:-}" = "$fixed_per" ] || plan_ok=0
			done
			if [ "$identity" != "$floors_identity" ] || [ "$plan_ok" -eq 0 ]; then
				printf 'case set stale: regenerate with --write-floors\n'
				diff <(printf '%s\n' "$floors_identity") <(printf '%s\n' "$identity") | sed 's/^/stale /'
				[ "$plan_ok" -eq 1 ] || printf 'stale plan: per must be %s for every profile\n' "$fixed_per"
				return 1
			fi
		fi
	fi

	local ledger="$work/ledger"
	: >"$ledger"
	local overall=0
	for profile in "${profiles[@]}"; do
		if [ -n "$floors_file" ]; then
			local want=0
			[ "$write_floors" -eq 1 ] || want="${plan_batches[$profile]}"
			planned_draw "$profile" "$fixed_per" "$want" "$ledger"
			continue
		fi
		local decisive=0 attempts=0 round_base=0
		local per
		if [ -n "$trials" ]; then
			per=$(((target + nseeds - 1) / nseeds))
		else
			# A pass across the corpus, then re-check the interval.
			per=$(((96 + nseeds - 1) / nseeds))
		fi
		if [ "$per" -lt 1 ]; then
			per=1
		fi
		local guard=0
		while [ "$decisive" -lt "$target" ] && [ "$attempts" -lt "$cap" ] && [ "$guard" -lt 100 ]; do
			guard=$((guard + 1))
			local before="$decisive"
			while IFS= read -r seed; do
				[ -n "$seed" ] || continue
				[ "$decisive" -lt "$target" ] || break
				[ "$attempts" -lt "$cap" ] || break
				local draw=$((target - decisive))
				if [ "$draw" -gt "$per" ]; then
					draw="$per"
				fi
				local room=$((cap - attempts))
				if [ "$draw" -gt "$room" ]; then
					draw="$room"
				fi
				if [ "$draw" -lt 1 ]; then
					break
				fi
				draw_batch "$profile" "$seed" "$round_base" "$draw" "$ledger"
				round_base=$((round_base + draw))
				attempts=$((attempts + draw))
				decisive=$((decisive + batch_decisive))
			done <<EOF
$seeds
EOF
			printf 'progress %s decisive=%s attempts=%s\n' "$profile" "$decisive" "$attempts" >&2
			if [ "$decisive" -eq "$before" ]; then
				break
			fi
			# Without a fixed --trials count, stop once the observed
			# interval is already within the margin.
			if [ -z "$trials" ] && [ "$decisive" -ge 1 ]; then
				local half_now
				half_now="$(awk -v profile="$profile" -F '\t' -v z="$z_95" '
					$1 == profile && $2 == "detect" { k++ }
					$1 == profile && $2 == "accept" { a++ }
					END {
						n = k + a
						if (n < 1) { print "na"; exit }
						z2 = z * z
						den = n + z2
						center = (k + z2 / 2) / den
						inner = (k * a / n) + z2 / 4
						if (inner < 0) inner = 0
						span = z / den * sqrt(inner)
						low = center - span
						high = center + span
						if (low < 0) low = 0
						if (high > 1) high = 1
						printf "%.10f\n", (high - low) / 2
					}
				' "$ledger")"
				if [ "$half_now" != "na" ] && awk -v half="$half_now" -v margin="$margin" 'BEGIN { exit !(half <= margin + 1e-12) }'; then
					break
				fi
			fi
		done
	done

	# Before the summary, so a failing run still leaves its cases.
	if [ -n "$ledger_out" ]; then
		cp -- "$ledger" "$ledger_out" || die "cannot write $ledger_out"
	fi
	local summary_status=0
	summarize <"$ledger" || summary_status=$?
	if [ -n "$floors_file" ]; then
		if [ "$write_floors" -eq 1 ]; then
			write_floors_file "$ledger" "$identity" "$fixed_per"
		else
			check_floors "$ledger"
		fi
		return $?
	fi
	return "$summary_status"
}
