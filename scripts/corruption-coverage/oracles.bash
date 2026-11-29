# shellcheck shell=bash
# Sourced by ./corruption-coverage; not run on its own.
# Oracles independent of tiffz: libtiff's reading of a case, zlib and Zstd
# integrity checks, each seed's layout and class, and each case's bound.

# Set diag to libtiff's verdict on reading every directory and strip of
# $1: its exit status and its diagnostics, with the file's own path
# replaced so a seed and its cases compare equal when libtiff says the
# same thing. Trailing newlines are dropped, as command substitution would.
libtiff_diag() {
	local st=0 err=""
	limited "$tiffinfo_bin" -D "$1" >/dev/null 2>"$work/tiffinfo.err" || st=$?
	IFS= read -r -d '' err <"$work/tiffinfo.err" || :
	while [ "${err%$'\n'}" != "$err" ]; do
		err="${err%$'\n'}"
	done
	diag="$st|${err//"$1"/@FILE}"
}

# True when the half-open byte range [$2, $3) of $1 is a zlib stream that
# inflates with a matching Adler-32 trailer.
zlib_ok() {
	tail -c "+$(($2 + 1))" -- "$1" | head -c "$(($3 - $2))" |
		limited "$pigz_bin" -dc >/dev/null 2>&1
}

# True when the Zstd frame at byte $2 of $1 sets Content_Checksum_flag
# (RFC 8878, section 3.1.1.1.1: bit 2 of the frame header descriptor).
zstd_checksummed() {
	local b
	b="$(od -An -tu1 -j "$2" -N5 -- "$1" | tr -s ' ' ' ')"
	set -- $b
	[ "$#" -eq 5 ] && [ "$1" -eq 40 ] && [ "$2" -eq 181 ] && [ "$3" -eq 47 ] && [ "$4" -eq 253 ] &&
		[ $(($5 & 4)) -ne 0 ]
}

# Map a seed with tiffdump and print its class. Write the half-open byte
# ranges of its uncompressed strip and tile data to $2 and those of its
# Deflate streams to $3. A Compression tag that is absent means 1 (TIFF
# 6.0, section 8). Codes: 8 and 32946 Deflate, 34887 LERC, 50000 Zstd.
seed_layout() {
	local seed="$1" ranges="$2" zlib="$3" dump comp start end kind best
	local -A total=([uncompressed]=0 [unchecked]=0 [checksummed]=0)
	dump="$("$tiffdump_bin" -m "$tiffdump_items" "$seed" 2>/dev/null)" || die "tiffdump cannot read seed: $seed"
	while read -r comp start end; do
		case "$comp" in
			1)
				kind=uncompressed
				printf '%s %s\n' "$start" "$end" >>"$ranges"
				;;
			8|32946)
				kind=checksummed
				zlib_ok "$seed" "$start" "$end" || die "seed Deflate stream at $start fails its Adler-32 check: $seed"
				printf '%s %s\n' "$start" "$end" >>"$zlib"
				;;
			34887) kind=checksummed ;;
			50000)
				zstd_checksummed "$seed" "$start" &&
					die "no independent oracle for a Zstd content checksum yet: $seed"
				kind=unchecked
				;;
			*) kind=unchecked ;;
		esac
		total[$kind]=$((total[$kind] + end - start))
	done < <(printf '%s\n' "$dump" | seed_strips)
	best=uncompressed
	for kind in "${classes[@]}"; do
		if [ "${total[$kind]}" -gt "${total[$best]}" ]; then
			best="$kind"
		fi
	done
	printf '%s\n' "$best"
}

# tiffdump output on stdin to "compression start end" per strip or tile.
seed_strips() {
	awk '
		function flush() {
			if (!indir) return
			for (i = 1; i <= noff && i <= ncnt; i++) print comp, off[i], off[i] + cnt[i]
			indir = 0
		}
		function values(line, arr,    v, n) {
			v = line
			sub(/^[^<]*</, "", v)
			sub(/>.*$/, "", v)
			return split(v, arr, " ")
		}
		/^Directory [0-9]+:/ { flush(); indir = 1; comp = 1; noff = 0; ncnt = 0; delete off; delete cnt; next }
		/^Compression \(259\)/ { values($0, tmp); comp = tmp[1] + 0 }
		/^(StripOffsets \(273\)|TileOffsets \(324\))/ { noff = values($0, off) }
		/^(StripByteCounts \(279\)|TileByteCounts \(325\))/ { ncnt = values($0, cnt) }
		END { flush() }
	'
}

# Sum the merged ranges in $1, clipped to $2 bytes.
free_bytes() {
	sort -n -k1,1 -- "$1" | awk -v size="$2" '
		{
			s = $1; e = $2
			if (e > size) e = size
			if (s < last) s = last
			if (e > s) { total += e - s; last = e }
		}
		END { print total + 0 }
	'
}

# Bound case $2 of seed $1 (see --help): "free" when every changed byte
# lies in the seed's uncompressed sample ranges; "clean" when libtiff reads
# it with the seed's diagnostics and every Deflate stream it touches still
# passes Adler-32; else "open". A length change is open. Sets bound.
case_bound() {
	local seed="$1" mutated="$2" size scan ranges="" start end
	size="$(wc -c <"$mutated")"
	if [ "$((size))" -ne "${seed_bytes[$seed]}" ]; then
		bound=open
		return
	fi
	# One pass over the changed offsets: the first line is "all" when each
	# lies in an uncompressed sample range, else "some"; then each Deflate
	# stream range that holds one, once.
	scan="$(cmp -l -- "$seed" "$mutated" 2>/dev/null | awk -v free="${seed_ranges[$seed]}" -v zlib="${seed_zlib[$seed]}" '
		function load(file, s, e,    line, r, n) {
			n = 0
			while ((getline line < file) > 0) { split(line, r, " "); s[n] = r[1]; e[n] = r[2]; n++ }
			return n
		}
		BEGIN { nf = load(free, fs, fe); nz = load(zlib, zs, ze); all = 1 }
		{
			off = $1 - 1
			if (all) {
				hit = 0
				for (i = 0; i < nf; i++) if (off >= fs[i] && off < fe[i]) { hit = 1; break }
				if (!hit) all = 0
			}
			for (i = 0; i < nz; i++) if (off >= zs[i] && off < ze[i]) touched[i] = 1
		}
		END {
			print (all ? "all" : "some")
			for (i = 0; i < nz; i++) if (touched[i]) print zs[i], ze[i]
		}
	')"
	if [ "${scan%%$'\n'*}" = all ]; then
		bound=free
		return
	fi
	libtiff_diag "$mutated"
	if [ "$diag" != "${seed_diag[$seed]//"$seed"/@FILE}" ]; then
		bound=open
		return
	fi
	case "$scan" in
		*$'\n'*) ranges="${scan#*$'\n'}" ;;
	esac
	while read -r start end; do
		[ -n "$start" ] || continue
		if ! zlib_ok "$mutated" "$start" "$end"; then
			bound=open
			return
		fi
	done <<<"$ranges"
	bound=clean
}
