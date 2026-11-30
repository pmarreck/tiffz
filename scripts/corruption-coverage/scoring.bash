# shellcheck shell=bash
# Sourced by ./corruption-coverage; not run on its own.
# Tool lookup and the scoring of one corruption-reader batch: run tiffz
# on each emitted case, bound it, classify it and append it to the ledger.

resolve_tools() {
	local pf
	pf="$("$root/tools/pf" 2>/dev/null)" || pf=""
	if [ -z "$tiffz_bin" ]; then
		if [ -n "$pf" ] && [ -x "$root/bin/$pf/tiffz" ]; then
			tiffz_bin="$root/bin/$pf/tiffz"
		elif command -v tiffz >/dev/null 2>&1; then
			tiffz_bin="$(command -v tiffz)"
		else
			die "tiffz not found; pass --tiffz"
		fi
	fi
	if [ ! -x "$tiffz_bin" ]; then
		die "tiffz is not executable: $tiffz_bin"
	fi
	if [ -z "$cr_bin" ]; then
		# The sibling checkout's bin/<PF>/, then its pre-PF bin/linux/<arch>/
		# layout until corruption_reader migrates.
		local sibling="$root/../corruption_reader/bin"
		if command -v corruption-reader >/dev/null 2>&1; then
			cr_bin="$(command -v corruption-reader)"
		elif [ -n "$pf" ] && [ -x "$sibling/$pf/corruption-reader" ]; then
			cr_bin="$sibling/$pf/corruption-reader"
		elif [ -x "$sibling/linux/$(uname -m)/corruption-reader" ]; then
			cr_bin="$sibling/linux/$(uname -m)/corruption-reader"
		else
			die "corruption-reader not found; pass --corruption-reader"
		fi
	fi
	if [ ! -x "$cr_bin" ]; then
		die "corruption-reader is not executable: $cr_bin"
	fi
	if [ -z "$tiffdump_bin" ]; then
		tiffdump_bin="$(command -v tiffdump 2>/dev/null)" || die "tiffdump (libtiff) not found; pass --tiffdump"
	fi
	if [ -z "$tiffinfo_bin" ]; then
		tiffinfo_bin="$(command -v tiffinfo 2>/dev/null)" || die "tiffinfo (libtiff) not found; pass --tiffinfo"
	fi
	if [ -z "$pigz_bin" ]; then
		pigz_bin="$(command -v pigz 2>/dev/null)" || die "pigz not found; pass --pigz"
	fi
}

reader_profile() {
	# Vocabulary name -> corruption-reader profile. Shotgun is the
	# variable 8-to-16-bit window, not the fixed 16-bit profile.
	case "$1" in
		shotgun) printf 'shotgun_variable\n' ;;
		*) printf '%s\n' "$1" ;;
	esac
}

# Print "KEY|FLAG" for tiffz's JSON report in $1, in one process. KEY is
# the finding codes other than 16, ascending and comma-joined (empty when
# there are none). FLAG is yes when code 16 is present, otherwise no.
finding_key() {
	awk '
		BEGIN { n = 0; found = 0 }
		{
			s = $0
			while (match(s, /"code":[0-9]+/)) {
				code = substr(s, RSTART + 7, RLENGTH - 7)
				if (code == "16") found = 1
				else c[n++] = code + 0
				s = substr(s, RSTART + RLENGTH)
			}
		}
		END {
			for (i = 1; i < n; i++) {
				v = c[i]
				for (j = i - 1; j >= 0 && c[j] > v; j--) c[j + 1] = c[j]
				c[j + 1] = v
			}
			key = ""
			for (i = 0; i < n; i++) key = key (i ? "," : "") c[i]
			print key "|" (found ? "yes" : "no")
		}
	' "$1"
}

# corruption-reader's JSONL report in $1 to one word per non-blank line:
# noop (no mutation applied), harness (nothing emitted) or emit. One
# process per batch rather than three per case.
report_kinds() {
	awk '
		function field(key,    pat, i, rest, q, n) {
			pat = "\"" key "\":"
			i = index($0, pat)
			if (i == 0) return ""
			rest = substr($0, i + length(pat))
			if (substr(rest, 1, 4) == "null") return "null"
			if (substr(rest, 1, 1) == "\"") {
				rest = substr(rest, 2)
				q = index(rest, "\"")
				return substr(rest, 1, q - 1)
			}
			n = match(rest, /[,}]/)
			return n == 0 ? rest : substr(rest, 1, n - 1)
		}
		$0 == "" { next }
		{
			status = field("status")
			noop = field("noop")
			emitted = field("emitted")
			round = field("round")
			if (round == "" || round == "null") round = "-"
			if (status == "noop" || (noop != "" && noop != "null")) print "noop\t" round
			else if (emitted != "true") print "harness\t" round
			else print "emit\t" round
		}
	' "$1"
}

# Run a command under a 30 s limit. macOS hosts have GNU timeout as
# gtimeout; Linux and the Nix sandbox have timeout.
limited() {
	if command -v gtimeout >/dev/null 2>&1; then
		gtimeout 30 "$@"
	elif command -v timeout >/dev/null 2>&1; then
		timeout 30 "$@"
	else
		"$@"
	fi
}

