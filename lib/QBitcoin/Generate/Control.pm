package QBitcoin::Generate::Control;
use warnings;
use strict;

use QBitcoin::Const;

my $GENERATED_TIME;
my $GENERATE_LEVEL;
my $GENERATE_ENABLED;  # runtime block-generation flag; initialized from the config at startup, togglable via RPC/REST
my ($GEN_SLOT, $GEN_AT); # memoized randomized in-slot generation moment
my $GENERATION_END;     # wall-clock moment the last block generation has ended
my $START_SLOT;        # timeslot the node started generating in; never (re)stake it or earlier
my %PUBLISHED_STAKE;   # $timeslot => { $utxo_key => $stake_tx_hash } — stakes we have committed/published

sub generated_time {
    my $class = shift;
    $GENERATED_TIME = $_[0] if @_;
    return $GENERATED_TIME;
}

# Height of a block that filled a slot empty in our branch before the current timeslot.
# Set by QBitcoin::Block::Receive on a best-branch switch, consumed (and reset) by the
# next QBitcoin::Generate::generate() call, which tries to contest that block on weight.
# Keep the lowest pending target.
sub generate_level {
    my $class = shift;
    if (@_ && (!defined($GENERATE_LEVEL) || !defined($_[0]) || $_[0] < $GENERATE_LEVEL)) {
        $GENERATE_LEVEL = $_[0];
    }
    return $GENERATE_LEVEL;
}

sub generate_new {
    my $class = shift;
    undef $GENERATED_TIME;
}

# Whether block generation (staking) is enabled. Note that generation also needs
# the wallet keys available for signing: the main loop checks
# generate_enabled && QBitcoin::Wallet->signing_available.
sub generate_enabled {
    my $class = shift;
    $GENERATE_ENABLED = $_[0] ? 1 : 0 if @_;
    return $GENERATE_ENABLED;
}

# The wall-clock moment the last block generation has ended, i.e. the node has returned to
# the network: while a block is being generated the node neither reads nor answers
sub generation_end {
    my $class = shift;
    $GENERATION_END = $_[0] if @_;
    return $GENERATION_END;
}

# The wall-clock moment within $timeslot at which we should produce our block. A fresh
# random delay (1 - sqrt(rand)) of the time we have in the slot, chosen once per slot:
# small delays are most likely, the very end of the slot is very unlikely. The
# delay makes our timing unpredictable and lets us wait for peers' blocks / more
# transactions before committing our single per-slot stake. Local policy only, not
# consensus, so plain rand() is fine and the value must NOT be reproducible.
# The delay is the time we listen to the network before the block, so it is counted from
# the slot start only if we were listening then. When the previous generation has run
# into this slot the node was deaf till its end, and the delay is counted from that
# moment, within the rest of the slot. Otherwise a node whose generation takes longer
# than the slot would start the next one at once, again and again, never getting the
# blocks made by the others meanwhile, and would stay on a branch of its own.
# When that generation has ended in the second half of the slot, the rest of the slot is
# too short for this (a block takes two exchanges with a peer, a branch takes more), so
# no block is produced in this slot: returns undef, and the node listens till the next one.
sub gen_time {
    my $class = shift;
    my ($timeslot) = @_;
    if (!defined($GEN_SLOT) || $GEN_SLOT != $timeslot) {
        $GEN_SLOT = $timeslot;
        my $slot_end = $timeslot + BLOCK_INTERVAL;
        my $from = defined($GENERATION_END) && $GENERATION_END > $timeslot ? $GENERATION_END : $timeslot;
        if ($from > $timeslot + BLOCK_INTERVAL / 2) {
            undef $GEN_AT;
        }
        else {
            $GEN_AT = $from + ($slot_end - $from) * (1 - sqrt(rand()));
            # keep strictly inside the slot so the block's timeslot stays $timeslot
            $GEN_AT = $slot_end - 0.001 if $GEN_AT >= $slot_end;
        }
    }
    return $GEN_AT;
}

# The timeslot in which generation started. On restart the in-memory PUBLISHED_STAKE
# registry is empty, so we conservatively refuse to (re)stake the startup slot or any
# earlier one — we cannot prove we did not already publish a stake for them before the
# restart (and a clock moved backwards must not reopen them either).
sub start_slot {
    my $class = shift;
    $START_SLOT = $_[0] if @_;
    return $START_SLOT;
}

sub may_stake_slot {
    my $class = shift;
    my ($timeslot) = @_;
    return 1 if !defined $START_SLOT;
    return $timeslot > $START_SLOT;
}

# True if publishing $stake_tx for $timeslot would equivocate: one of its input UTXOs
# was already committed in a DIFFERENT stake for the same timeslot. Re-deriving the
# identical stake (same hash) is not a conflict.
sub staked_slot {
    my $class = shift;
    my ($timeslot) = @_;
    return exists $PUBLISHED_STAKE{$timeslot} ? 1 : 0;
}

# Have we already published a stake using this exact UTXO in this timeslot? Lets
# make_stake_tx skip published UTXOs and pick a still-free stake address for a sibling
# block in the same slot.
sub is_utxo_published {
    my $class = shift;
    my ($timeslot, $key) = @_;
    return $PUBLISHED_STAKE{$timeslot} && $PUBLISHED_STAKE{$timeslot}{$key} ? 1 : 0;
}

sub stake_conflicts {
    my $class = shift;
    my ($timeslot, $stake_tx) = @_;
    my $slot = $PUBLISHED_STAKE{$timeslot}
        or return 0;
    foreach my $in (@{$stake_tx->in}) {
        my $prev = $slot->{$in->{txo}->key}
            // next;
        return 1 if $prev ne $stake_tx->hash;
    }
    return 0;
}

# Record a stake we have committed to (signed and put into circulation - even if its
# block never becomes best, the signature exists and our own equivocation detector
# observes it). Keeps us from ever signing a second, different stake for the same
# (timeslot, UTXO). Old slots beyond the slashing window are pruned.
sub record_stake {
    my $class = shift;
    my ($timeslot, $stake_tx) = @_;
    foreach my $in (@{$stake_tx->in}) {
        $PUBLISHED_STAKE{$timeslot}{$in->{txo}->key} = $stake_tx->hash;
    }
    my $cutoff = $timeslot - SLASHING_WINDOW * BLOCK_INTERVAL;
    foreach my $slot (keys %PUBLISHED_STAKE) {
        delete $PUBLISHED_STAKE{$slot} if $slot < $cutoff;
    }
}

# Withdraw a recorded stake that provably never left the node: its block did not enter
# the best branch, so it was never announced, and free() dropped the stake tx from all
# caches. A signature nobody can ever see is no commitment, so the (timeslot, UTXO)
# slots become stakeable again - the node may sign a different block with them later in
# the same timeslot. Only entries pointing at this very stake are removed; entries from
# other stakes (a sibling block, an earlier published one) stay.
sub unrecord_stake {
    my $class = shift;
    my ($timeslot, $stake_tx) = @_;
    my $slot = $PUBLISHED_STAKE{$timeslot}
        or return;
    foreach my $in (@{$stake_tx->in}) {
        my $key = $in->{txo}->key;
        delete $slot->{$key} if defined($slot->{$key}) && $slot->{$key} eq $stake_tx->hash;
    }
    delete $PUBLISHED_STAKE{$timeslot} if !%$slot;
}

1;
