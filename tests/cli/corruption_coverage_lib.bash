# shellcheck shell=bash
# Shared by tests/cli/corruption_coverage_test and
# tests/cli/corruption_coverage_floors_test: the sandbox, assertions,
# run_subject, and fakes for corruption-reader, tiffz, tiffdump, tiffinfo
# and pigz. Sourced, not run; $0 is the sourcing test in tests/cli.

set -u

root="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
subject="$root/corruption-coverage"
failures=0
sandbox="$(mktemp -d "${TMPDIR:-/tmp}/tiffz-corruption-coverage.XXXXXX")"

cleanup() {
	case "$sandbox" in
		"${TMPDIR:-/tmp}"/tiffz-corruption-coverage.*) rm -rf -- "$sandbox" ;;
	esac
}
trap cleanup EXIT

fail() {
	printf 'FAIL: %s\n' "$1" >&2
	failures=$((failures + 1))
}

assert_equal() {
	local label="$1" expected="$2" actual="$3"
	if [ "$actual" != "$expected" ]; then
		fail "$label"
		printf '  expected: %q\n' "$expected" >&2
		printf '  actual:   %q\n' "$actual" >&2
	fi
}

assert_contains() {
	local label="$1" haystack="$2" needle="$3"
	if [[ "$haystack" != *"$needle"* ]]; then
		fail "$label"
		printf '  missing: %q\n' "$needle" >&2
	fi
}

assert_not_contains() {
	local label="$1" haystack="$2" needle="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		fail "$label"
		printf '  unexpected: %q\n' "$needle" >&2
	fi
}

run_subject() {
	local out="$sandbox/out" err="$sandbox/err"
	: >"$out"
	: >"$err"
	"$subject" "$@" >"$out" 2>"$err"
	subject_status=$?
	subject_out="$(cat "$out")"
	subject_err="$(cat "$err")"
}

if [ ! -x "$subject" ]; then
	fail "corruption-coverage is missing or not executable"
	printf '%d failure(s)\n' "$failures" >&2
	exit 1
fi

# --- fakes -------------------------------------------------------------

bindir="$sandbox/bin"
mkdir -p "$bindir"
cat >"$bindir/corruption-reader" <<'EOF'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "--about" ]; then
	printf '%s (test/fake)\n' "${FAKE_ABOUT:-corruption-reader 0.0.0-fake: test}"
	exit 0
fi
if [ "${1:-}" = "profile" ] && [ "${2:-}" = "show" ]; then
	printf '{"name":"%s"%s}\n' "${3:-}" "${FAKE_PROFILE_SALT:+,\"salt\":$FAKE_PROFILE_SALT}"
	exit 0
fi
if [ "${1:-}" = "draw" ]; then
	printf '{"record":2,"rng":"%s","case_derivation":"fake case seed v1","round":0}\n' "${FAKE_RNG:-fake drbg v1}"
	exit 0
fi
log="${FAKE_READER_LOG:?}"
printf '%s\n' "$*" >>"$log"
profile=""
master=""
round=""
count=""
tmpdir=""
report=""
seed=""
prev=""
for arg in "$@"; do
	case "$prev" in
		--master) master="$arg" ;;
		--round) round="$arg" ;;
		--count) count="$arg" ;;
		--tmp-dir) tmpdir="$arg" ;;
		--report) report="$arg" ;;
	esac
	case "$arg" in
		--master|--round|--count|--tmp-dir|--report) prev="$arg"; continue ;;
	esac
	prev=""
	if [ "$arg" = "corrupt" ]; then
		expect_profile=1
		continue
	fi
	if [ "${expect_profile:-0}" = 1 ]; then
		profile="$arg"
		expect_profile=0
	fi
	case "$arg" in
		--*) ;;
		*) seed="$arg" ;;
	esac
done
if [ -z "$profile" ] || [ -z "$tmpdir" ] || [ -z "$report" ] || [ -z "$seed" ]; then
	printf 'fake reader: missing args\n' >&2
	exit 2
fi
: >"$report"
i=0
any_noop=0
while [ "$i" -lt "$count" ]; do
	r=$((round + i))
	if [ "$profile" = "nuke" ] && [ "${FAKE_MODE:-all-detect}" = "mixed" ]; then
		printf '{"report":1,"item":%d,"round":%d,"status":"noop","noop":"too_small","emitted":false,"record":{}}\n' \
			"$i" "$r" >>"$report"
		any_noop=1
	else
		out="$tmpdir/cr-${profile}-r${r}-fake.tiff"
		{ printf 'X'; tail -c +2 -- "$seed"; } >"$out"
		printf '%s\n' "$out"
		printf '{"report":1,"item":%d,"round":%d,"status":"applied","noop":null,"emitted":true,"record":{"profile":{"name":"%s"}}}\n' \
			"$i" "$r" "$profile" >>"$report"
	fi
	i=$((i + 1))
done
if [ "$any_noop" -eq 1 ]; then
	exit 3
fi
exit 0
EOF
cat >"$bindir/tiffz" <<'EOF'
#!/usr/bin/env bash
set -u
path=""
for arg in "$@"; do
	case "$arg" in
		--json|validate) ;;
		*) path="$arg" ;;
	esac
