#!/usr/bin/env perl
# look NAME... : print each definition whole, its imports, its callers and the nearest test.
use strict; use warnings; use utf8;

binmode STDOUT, ':utf8';
utf8::decode($_) for @ARGV;
my @names = @ARGV;
my ($BIG, %BUDGET) = (130, defs => 10500, uses => 2000, tests => 2500);
my @SKIP = ('secrets/**', '.env*', '*.{pem,key,age}', '*.sops.*', '*.lock', '{package-lock.json,pnpm-lock.yaml,go.sum}', '*.min.*');
my $WORDS = qr/(?:(?:pub(?:\([^)]*\))?|export|default|async|static|public|private|protected|abstract|final|unsafe|const)\s+)*/;
my $KINDS = qr/(?:func(?:\s*\([^)]*\))?|def|class|type|fn|struct|enum|trait|impl|interface|function|macro_rules!|mod)\s+/;
my $TEST = qr{(^|/)(tests?|__tests__|spec)/|[._-](test|spec)\.|(^|/)test_};
my %src;

sub def_re {
    my $n = quotemeta shift;
    return qr/^\s*$WORDS$KINDS$n\b
        |^(?:export\s+)?(?:const|let|var|static)\s+(?:mut\s+)?$n\b
        |^\s*(?:async\s+)?$n\s*\([^)]*\)\s*\{
        |^\s*[\w."\$-]*\b$n\s*=\s*(?:function|rec\b|''|\{|\[|\w+:|[\w.]*mk\w+\b|(?:async\s*)?[\w(][^=]*=>)
        |^$n\s*[:=]/x;
}

sub text { my $s = shift; utf8::decode($s); $s =~ s/\r\n?/\n/g; return $s }

sub lines_of {
    my $p = shift;
    return $src{$p} //= do {
        my $s = '';
        if (open my $f, '<:raw', $p) { local $/; $s = text(<$f> // '') }
        [split /\n/, $s, -1];
    };
}

sub indent { $_[0] =~ /^(\s*)/; return length $1 }

# The block that starts at line $i, by indentation, with the comments above it.
sub block {
    my ($p, $i) = @_;
    my $L = lines_of($p); my $ind = indent($L->[$i]); my $j = $i + 1;
    while ($j < @$L) {
        my $l = $L->[$j]; my $d = indent($l);
        last unless $l !~ /\S/ || $d > $ind || $d == $ind && $l =~ /^\s*(?:[)\]}{]|where\b|'')/;
        $j++;
        last if $d == $ind && $l =~ /^\s*(?:[)\]}]+|'')[;,)]*\s*$/;
    }
    $j-- while $j > $i + 1 && $L->[$j - 1] !~ /\S/;
    $i-- while $i && indent($L->[$i - 1]) == $ind && $L->[$i - 1] =~ m{^\s*(?:@|//|#|\*|/\*)};
    return ($i, $j);
}

sub owner {
    my ($p, $i) = @_; my $L = lines_of($p);
    $i-- while $i && ($L->[$i] !~ /\S/ || $L->[$i] =~ /^[ \t)\]}]/);
    return $i;
}

# Lines $a to $b; a long block keeps its head and the lines around the requested names.
sub show {
    my ($p, $from, $to, $limit) = @_; $limit //= $BIG;
    my $L = lines_of($p); my @keep = $from .. $to - 1;
    if ($to - $from > $limit) {
        my $any = join '|', map quotemeta, @names;
        my @hit = grep { $L->[$_] =~ /\b(?:$any)\b/ } @keep;
        splice @hit, 8 if @hit > 8;
        my %k;
        for my $h ($from + 4, @hit) { $k{$_} = 1 for max($from, $h - 4) .. min($to, $h + 8) - 1 }
        @keep = sort { $a <=> $b } keys %k;
    }
    my @out = "## $p:" . ($from + 1) . "-$to"; my $last = $from - 1;
    for my $k (@keep) {
        push @out, '  … ' . ($k - $last - 1) . ' lines' if $k != $last + 1;
        push @out, ($k + 1) . "\t" . substr($L->[$k], 0, 200); $last = $k;
    }
    push @out, '  … ' . ($to - $last - 1) . ' lines' if $last < $to - 1;
    return join "\n", @out;
}

