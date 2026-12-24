#! /usr/bin/env perl
use warnings;
use strict;

# The main loop sleeps till the start of the next timeslot by the precise clock
# (Time::HiRes::time), and the second of time() changes up to a kernel tick later.
# A pass of the loop in between must take the slot which has started, not the previous
# one: otherwise it finds the block of "this" slot made already and sleeps through
# the new slot, so a quiet node makes no block in it at all (reproduced in real time
# 2026-12-24: 4 runs of 10 lost a slot of 4).
# The clock of the test moves only in select(): it returns a bit later than its timeout
# is over, and time() is behind the precise clock by a tick, so each wake up at the
# start of a slot is in the interval where time() still shows the previous second.
# The block of a slot is made either after a random delay or, when a block of a peer
# in a past slot is to be contested, at once: then generate() is called while time()
# is behind, and it must not take the slot for a future one.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use constant {
    TICK       => 0.004,  # time() changes its second that much later than the precise clock
    WAKE_DELAY => 0.0005, # select() returns that much after its timeout is over
    SLOTS      => 20,
};

my $now; # the precise clock
BEGIN {
    require Time::HiRes;
    require Sys::Syslog; # it has select() of a bareword handle, which is not compiled once select() is replaced
    $now = Time::HiRes::time();
    no warnings 'redefine';
    # installed before the modules of the node are compiled
    *Time::HiRes::time = sub () { $now };
    *CORE::GLOBAL::time = sub () { int($now - TICK) };
    *CORE::GLOBAL::select = sub {
        @_ == 4 or return CORE::select($_[0]);
        $now += ($_[3] > 0 ? $_[3] : 0) + WAKE_DELAY;
        $_ = "" foreach grep { defined } @_[0 .. 2]; # nothing is ready
        return 0;
    };
}

use Test::More;
use Test::MockModule;

use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::ProtocolState qw(mempool_synced blockchain_synced);
use QBitcoin::Block;
use QBitcoin::Wallet;
use QBitcoin::Generate;
use QBitcoin::Generate::Control;
use QBitcoin::Network;

$config->{pinned_only} = 1; # no outgoing connections
$config->{genesis} = 1;     # synced without peers
$config->{generate} = 1;

# The block of the current slot is made already, the loop is in the middle of the slot
my $blockchain_time = timeslot($now);
$now = $blockchain_time + 0.3 * BLOCK_INTERVAL;
QBitcoin::Generate::Control->generated_time($blockchain_time);
my $first_slot = $blockchain_time + BLOCK_INTERVAL;
my $end = $first_slot + SLOTS * BLOCK_INTERVAL;

sub at_once { $_[0] / BLOCK_INTERVAL % 2 }

my $wallet = Test::MockModule->new('QBitcoin::Wallet');
$wallet->mock(signing_available => sub { 1 });
my $block = Test::MockModule->new('QBitcoin::Block');
$block->mock(blockchain_time => sub { $blockchain_time });
my $generate = Test::MockModule->new('QBitcoin::Generate');
# A block of a peer in a past slot waits to be contested in each second slot
$generate->mock(contest_pending_past => sub { at_once($_[1]) });
# generate() itself is not mocked; this is where it goes after its check of the time
my %made; # slot => [ precise time, time() ]
$generate->mock(contest_level => sub {
    my ($class, $level, $timeslot) = @_;
    $made{$timeslot} //= [ $now, time() ];
    QBitcoin::Generate::Control->generated_time($timeslot);
    $blockchain_time = $timeslot;
    return 1;
});
my $network = Test::MockModule->new('QBitcoin::Network');
$network->mock($_ => sub { [] }) foreach qw(bind_addr bind_rpc_addr bind_rest_addr);
my $passes = 0;
# Called once per pass of the main loop, before select()
$network->mock(cleanup_peers => sub {
    die "done\n" if $now >= $end;
    die "the loop spins\n" if ++$passes > 10 * SLOTS;
    QBitcoin::Generate::Control->generate_level(1);
});

mempool_synced(1);
blockchain_synced(1);
QBitcoin::Generate::Control->generate_level(1);
alarm(60);
eval { QBitcoin::Network->main_loop() };
is($@, "done\n", "main loop was running over " . SLOTS . " timeslots");
alarm(0);

my ($at_once, $delayed, $behind) = (0, 0, 0);
for (my $slot = $first_slot; $slot < $end; $slot += BLOCK_INTERVAL) {
    my $made = $made{$slot};
    if (!$made) {
        diag(sprintf("no block in the slot %u (+%u)", $slot, $slot - $first_slot));
    }
    elsif ($made->[0] >= $slot + BLOCK_INTERVAL) {
        diag(sprintf("the block of the slot %u (+%u) is made %.4f s after the slot start",
            $slot, $slot - $first_slot, $made->[0] - $slot));
    }
    elsif (at_once($slot)) {
        $at_once++ if $made->[0] - $slot < 2 * WAKE_DELAY;
        $behind++ if $made->[1] < $slot;
    }
    else {
        $delayed++;
    }
}
my $at_once_slots = grep { at_once($first_slot + $_ * BLOCK_INTERVAL) } 0 .. SLOTS - 1;
is($delayed, SLOTS - $at_once_slots, "each slot with the delay has got its block within the slot");
is($at_once, $at_once_slots, "each slot with a block to contest has got its block at the slot start");
is($behind, $at_once_slots, "...while time() was still in the previous slot");
cmp_ok($passes, '<=', 2 * SLOTS + 2, "the loop does not spin");

done_testing();
