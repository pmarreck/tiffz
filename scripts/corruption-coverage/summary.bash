# shellcheck shell=bash
# Sourced by ./corruption-coverage; not run on its own.
# The Wilson-interval summary of a ledger: per profile, per class and
# the worst and best-case ceilings (see usage in ./corruption-coverage).

worst_case_trials() {
	awk -v margin="$1" -v z="$z_95" 'BEGIN {
		if (margin <= 0 || margin > 1) exit 2
		z2 = z * z
		n = z2 * 0.25 / (margin * margin)
		c = int(n)
		if (c < n) c++
		if (c < 1) c = 1
		print c
	}'
}

# Print one profile line. Exit 1 when that profile is not precise.
print_profile() {
	awk -v profile="$1" -v detect="$2" -v accept="$3" -v reach="$4" \
		-v noop="$5" -v crash="$6" -v harness="$7" -v margin="$8" \
		-v z="$z_95" 'BEGIN {
		decisive = detect + accept
		printf "%s decisive=%d detect=%d accept=%d reach=%d noop=%d crash=%d harness=%d ", \
			profile, decisive, detect, accept, reach, noop, crash, harness
		if (decisive < 1) {
			printf "rate=na low=na high=na half=na precise=no\n"
			exit 1
		}
		z2 = z * z
		den = decisive + z2
		center = (detect + z2 / 2) / den
		inner = (detect * accept / decisive) + z2 / 4
		if (inner < 0) inner = 0
		halfspan = z / den * sqrt(inner)
		low = center - halfspan
		high = center + halfspan
		if (low < 0) low = 0
		if (high > 1) high = 1
		half = (high - low) / 2
		rate = detect / decisive
		precise = "yes"
		if (crash > 0 || harness > 0 || half > margin + 1e-12) precise = "no"
		printf "rate=%.6f low=%.6f high=%.6f half=%.6f precise=%s\n", \
			rate, low, high, half, precise
		exit (precise == "yes" ? 0 : 1)
	}'
}

# Print one profile's ceiling line for one seed class from a ledger.
# With $4 = brief, print only its ceiling and ceiling_est.
print_class() {
	awk -v profile="$1" -v class="$2" -v brief="${4:-}" -F '\t' '
		$1 == profile && $3 == class && ($2 == "detect" || $2 == "accept") {
			n++
			if ($2 == "detect") k++
			if ($4 == "free") { free++; if ($2 == "detect") fa++ }
			else if ($4 == "clean") { clean++; if ($2 == "detect") st++ }
		}
		function rate(num, den) { return den > 0 ? sprintf("%.6f", num / den) : "na" }
		END {
			ceilings = "ceiling=" rate(n - free, n) " ceiling_est=" rate(n - free - clean, n)
			if (brief == "brief") { printf "%s", ceilings; exit }
			printf "class %s %s decisive=%d detect=%d free=%d clean=%d %s ", profile, class, n, k, free, clean, ceilings
			printf "open_rate=%s false_alarm=%d stricter=%d\n", rate(k - fa - st, n - free - clean), fa, st
		}
	' "$3"
}

# Name the worst case (no integrity check, every value legal) and the best
# case (a checksum over the data) for one profile.
print_ceilings() {
	printf 'ceilings %s worst_case=uncompressed %s best_case=checksummed %s\n' "$1" \
		"$(print_class "$1" uncompressed "$2" brief)" "$(print_class "$1" checksummed "$2" brief)"
}

count_file() {
	if [ -f "$1" ]; then
		wc -l <"$1" | tr -d '[:space:]'
	else
		printf '0'
	fi
}

summarize() {
	local dir profile outcome
	local overall=0
	dir="$(mktemp -d "${TMPDIR:-/tmp}/tiffz-coverage-sum.XXXXXX")"
	touch "$dir/order"
	local class bound
	while IFS="$(printf '\t')" read -r profile outcome class bound _case; do
		[ -n "${profile:-}" ] || continue
		printf '%s\t%s\t%s\t%s\n' "$profile" "$outcome" "${class:-}" "${bound:-}" >>"$dir/ledger"
		case "$outcome" in
			detect|accept|reach|noop|crash|harness) ;;
			*)
				find "$dir" -depth -delete
				die "bad outcome: $outcome"
				;;
		esac
		if [ ! -e "$dir/seen.$profile" ]; then
			printf '%s\n' "$profile" >>"$dir/order"
			: >"$dir/seen.$profile"
		fi
		printf 'x\n' >>"$dir/n.$profile.$outcome"
	done
	while IFS= read -r profile; do
		local detect accept reach noop crash harness
		detect="$(count_file "$dir/n.$profile.detect")"
		accept="$(count_file "$dir/n.$profile.accept")"
		reach="$(count_file "$dir/n.$profile.reach")"
		noop="$(count_file "$dir/n.$profile.noop")"
		crash="$(count_file "$dir/n.$profile.crash")"
		harness="$(count_file "$dir/n.$profile.harness")"
		print_profile "$profile" "$detect" "$accept" "$reach" "$noop" \
			"$crash" "$harness" "$margin" || overall=1
		for class in "${classes[@]}"; do
			print_class "$profile" "$class" "$dir/ledger"
		done
		print_ceilings "$profile" "$dir/ledger"
	done <"$dir/order"
	find "$dir" -depth -delete
	return "$overall"
}