sub max { $_[0] > $_[1] ? $_[0] : $_[1] }
sub min { $_[0] < $_[1] ? $_[0] : $_[1] }
sub stem { my $p = shift; $p =~ s{(?<=[^/.])\.[^./]*$}{}; return $p }
sub dir { return $_[0] =~ m{^(.*)/} ? $1 : '' }
sub bare { my $p = stem(shift); $p =~ s{[._-]?(?:test|spec)$|(?<=/)test_}{}g; return $p }
sub uniq { my %s; return grep { !$s{$_}++ } @_ }

sub fit {
    my ($size, @parts) = @_; my $t = join "\n\n", @parts;
    return $t if length $t <= $size;
    $t = substr $t, 0, $size; $t =~ s/\n[^\n]*\z//;
    return "$t\n… cut, ask for fewer names";
}

my (@defs, @uses, @tests, %seen);
for my $n (@names) {
    utf8::encode(my $arg = $n);
    open my $rg, '-|', 'rg', qw(-nwF --no-heading --null --max-columns 400 --max-filesize 1M), (map { ('-g', "!$_") } @SKIP), '--', $arg, '.' or die "rg: $!\n";
    my @hits = do { local $/; split /\n/, text(<$rg> // '') };
    close $rg; exit 2 if $? >> 8 > 1;
    my $re = def_re($n);
    for (@hits) {
        my ($p, $i, $t) = /^([^\0]*)\0(\d+):(.*)$/s or next;
        $p =~ s{^\./}{}; $i--;
        my $is_def = $t =~ $re;
        if ($p =~ $TEST) { push @tests, [$p, block($p, $is_def ? $i : owner($p, $i))] if @tests < 300 }
        elsif (!$is_def) { $t =~ s/^\s+|\s+$//g; push @uses, "$p:" . ($i + 1) . ': ' . substr $t, 0, 150 }
        elsif (!$seen{"$p\0$i"}++) { push @defs, [$p, block($p, $i), $n] }
    }
}

# A name defined in many files: keep the files that define most of the requested names, list the rest.
my (%per, %top, %count);
$per{$_->[0]}{$_->[3]} = 1 for @defs;
for (@defs) { $count{$_->[3]}++; $top{$_->[3]} = max($top{$_->[3]} // 0, scalar keys %{$per{$_->[0]}}) }
my $far = sub { my $d = shift; $count{$d->[3]} > 2 && keys %{$per{$d->[0]}} < $top{$d->[3]} };
unshift @uses, map { "$_->[0]:" . ($_->[1] + 1) . ": also defines $_->[3]" } grep { $far->($_) } @defs;
@defs = grep { !$far->($_) } @defs;
splice @defs, 12 if @defs > 12;

my @parts;
for my $p (uniq(map { $_->[0] } @defs)) {
    my $go = $p =~ /\.go$/;
    my @imp = grep { /^\s*(?:import|from|use|require)\b/ || $go && m{^\s+(?:\w+ )?"[\w./-]+"$} } grep { defined } @{lines_of($p)}[0 .. 59];
    s/^\s+|\s+$//g for @imp = map { "$_" } @imp;
    splice @imp, 25 if @imp > 25;
    push @parts, "## $p imports: " . join '; ', @imp if @imp;
    push @parts, map { show(@$_[0 .. 2]) } grep { $_->[0] eq $p } @defs;
}
my %stems = map { stem($_->[0]) => 1 } @defs; my %dirs = map { dir($_) => 1 } keys %stems;
my @near = map { $_->[1] } sort { $a->[0][0] <=> $b->[0][0] || $a->[0][1] <=> $b->[0][1] || $a->[0][2] <=> $b->[0][2] || $a->[2] <=> $b->[2] }
    map { my $t = $tests[$_]; [[$stems{bare($t->[0])} ? 0 : 1, $dirs{dir($t->[0])} ? 0 : 1, $t->[2] - $t->[1]], $t, $_] } 0 .. $#tests;
my %file; my @best = grep { !$file{$_->[0]}++ } @near; splice @best, 2 if @best > 2;

my @out;
push @out, fit($BUDGET{defs}, @parts) if @parts;
if (@uses) { my $n = @uses; push @out, fit($BUDGET{uses}, join "\n", '## used at', $n > 20 ? (@uses[0 .. 19], '… ' . ($n - 20) . ' more') : @uses) }
push @out, fit($BUDGET{tests}, map { '## test ' . substr show(@$_, 35), 3 } @best) if @best;
print @out ? join("\n\n", @out) : "nothing found: @names", "\n";
