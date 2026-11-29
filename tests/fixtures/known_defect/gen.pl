#!/usr/bin/env perl
# gen.pl OUTDIR: spec-built classic little-endian TIFFs for validate's
# KNOWN_DEFECT registry controls (Kodak MinSampleValue, Canon CR2 IFD0
# BitsPerSample, Sony ARW raw SubIFD layouts L1 to L3). Each IFD is a list of
# [tag, type, [values]] or [tag, 'ascii', "string"]; RATIONAL (type 5) values
# are numerator, denominator pairs. Entries are written in ascending tag order,
# unless the IFD sets keep_order (the Sony layouts), and values that do not fit
# in 4 bytes go out of line, word-aligned.
use strict; use warnings;
my $out = shift or die "usage: gen.pl OUTDIR\n";
my %size = (1 => 1, 2 => 1, 3 => 2, 4 => 4, 7 => 1, 8 => 2);

# Lay out IFDs (IFD0 chain plus at most one SubIFD hanging off IFD0) and a
# strip per IFD. Returns the file bytes.
sub build {
    my (%a) = @_;
    my @ifds = @{ $a{ifds} };          # each: { entries => [...], strip => bytes }
    my $sub = $a{subifd};              # optional: { entries, strip }, child of IFD0
    my @all = (@ifds, ($sub ? ($sub) : ()));
    my $buf = "II" . pack("v", 42) . pack("V", 0);
    # Strips first, right after the header.
    for my $d (@all) {
        $buf .= "\0" if length($buf) % 2;
        $d->{strip_off} = length $buf;
        $buf .= $d->{strip};
    }
    # Offsets of each IFD: compute sizes, values follow each IFD.
    my $pos = length $buf; $pos++ if $pos % 2;
    for my $d (@all) {
        my @e = $d->{keep_order} ? @{ $d->{entries} } : sort { $a->[0] <=> $b->[0] } @{ $d->{entries} };
        $d->{sorted} = \@e;
        $d->{off} = $pos;
        my $len = 2 + 12 * @e + 4;
        for my $x (@e) { my $n = vlen($x); $len += $n + ($n % 2) if $n > 4 }
        $pos += $len; $pos++ if $pos % 2;
    }
    $buf .= "\0" x ($pos - length $buf);
    for my $i (0 .. $#all) {
        my $d = $all[$i];
        my $next = ($i < $#ifds) ? $ifds[$i + 1]{off} : 0;
        $next = 0 if $sub && $d == $sub;
        my $ifd = pack("v", scalar @{ $d->{sorted} });
        my $vals = '';
        my $vstart = $d->{off} + 2 + 12 * @{ $d->{sorted} } + 4;
        for my $x (@{ $d->{sorted} }) {
            my ($tag, $type, $v) = @$x;
            $v = [ $d->{strip_off} ] if $tag == 273 && !@$v;
            $v = [ $sub->{off} ] if $tag == 330 && $sub && !@$v;
            my ($t, $bytes, $count) = encode($type, $v);
            if (length $bytes <= 4) {
                $ifd .= pack("v v V", $tag, $t, $count) . $bytes . ("\0" x (4 - length $bytes));
            } else {
                $ifd .= pack("v v V V", $tag, $t, $count, $vstart + length $vals);
                $vals .= $bytes; $vals .= "\0" if length($vals) % 2;
            }
        }
        $ifd .= pack("V", $next);
        substr($buf, $d->{off}, length($ifd) + length($vals)) = $ifd . $vals;
    }
    substr($buf, 4, 4) = pack("V", $ifds[0]{off});
    return $buf;
}
sub encode {
    my ($type, $v) = @_;
    return (2, $v . "\0", length($v) + 1) if $type eq 'ascii';
    return (5, pack("V*", @$v), @$v / 2) if $type eq '5';
    my $f = { 1 => 'C', 3 => 'v', 4 => 'V', 7 => 'C', 8 => 'v' }->{$type};
    return ($type, pack("$f*", @$v), scalar @$v);
}
sub vlen { my ($t, $type, $v) = @{ $_[0] }; return $type eq 'ascii' ? length($v) + 1 : $type eq '5' ? 4 * @$v : $size{$type} * @$v }

sub write_file { my ($name, $bytes) = @_; open my $fh, '>:raw', "$out/$name" or die; print $fh $bytes; close $fh }

# Kodak: 2x2 uncompressed YCbCr, no chroma subsampling, 8-bit, with the
# baseline XResolution and YResolution (72/1 inch), so the fixtures carry only
# the MinSampleValue pattern (validate, 2026-11-05).
sub kodak_entries {
    my (%o) = @_;
    my $spp = $o{spp} // 3;
    my @e = (
        [256, 3, [2]], [257, 3, [2]], [258, 3, [(8) x $spp]], [259, 3, [1]],
        [262, 3, [6]], [271, 'ascii', 'Kodak'], [273, 4, []], [277, 3, [$spp]],
        [278, 3, [2]], [279, 4, [4 * $spp]],
        [280, 3, [(0) x ($o{min_count} // 1)]],
        [281, 3, [(255) x ($o{max_count} // $spp)]],
        [282, 5, [72, 1]], [283, 5, [72, 1]],
        [284, 3, [1]], [296, 3, [2]], [530, 3, [1, 1]],
    );
    push @e, [338, 3, [(0) x ($spp - 3)]] if $spp > 3;
    return \@e;
}
sub kodak {
    my (%o) = @_;
    my $spp = $o{spp} // 3;
    return build(ifds => [{ entries => kodak_entries(%o), strip => chr(128) x (4 * $spp) }]);
}

# Canon: IFD0 shaped like a CR2 IFD0 (old-style JPEG preview, BitsPerSample
# for three samples, no SamplesPerPixel or PhotometricInterpretation).
sub canon_ifd0 {
    my (%o) = @_;
    my @e = (
        [256, 3, [8]], [257, 3, [8]], [258, 3, $o{bps} // [8, 8, 8]], [259, 3, [6]],
        [271, 'ascii', 'Canon'], [272, 'ascii', 'Synthetic CR2 IFD0'],
        [273, 4, []], [274, 3, [1]], [279, 4, [4]],
        [282, 5, undef], [283, 5, undef], [296, 3, [2]],
    );
    @e = grep { $_->[1] ne '5' } @e;    # no RATIONAL support needed
    push @e, @{ $o{extra} // [] };
    return \@e;
}
my $jpeg_stub = "\xFF\xD8\xFF\xD9";   # SOI EOI: old-style JPEG strip, not decoded

mkdir $out;
write_file('kodak-minsamplevalue-exemplar.tif', kodak());
write_file('kodak-minsamplevalue-near-count2.tif', kodak(min_count => 2));
write_file('kodak-minsamplevalue-near-spp4.tif', kodak(spp => 4));
write_file('kodak-minsamplevalue-near-max-short.tif', kodak(max_count => 1));
write_file('canon-cr2-ifd0-bps-exemplar.tif',
    build(ifds => [{ entries => canon_ifd0(), strip => $jpeg_stub }]));
write_file('canon-cr2-ifd0-bps-near-8-8-16.tif',
    build(ifds => [{ entries => canon_ifd0(bps => [8, 8, 16]), strip => $jpeg_stub }]));
write_file('canon-cr2-ifd0-bps-near-count2.tif',
    build(ifds => [{ entries => canon_ifd0(bps => [8, 8]), strip => $jpeg_stub }]));
# The same entry in a SubIFD: IFD0 is sound (SamplesPerPixel 3, YCbCr).
write_file('canon-cr2-ifd0-bps-near-subifd.tif',
    build(
        ifds => [{ entries => canon_ifd0(extra => [[262, 3, [6]], [277, 3, [3]], [330, 4, []]]), strip => $jpeg_stub }],
        subifd => { entries => canon_ifd0(), strip => $jpeg_stub },
    ));

# Near-match: three YCbCr IFDs; MinSampleValue is sound (count 3) in IFD0 and
# count 1 in IFD1 and IFD2, so the signature must be evaluated per IFD.
{
    my @ifds;
    for my $min_count (3, 1, 1) {
        push @ifds, { entries => kodak_entries(min_count => $min_count), strip => chr(128) x 12 };
    }
    write_file('kodak-minsamplevalue-near-one-ifd-sound.tif', build(ifds => \@ifds));
}
# Passing control: the Canon IFD0 shape with SamplesPerPixel 3 written.
write_file('canon-cr2-ifd0-bps-control-spp-present.tif',
    build(ifds => [{ entries => canon_ifd0(extra => [[277, 3, [3]]]), strip => $jpeg_stub }]));

# Sony ARW raw SubIFD layouts (owner admitted L1 to L3 on 2026-11-28; validate
# asked for these the same day). IFD0 is a sound 8x8 gray image with Make SONY
# and a SubIFDs entry. The SubIFD is an 8x8 12-bit CFA raw image whose entries
# follow the order of real ARW raw SubIFDs, trimmed to the tags that matter,
# with Compression 32767 (SHORT, count 1) and an arbitrary 96-byte payload.
# Each layout is its set of out-of-order (tag, previous tag) pairs, as finding
# 17 reports them:
#   L1 (ARW 2.1 to 2.3.2): (011A,011C) (7000,828E) (0111,7020)
#   L2 (ARW 2.3.3, 2.3.5): L1 plus (7316,C61D) (74C7,C620)
#   L3 (ARW 4.0, 4.0.1):   L1 plus (74C7,C620) (0102,C61D)
# validate's repair-to-pass sorts the SubIFD and sets Compression 32768; the
# *-repaired files are that repair, and must pass with finding 16 as the only
# remaining record about the raw image.
my %sony_raw_entry = (
    0x00FE => [4, [0]],          0x0100 => [3, [8]],        0x0101 => [3, [8]],
    0x0102 => [3, [12]],         0x0106 => [3, [32803]],    0x0111 => [4, []],
    0x0115 => [3, [1]],          0x0116 => [4, [8]],        0x0117 => [4, [96]],
    0x011A => [5, [300, 1]],     0x011B => [5, [300, 1]],   0x011C => [3, [1]],
    0x0128 => [3, [2]],          0x7000 => [3, [0]],        0x7001 => [3, [0]],
    0x7020 => [4, [0]],          0x7310 => [3, [0, 0, 0, 0]], 0x7313 => [8, [0, 0, 0, 0]],
    0x7316 => [3, [0]],          0x74C7 => [4, [0, 0]],     0x74C8 => [4, [0, 0]],
    0x828D => [3, [2, 2]],       0x828E => [1, [0, 1, 1, 2]], 0xC61D => [3, [4095]],
    0xC61F => [4, [0, 0]],       0xC620 => [4, [8, 8]],
);
my @sony_l1 = (0x00FE, 0x0100, 0x0101, 0x0102, 0x0103, 0x0106, 0x0115, 0x011C, 0x011A, 0x011B,
    0x0128, 0x828D, 0x828E, 0x7000, 0x7001, 0x7020, 0x0111, 0x0116, 0x0117);
my %sony_order = (
    l1 => [@sony_l1],
    l2 => [@sony_l1, 0x7310, 0x7313, 0xC61D, 0x7316, 0xC61F, 0xC620, 0x74C7, 0x74C8],
    l3 => [(grep { $_ != 0x0102 } @sony_l1), 0x7310, 0x7313, 0x7316, 0xC61F, 0xC620, 0x74C7, 0x74C8, 0xC61D, 0x0102],
);
# The raw SubIFD with entries in `order` (sorted when `sorted`), Compression `comp`.
sub sony_raw {
    my (%o) = @_;
    my @order = @{ $o{order} };
    @order = sort { $a <=> $b } @order if $o{sorted};
    my @e = map { $_ == 0x0103 ? [$_, 3, [$o{comp} // 32767]] : [$_, @{ $sony_raw_entry{$_} }] } @order;
    return { entries => \@e, keep_order => 1, strip => $o{strip} // ("\x5A" x 96) };
}
sub sony_ifd0 {
    my (%o) = @_;
    return [
        [256, 3, [8]], [257, 3, [8]], [258, 3, [8]], [259, 3, [$o{comp} // 1]], [262, 3, [1]],
        [271, 'ascii', $o{make} // 'SONY'], [272, 'ascii', $o{model} // 'Synthetic ARW'],
        [273, 4, []], [277, 3, [1]], [278, 3, [8]], [279, 4, [64]],
        [282, 5, [72, 1]], [283, 5, [72, 1]], [296, 3, [2]], [330, 4, []],
        @{ $o{extra} // [] },
    ];
}
sub sony {
    my (%o) = @_;
    my $ifd0 = { entries => sony_ifd0(%{ $o{ifd0} // {} }), strip => chr(128) x 64 };
    return build(ifds => [$ifd0], subifd => sony_raw(%{ $o{raw} }));
}
for my $l (qw(l1 l2 l3)) {
    my $model = 'Synthetic ARW ' . uc $l;
    write_file("sony-arw-$l-exemplar.tif", sony(ifd0 => { model => $model }, raw => { order => $sony_order{$l} }));
    write_file("sony-arw-$l-repaired.tif", sony(ifd0 => { model => $model }, raw => { order => $sony_order{$l}, sorted => 1, comp => 32768 }));
}
# Near-matches, each from L1.
# A pair missing: StripOffsets moved ahead of SamplesPerPixel, 7020 at the end.
write_file('sony-arw-near-pair-missing.tif', sony(raw => { order => [0x00FE, 0x0100, 0x0101, 0x0102, 0x0103, 0x0106,
    0x0111, 0x0115, 0x0116, 0x0117, 0x011C, 0x011A, 0x011B, 0x0128, 0x828D, 0x828E, 0x7000, 0x7001, 0x7020] }));
# An extra pair: StripByteCounts ahead of RowsPerStrip, (0116,0117).
write_file('sony-arw-near-extra-pair.tif', sony(raw => { order => [@sony_l1[0 .. 16], 0x0117, 0x0116] }));
# A pair outside the SubIFD: (011A,011C) moves to IFD0, which writes
# PlanarConfiguration ahead of XResolution; the SubIFD has the other two.
{
    my $ifd0 = { entries => sony_ifd0(), strip => chr(128) x 64, keep_order => 1 };
    my @e = sort { $a->[0] <=> $b->[0] } @{ $ifd0->{entries} }, [284, 3, [1]];
    my ($planar) = grep { $_->[0] == 284 } @e;
    @e = grep { $_->[0] != 284 } @e;
    my ($xres) = grep { $e[$_][0] == 282 } 0 .. $#e;
    splice @e, $xres, 0, $planar;
    $ifd0->{entries} = \@e;
    write_file('sony-arw-near-pair-outside.tif', build(ifds => [$ifd0], subifd => sony_raw(order => [0x00FE, 0x0100, 0x0101,
        0x0102, 0x0103, 0x0106, 0x0115, 0x011A, 0x011B, 0x011C, 0x0128, 0x828D, 0x828E, 0x7000, 0x7001, 0x7020, 0x0111, 0x0116, 0x0117])));
}
write_file('sony-arw-near-compression-32766.tif', sony(raw => { order => $sony_order{l1}, comp => 32766 }));
# Compression 32767 in IFD0; the SubIFD keeps the L1 pairs as an uncompressed
# 12-bit raster (96 bytes for 8x8).
write_file('sony-arw-near-32767-in-ifd0.tif', sony(ifd0 => { comp => 32767 }, raw => { order => $sony_order{l1}, comp => 1 }));
# Further registry controls (validate's known_defect_state.md item 10).
write_file('sony-arw-near-make-not-sony.tif', sony(ifd0 => { make => 'Minolta' }, raw => { order => $sony_order{l1} }));
write_file('sony-arw-near-pairs-without-32767.tif', sony(raw => { order => $sony_order{l1}, comp => 32769 }));
write_file('sony-arw-near-32767-without-pairs.tif', sony(raw => { order => $sony_order{l1}, sorted => 1 }));