# Run tiffz validate --json on $1 into $2.
validate_limited() {
	limited "$tiffz_bin" validate --json -- "$1" >"$2" 2>"$work/tiffz.err"
}

# Set outcome for one case. $1 wait status, $2 JSON file, $3 unmutated seed.
classify_tiffz() {
	local status="$1" json="$2" seed="$3"
	# 124 is timeout's status when the decoder did not finish.
	if [ "$status" -ge 128 ] || [ "$status" -eq 124 ]; then
		outcome=crash
	elif [ "$status" -eq 1 ]; then
		outcome=detect
	elif [ "$status" -eq 4 ]; then
		outcome=reach
	elif [ "$status" -eq 0 ]; then
		local key
		key="$(finding_key "$json")"
		if [ "${key%|*}" != "${seed_non16[$seed]:-}" ]; then
			outcome=detect
		elif [ "${key##*|}" != "${seed_code16[$seed]:-no}" ]; then
			outcome=reach
		else
			outcome=accept
		fi
	else
		outcome=harness
	fi
}

score_batch() {
	# Append outcomes for one corruption-reader invocation.
	# $1 profile  $2 report  $3 path list  $4 reader exit  $5 outcome file  $6 seed
	# Adds the batch's detections and accepts to batch_decisive. The emitted
	# cases live in the batch directory, which the caller removes.
	local profile="$1" report="$2" pathfile="$3" reader_status="$4" out="$5" seed="$6"
	local kind path class="${seed_class[$seed]}" json="$work/tiffz.json"
	if [ "$reader_status" -eq 2 ] || [ ! -s "$report" ]; then
		printf '%s\tharness\n' "$profile" >>"$out"
		return
	fi
	local -a paths=()
	while IFS= read -r path; do
		[ -n "$path" ] || continue
		paths+=("$path")
	done <"$pathfile"
	local cursor=0
	local round
	while IFS="$(printf '\t')" read -r kind round <&3; do
		if [ "$kind" = noop ]; then
			printf '%s\tnoop\n' "$profile" >>"$out"
			continue
		fi
		if [ "$kind" != emit ] || [ "$cursor" -ge "${#paths[@]}" ]; then
			printf '%s\tharness\n' "$profile" >>"$out"
			continue
		fi
		path="${paths[$cursor]}"
		cursor=$((cursor + 1))
		local tiffz_status=0
		: >"$json"
		validate_limited "$path" "$json" || tiffz_status=$?
		case_bound "$seed" "$path"
		classify_tiffz "$tiffz_status" "$json" "$seed"
		# Seed and round identify the case for the --floors case set.
		printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$profile" "$outcome" "$class" "$bound" "$seed" "$round" >>"$out"
		case "$outcome" in
			detect|accept) batch_decisive=$((batch_decisive + 1)) ;;
		esac
	done 3< <(report_kinds "$report")
}

# Draw and score one batch: $4 cases of profile $1 from seed $2, starting
# at round $3, appended to ledger $5. Sets batch_decisive.
draw_batch() {
	local profile="$1" seed="$2" round="$3" count="$4" ledger="$5"
	local batch="$work/batch" reader_status=0 draw_profile
	mkdir -p "$batch"
	local report="$batch/report.jsonl" paths="$batch/paths"
	draw_profile="$(reader_profile "$profile")"
	"$cr_bin" corrupt "$draw_profile" \
		--master "$master" \
		--round "$round" \
		--count "$count" \
		--emit tmp \
		--tmp-dir "$batch" \
		--report "$report" \
		-- "$seed" >"$paths" 2>"$batch/reader.err" || reader_status=$?
	batch_decisive=0
	score_batch "$profile" "$report" "$paths" "$reader_status" "$ledger" "$seed"
	find "$batch" -depth -delete
}

# The --floors draw plan for profile $1: batch k draws $2 cases from seed
# k mod (corpus size) at round k * $2, so no outcome moves another case.
# With $3 > 0, draw exactly $3 batches (the pinned plan); with 0, draw
# until $target decisive trials or 4 * $target cases (--write-floors).
# Reads $seeds and $target from campaign. Sets drawn_batches[$1].
planned_draw() {
	local profile="$1" per="$2" want="$3" ledger="$4"
	local -a corpus=()
	local seed k=0 decisive=0 max
	while IFS= read -r seed; do
		[ -n "$seed" ] && corpus+=("$seed")
	done <<EOF
$seeds
EOF
	max=$(((target * 4 + per - 1) / per))
	while :; do
		if [ "$want" -gt 0 ]; then
			[ "$k" -lt "$want" ] || break
		else
			{ [ "$decisive" -lt "$target" ] && [ "$k" -lt "$max" ]; } || break
		fi
		seed="${corpus[$((k % ${#corpus[@]}))]}"
		draw_batch "$profile" "$seed" "$((k * per))" "$per" "$ledger"
		decisive=$((decisive + batch_decisive))
		k=$((k + 1))
		if [ $((k % ${#corpus[@]})) -eq 0 ]; then
			printf 'progress %s decisive=%s batches=%s\n' "$profile" "$decisive" "$k" >&2
		fi
	done
	drawn_batches["$profile"]="$k"
}
