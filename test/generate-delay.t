#! /usr/bin/env perl
use warnings;
use strict;

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use QBitcoin::Const;
use QBitcoin::Generate::Control;

# Randomized in-slot generation delay: gen_time($slot) = $slot + BLOCK_INTERVAL*(1-sqrt(rand)),
# chosen once per slot. Used by the main loop to wait a bit (unpredictably) after the slot
# start before producing the block. If the previous generation has ended inside the slot,
# the delay is counted from its end and takes the same part of the rest of the slot; if it
# has ended in the second half of the slot, there is no moment in this slot at all.

my $C    = 'QBitcoin::Generate::Control';
my $slot = 1000;

my $t = $C->gen_time($slot);
ok($t > $slot && $t < $slot + BLOCK_INTERVAL, "gen_time falls strictly inside the slot");
is($C->gen_time($slot), $t, "memoized: same slot returns the same moment");

my $t2 = $C->gen_time($slot + BLOCK_INTERVAL);
ok($t2 > $slot + BLOCK_INTERVAL && $t2 < $slot + 2 * BLOCK_INTERVAL,
    "a new slot re-rolls a fresh moment inside that slot");

# Distribution: small delays should dominate. E[1 - sqrt(U)] = 1 - 2/3 = 1/3 of the slot.
my $n   = 5000;
my $s   = 100000;
my $sum = 0;
my $first_quarter = 0;
for (1 .. $n) {
    my $d = $C->gen_time($s) - $s;
    $sum += $d;
    $first_quarter++ if $d < BLOCK_INTERVAL / 4;
    $s += BLOCK_INTERVAL;
}
my $mean = $sum / $n / BLOCK_INTERVAL;
ok($mean > 0.27 && $mean < 0.40, "mean delay is about 1/3 of the slot (got $mean)");
# P(d < BI/4) = 1 - (1 - 1/4)^2 = 1 - 9/16 = 7/16 ~ 0.44 -> small delays are common
ok($first_quarter / $n > 0.35, "small delays (< quarter slot) are common");

# The previous generation has run into the slot: the node was not listening to the network
# till its end, so the delay starts there and not at the slot start
my $late = 0.4 * BLOCK_INTERVAL;
my ($inside, $rest_sum) = (0, 0);
for (1 .. $n) {
    $C->generation_end($s + $late);
    my $at = $C->gen_time($s);
    $inside++ if $at > $s + $late && $at < $s + BLOCK_INTERVAL;
    $rest_sum += ($at - $s - $late) / (BLOCK_INTERVAL - $late);
    $s += BLOCK_INTERVAL;
}
is($inside, $n, "after a generation ended inside the slot the moment is between its end and the slot end");
my $rest_mean = $rest_sum / $n;
ok($rest_mean > 0.27 && $rest_mean < 0.40, "mean delay is about 1/3 of the rest of the slot (got $rest_mean)");

# The generation ended before the slot start: nothing changes, the delay is from the slot start
my ($from_start, $early) = (0, 0);
for (1 .. $n) {
    $C->generation_end($s - 0.3 * BLOCK_INTERVAL);
    my $d = $C->gen_time($s) - $s;
    $from_start++ if $d > 0 && $d < BLOCK_INTERVAL;
    $early++ if $d < BLOCK_INTERVAL / 4;
    $s += BLOCK_INTERVAL;
}
is($from_start, $n, "a generation ended before the slot does not move the moment out of the slot");
ok($early / $n > 0.35, "...and the delay is still counted from the slot start");

# The generation ended in the second half of the slot: the rest of it is too short to get
# the blocks made by the others meanwhile, so the slot is skipped
my $skipped = 0;
for (1 .. 100) {
    $C->generation_end($s + 0.5 * BLOCK_INTERVAL + 0.001 + rand(0.5 * BLOCK_INTERVAL - 0.001));
    $skipped++ if !defined($C->gen_time($s));
    $s += BLOCK_INTERVAL;
}
is($skipped, 100, "no generation moment in a slot whose second half the previous generation has ended in");
$C->generation_end($s + 0.5 * BLOCK_INTERVAL);
ok(defined($C->gen_time($s)), "...and there is one when it has ended exactly in the middle");
$s += BLOCK_INTERVAL;
my $next = $C->gen_time($s);
ok(defined($next) && $next > $s && $next < $s + BLOCK_INTERVAL, "the slot after the skipped one has its moment again");
$s += BLOCK_INTERVAL;

# Chosen once per slot: a generation which ends later in the same slot (regeneration on
# a new transaction or on a branch switch) neither postpones the moment nor cancels it
$C->generation_end($s - 1);
my $chosen = $C->gen_time($s);
$C->generation_end($s + 0.9 * BLOCK_INTERVAL);
is($C->gen_time($s), $chosen, "a generation ended later in the same slot does not re-roll the moment");
$s += BLOCK_INTERVAL;

# ...and a skipped slot stays skipped
$C->generation_end($s + 0.9 * BLOCK_INTERVAL);
$C->gen_time($s);
$C->generation_end($s - 1);
ok(!defined($C->gen_time($s)), "a skipped slot stays skipped");
$s += BLOCK_INTERVAL;

# The moment is asked for a slot which was over when the generation ended: no block in it
$C->generation_end($s + BLOCK_INTERVAL + 1);
ok(!defined($C->gen_time($s)), "no moment in a slot which was over when the generation ended");

done_testing();