done
findings='[]'
case "$path" in
	*"/cr-sniper-"*) code=1 ;;
	*"/cr-bolter-"*) code=4 ;;
	*"/cr-shotgun-"*) code=0 ;;
	*"/cr-nuke-"*) code=1 ;;
	*)
		if [ "${FAKE_MODE:-all-detect}" = "reject-seed" ]; then
			code=1
		else
			code=0
		fi
		;;
esac
if [ "${FAKE_MODE:-all-detect}" = "finding" ]; then
	case "$path" in
		*"/cr-sniper-"*)
			code=0
			findings='[{"source":1,"code":13,"verdict":0}]'
			;;
		*"/cr-bolter-"*)
			code=0
			findings='[{"source":1,"code":16,"verdict":2}]'
			;;
	esac
fi
if [ "${FAKE_MODE:-all-detect}" = "all-detect" ]; then
	case "$path" in
		*"/cr-"*) code=1 ;;
	esac
fi
# FAKE_UNDETECT lists cases (e.g. "sniper-r3") that are accepted.
for miss in ${FAKE_UNDETECT:-}; do
	case "$path" in
		*"/cr-$miss-fake.tiff") code=0; findings='[]' ;;
	esac
done
printf '{"status":"fake","path":"%s","error":%d,"ifds":0,"findings":%s}\n' "$path" "$code" "$findings"
exit "$code"
EOF
chmod +x "$bindir/corruption-reader" "$bindir/tiffz"
cat >"$bindir/tiffdump" <<'EOF2'
#!/usr/bin/env bash
# Fake libtiff tiffdump: describes the seed per FAKE_LAYOUT. Like the real
# one, it shortens arrays with " ..." unless -m raises the item limit.
set -u
full=0
path=""
while [ "$#" -gt 0 ]; do
	case "$1" in
		-m) full=1; shift 2 ;;
		*) path="$1"; shift ;;
	esac
done
ifd() {
	# $1 directory  $2 compression  $3 offsets  $4 counts
	local n offs cnts
	n="$(printf '%s\n' "$3" | wc -w)"
	offs="$3"
	cnts="$4"
	if [ "$full" -eq 0 ] && [ "$n" -gt 1 ]; then
		offs="${3%% *} ..."
		cnts="${4%% *} ..."
	fi
	printf 'Directory %s: offset 8 (0x8) next 0 (0)\n' "$1"
	printf 'Compression (259) SHORT (3) 1<%s>\n' "$2"
	printf 'StripOffsets (273) LONG (4) %s<%s>\n' "$n" "$offs"
	printf 'StripByteCounts (279) LONG (4) %s<%s>\n' "$n" "$cnts"
}
if [ "${FAKE_LAYOUT:-deflate}" = broken ]; then
	printf '%s: Not a TIFF file\n' "$path" >&2
	exit 1
fi
printf '%s:\nMagic: 0x4949 <little-endian> Version: 0x2a <ClassicTIFF>\n' "$path"
case "${FAKE_LAYOUT:-deflate}" in
	uncompressed-all) ifd 0 1 0 3 ;;
	uncompressed-tail) ifd 0 1 2 1 ;;
	two-strips) ifd 0 1 "0 2" "1 1" ;;
	lzw) ifd 0 5 0 3 ;;
	deflate) ifd 0 8 0 3 ;;
	deflate-tail) ifd 0 8 2 1 ;;
	lerc) ifd 0 34887 0 3 ;;
	zstd) ifd 0 50000 0 6 ;;
	majority) ifd 0 1 2 1; ifd 1 5 0 2 ;;
	tie-unchecked) ifd 0 8 0 1; ifd 1 5 1 1 ;;
	tie-uncompressed) ifd 0 8 0 1; ifd 1 1 1 1 ;;
esac
EOF2
cat >"$bindir/tiffinfo" <<'EOF2'
#!/usr/bin/env bash
# Fake libtiff tiffinfo -D: the seed reads cleanly; a case reads per FAKE_LIBTIFF.
set -u
path="${!#}"
if [ "${FAKE_LIBTIFF:-clean}" = warn-always ]; then
	printf '%s: Warning, unknown field with tag 33550\n' "$path" >&2
	exit 0
fi
case "$path" in
	*"/cr-"*) mode="${FAKE_LIBTIFF:-clean}" ;;
	*) mode=clean ;;
esac
if [ "$mode" = error ]; then
	printf 'TIFFReadEncodedStrip: %s: Read error on strip 0\n' "$path" >&2
	exit 1
fi
exit 0
EOF2
cat >"$bindir/pigz" <<'EOF2'
#!/usr/bin/env bash
# Fake pigz -dc: with FAKE_PIGZ=mismatch, a stream the fake reader rewrote
# (first byte X) fails its Adler-32 check.
set -u
first="$(head -c 1)"
cat >/dev/null
if [ "${FAKE_PIGZ:-ok}" = mismatch ] && [ "$first" = X ]; then
	printf 'pigz: skipping: <stdin>: corrupted -- adler32 mismatch\n' >&2
	exit 1
fi
exit 0
EOF2
chmod +x "$bindir/tiffdump" "$bindir/tiffinfo" "$bindir/pigz"
export PATH="$bindir:$PATH"

seedfile="$sandbox/seeds"
printf '%s\n' "$sandbox/seed-a.tiff" >"$seedfile"
printf 'ok\n' >"$sandbox/seed-a.tiff"
export FAKE_READER_LOG="$sandbox/reader.log"
: >"$FAKE_READER_LOG"
