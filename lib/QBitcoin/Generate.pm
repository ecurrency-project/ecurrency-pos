package QBitcoin::Generate;
use warnings;
use strict;
use feature 'state';

use List::Util qw(sum0);
use Time::HiRes;
use QBitcoin::Const;
use QBitcoin::Log;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Mempool;
use QBitcoin::Block;
use QBitcoin::RedeemScript;
use QBitcoin::TXO;
use QBitcoin::Coinbase;
use QBitcoin::Address qw(scripthash_by_address);
use QBitcoin::ProtocolState qw(blockchain_synced mempool_synced btc_synced);
use QBitcoin::MyAddress qw(my_address stake_address);
use QBitcoin::Delegation;
use QBitcoin::Wallet::UTXO ();
use QBitcoin::Transaction;
use QBitcoin::Crypto qw(hash256);
use QBitcoin::Slashing;
use QBitcoin::ValueUpgraded qw(level_by_total);
use QBitcoin::Utils qw(get_address_utxo);
use QBitcoin::Generate::Control;

sub load_utxo {
    my $class = shift;
    foreach my $my_address (my_address()) {
        $class->load_address_utxo($my_address);
    }
    foreach my $delegation (QBitcoin::Delegation->list) {
        $class->load_address_utxo($delegation);
    }
}

# Accepts a QBitcoin::MyAddress or a QBitcoin::Delegation (both provide
# address and scripthash); which utxo registry buckets the outputs go to is
# decided by the object we load for, so the caller stays the single authority
# on wallet membership
sub load_address_utxo {
    my $class = shift;
    my ($my_address) = @_;
    my $count = 0;
    my $value = 0;
    my $roles = $my_address->isa('QBitcoin::Delegation') ? QBitcoin::Wallet::UTXO::UTXO_DELEGATED
        : $my_address->can('staked') && $my_address->staked ? QBitcoin::Wallet::UTXO::UTXO_STAKED
        : QBitcoin::Wallet::UTXO::UTXO_MY;
    my $scripthash = $my_address->scripthash;
    my $chain_utxo = get_address_utxo($my_address->address, 1000);
    foreach my $txid (keys %$chain_utxo) {
        for (my $vout = @{$chain_utxo->{$txid}}-1; $vout >= 0; $vout--) {
            my $utxo_data = $chain_utxo->{$txid}->[$vout] // next;
            my $utxo = QBitcoin::TXO->new_saved({
                tx_in      => $txid,
                num        => $vout,
                value      => $utxo_data->{value},
                scripthash => $scripthash,
                data       => $utxo_data->{data} // "",
                defined($utxo_data->{token_id}) ? ( token_hash => $utxo_data->{token_id} ) : (),
            });
            QBitcoin::Wallet::UTXO::myutxo_add($utxo, $roles);
            $count++;
            $value += $utxo->value;
        }
    }
    Infof("My UTXO for %s loaded, found %u with amount %lu", $my_address->address, $count, $value);
}

sub generated_time {
    my $class = shift;
    return QBitcoin::Generate::Control->generated_time;
}

sub gen_time {
    my $class = shift;
    my ($timeslot) = @_;
    return QBitcoin::Generate::Control->gen_time($timeslot);
}

# True if the pending contest target (generate_level) is a peer block in a slot earlier
# than $timeslot. Reacting to it must not wait for the randomized in-slot delay: the
# delay protects our own current-slot stake commitment from being made too early, while
# a filled past slot only loses ground while we wait - the peer branch grows on top of
# it, and the next received block displaces the pending (lower) target. The main loop
# generates immediately in this case; current-slot targets keep the usual delay.
sub contest_pending_past {
    my $class = shift;
    my ($timeslot) = @_;
    defined(my $level = QBitcoin::Generate::Control->generate_level)
        or return 0;
    my $filled = QBitcoin::Block->best_block($level)
        or return 0;
    return $filled->received_from && timeslot($filled->time) < $timeslot ? 1 : 0;
}

# A new fee-paying transaction can let us claim the current slot's reward: if the best
# block was received from a peer and carries no stake (a stake can only be the first tx),
# or the best block is ours (the new fee may be worth a rebuild or a sibling), trigger
# regeneration via generate_new(). Must be called for every transaction admitted to the
# mempool whatever its source: a peer (Protocol::process_tx), RPC sendrawtransaction
# (HTTP::process_tx) or the test producer. A locally-submitted transaction is announced
# to all peers, so every OTHER validator gets the chance to stake on it; the node it
# entered through must not be the only one that misses it (2026-08-26, h1855673: an
# RPC-submitted fee tx 150ms before the slot end was staked by a small validator while
# we kept the stakeless best block).
sub restake_for_tx {
    my $class = shift;
    my ($tx) = @_;
    return unless $tx->fee > 0 || $tx->up;
    return unless blockchain_synced() && mempool_synced();
    return unless QBitcoin::TXO->staked_utxo;
    my $best = QBitcoin::Block->best_block
        or return;
    if (!$best->received_from || !@{$best->transactions} || !$best->transactions->[0]->is_stake) {
        QBitcoin::Generate::Control->generate_new();
    }
}

sub txo_confirmed {
    my ($txo, $max_height) = @_;
    my $block_height = QBitcoin::Transaction->check_by_hash($txo->tx_in)
        or die "No input transaction " . $txo->tx_in_str . " for my utxo\n";
    return $block_height >= 0 && $block_height <= $max_height;
}

# Config "reward_addr <address> [<share>]": the share of the block reward sent
# to the reward address; the remainder is distributed to the staking addresses
# by weight, so a delegate keeps the share as its fee and the rest goes to the
# owners of the delegated addresses (under their covenant). No share means the
# whole reward goes to the reward address (the historic behavior).
# Returns [scripthash, share] or undef.
my %REWARD_CONF;
sub reward_conf {
    my $value = $config->{reward_addr}
        or return undef;
    return $REWARD_CONF{$value} //= do {
        my ($address, $share) = grep { length } split /\s+/, $value;
        $share //= 1;
        if ($share !~ /^(?:\d+\.?\d*|\.\d+)$/ || $share <= 0 || $share > 1) {
            Errf("Incorrect reward share %s in reward_addr config, sending the whole reward to %s", $share, $address);
            $share = 1;
        }
        [ scripthash_by_address($address), $share ];
    };
}

sub reward_addr {
    my $conf = reward_conf()
        or return undef;
    return $conf->[0];
}

sub make_out_join {
    my ($reward, $my_txo) = @_;

    @$my_txo or $reward or return ();
    my $my_address;
    if ($config->{sign_alg}) {
        foreach my $sign_alg (split(/\s+/, $config->{sign_alg})) {
            foreach my $addr (stake_address()) {
                if (grep { $_ eq $sign_alg } $addr->algo) {
                    $my_address = $addr;
                    last;
                }
            }
            last if $my_address;
        }
    }
    $my_address //= (stake_address())[0]
        or return ();
    my $my_amount = sum0 map { $_->value } @$my_txo;
    return QBitcoin::TXO->new_txo(
        value      => $my_amount + $reward,
        scripthash => scalar($my_address->scripthash),
    );
}

sub my_txo_by_address {
    my ($my_txo, $timeslot) = @_;
    if (@$my_txo == 1) {
        # The most common case, only one my_txo
        # Weight is not important here, so use 1
        return [ $my_txo->[0]->scripthash, $my_txo->[0]->value, 1 ];
    }
    my $time = $timeslot // timeslot(time());
    my %my;
    foreach my $my_txo (@$my_txo) {
        my $my = $my{$my_txo->scripthash} //= [ 0, 0 ];
        my $value = $my_txo->value; # prevent convertion to float in case of large value
        $my->[0] += $value;
        $my->[1] += $value * ($time - QBitcoin::Transaction->txo_time($my_txo));
    }
    return (
        sort { $b->[2] <=> $a->[2] || $b->[1] <=> $a->[1] || $a->[0] cmp $b->[0] }
            map { [ $_, $my{$_}->[0], $my{$_}->[1] ] }
                keys %my
    );
}

sub make_out_separate {
    my ($reward, $my_txo, $timeslot) = @_;
    @$my_txo or return make_out_join($reward, $my_txo);
    my ($my_best) = my_txo_by_address($my_txo, $timeslot);
    @$my_txo = grep { $_->scripthash eq $my_best->[0] } @$my_txo;
    return QBitcoin::TXO->new_txo(
        value      => $my_best->[1] + $reward,
        scripthash => $my_best->[0],
    );
}

sub make_out_union {
    my ($reward, $my_txo, $timeslot) = @_;
    @$my_txo or $reward or return ();
    my @my;
    if (!@$my_txo) {
        # Reward to all stake addresses in equal parts
        @my = map { [ scalar($_->scripthash), 0, 1 ] } stake_address();
    }
    else {
        @my = my_txo_by_address($my_txo, $timeslot);
    }
    my @out;
    my $total_weight = sum0 map { $_->[2] } @my;
    my $reward_remain = $reward;
    my %remove_scripthash;
    for (my $i = $#my; $i >= 0; $i--) {
        my $reward_part = $i > 0 ? int($reward * $my[$i]->[2] / $total_weight + 0.5) : $reward_remain;
        if ($reward > 0 && $reward_part == 0) {
            # Remove utxo related to this address from the @$my_txo list
            $remove_scripthash{$my[$i]->[0]} = 1;
            next;
        }
        $reward_remain -= $reward_part;
        push @out, QBitcoin::TXO->new_txo(
            value      => $my[$i]->[1] + $reward_part,
            scripthash => $my[$i]->[0],
        );
    }
    if (%remove_scripthash) {
        # Remove utxo related to this address from the @$my_txo list
        @$my_txo = grep { !$remove_scripthash{$_->scripthash} } @$my_txo;
    }
    return @out;
}

# Periodic (DELEGATION_CLEANUP_PERIOD) housekeeping of the delegations, called
# from the main loop: load the UTXO of the delegations registered from the
# chain (so that a node with generation disabled does not see them as empty)
# and drop the ones empty for too long (Delegation::expire_empty)
my $last_delegation_cleanup_time = 0;
sub cleanup_delegations {
    my $class = shift;
    my $now = time();
    $now - $last_delegation_cleanup_time >= DELEGATION_CLEANUP_PERIOD
        or return;
    $last_delegation_cleanup_time = $now;
    $class->load_address_utxo($_) foreach QBitcoin::Delegation->take_pending_load;
    QBitcoin::Delegation->expire_empty($now);
}

# Upper bound for the stake transaction size. A function (not the constant
# inline) so that tests can lower it
sub max_stake_tx_size { MAX_TX_SIZE }

# Order the stakeable UTXOs by their stake weight (value * age, see
# Transaction::stake_weight) heaviest first, and cut the list to the
# max_stake_inputs config option when set. A node staking many delegated
# addresses cannot spend every UTXO in every block: the stake transaction
# would outgrow the size limit (post-quantum signatures are kilobytes each).
# Taking the heaviest ones loses the least block weight; a small UTXO is not
# starved, its age grows until it outweighs the big ones staked (and so
# renewed) in every block. Deterministic order: the two make_stake_tx calls
# per block (size probe and the real stake) must choose the same inputs.
sub select_stake_inputs {
    my ($my_txo, $timeslot) = @_;
    my $time = $timeslot // timeslot(time());
    my @sorted = map { $_->[0] }
        sort { $b->[1] <=> $a->[1] || $b->[0]->value <=> $a->[0]->value || $a->[0]->key cmp $b->[0]->key }
        map {
            my $value = $_->value; # prevent conversion to float in case of large value
            [ $_, $value * ($time - (QBitcoin::Transaction->txo_time($_) // $time)) ]
        } @$my_txo;
    if (my $limit = $config->{max_stake_inputs}) {
        if (@sorted > $limit) {
            Debugf("Stake %u heaviest UTXO of %u (max_stake_inputs)", $limit, scalar(@sorted));
            splice(@sorted, $limit);
        }
    }
    return @sorted;
}

sub make_stake_tx {
    my ($reward, $block_sign_data, $timeslot, $prev_height) = @_;
    # Delegations registered from the chain since the last stake (see
    # Delegation::register_output) may have outputs confirmed before the
    # registering one; load the whole address (already loaded txo are the
    # same cached objects, so re-adding them is harmless)
    __PACKAGE__->load_address_utxo($_) foreach QBitcoin::Delegation->take_pending_load;
    # Exclude UTXOs we have already published a stake with in this timeslot: re-using
    # them would self-equivocate. The free (still-unused) UTXOs remain available, so in
    # "separate" reward mode a later call can build a second, independent stake with a
    # different address in the same slot - as if it were another node (see generate()).
    # Only UTXOs confirmed in the prev_block chain (height <= $prev_height) are
    # spendable: sibling and contest blocks replace the best blocks above that height,
    # so outputs confirmed there (e.g. our own just-published stake outputs) do not
    # exist in the branch being built. Including them also broke the reward split:
    # their age in the block's own slot is 0, making the total stake weight 0.
    # Slashing refunds are not stakeable (consensus, see Transaction::txo_stakeable): a
    # slashed node must stop staking these coins instead of building invalid blocks.
    my @my_txo = grep {
        QBitcoin::Transaction->txo_stakeable($_) && txo_confirmed($_, $prev_height)
            && !QBitcoin::Generate::Control->is_utxo_published($timeslot, $_->key)
    } QBitcoin::TXO->staked_utxo();
    my $reward_to = $config->{reward_to} // "union";
    if ($reward_to eq "none") {
        return undef;
    }
    elsif ($reward_to ne "join" && $reward_to ne "separate" && $reward_to ne "union") {
        Errf("Unknown reward_to %s, disable block validation", $reward_to);
        $config->{reward_to} = "none";
        return undef;
    }

    @my_txo = select_stake_inputs(\@my_txo, $timeslot);
    my $tx = build_stake_tx($reward, $block_sign_data, $timeslot, $reward_to, [ @my_txo ]);
    # The signed size is the only exact one (siglist sizes depend on the key
    # algorithms, the outputs on the number of addresses); when it exceeds the
    # limit, keep the heaviest inputs in proportion and rebuild. Each round
    # drops at least one input, so the loop terminates
    while ($tx->size > max_stake_tx_size() && @my_txo > 1) {
        my $keep = int(@my_txo * max_stake_tx_size() / $tx->size);
        $keep = @my_txo - 1 if $keep >= @my_txo;
        $keep = 1 if $keep < 1;
        Infof("Stake tx size %u exceeds %u, keep %u heaviest UTXO of %u",
            $tx->size, max_stake_tx_size(), $keep, scalar(@my_txo));
        splice(@my_txo, $keep);
        $tx = build_stake_tx($reward, $block_sign_data, $timeslot, $reward_to, [ @my_txo ]);
    }
    return $tx;
}

# The stake transaction over the given inputs (the list is trimmed by the
# output builders: an address without a reward part, or all but the best
# address in "separate" mode)
sub build_stake_tx {
    my ($reward, $block_sign_data, $timeslot, $reward_to, $my_txo) = @_;

    # The reward-address cut goes first; the remainder is distributed to the
    # staking addresses. Union and separate need no delegation special-casing:
    # each address gets a single output of its full input value plus its part
    # of the remainder, which satisfies the delegation covenant by itself.
    my @out;
    my $reward_rest = $reward;
    if (my $reward_conf = reward_conf()) {
        my ($reward_scripthash, $share) = @$reward_conf;
        my $reward_cut = $share >= 1 ? $reward : int($reward * $share + 0.5);
        push @out, QBitcoin::TXO->new_txo(
            value      => $reward_cut,
            scripthash => $reward_scripthash,
        );
        $reward_rest = $reward - $reward_cut;
    }

    if ($reward_to eq "join") {
        # Delegated outputs cannot be joined: the covenant requires each
        # delegated scripthash to receive its full input value back
        my @delegated_txo = grep { $_->is_delegated } @$my_txo;
        my @own_txo       = grep { !$_->is_delegated } @$my_txo;
        my @join_out = make_out_join($reward_rest, \@own_txo);
        if (@join_out) {
            push @out, @join_out;
            push @out, map {
                QBitcoin::TXO->new_txo(
                    value      => $_->[1],
                    scripthash => $_->[0],
                )
            } my_txo_by_address(\@delegated_txo, $timeslot);
            @$my_txo = (@own_txo, @delegated_txo);
        }
        else {
            # No own stake address to join to; distribute the remainder over
            # the delegated addresses so no part of the reward is lost
            push @out, make_out_union($reward_rest, $my_txo, $timeslot);
        }
    }
    elsif ($reward_to eq "separate") {
        push @out, make_out_separate($reward_rest, $my_txo, $timeslot);
    }
    else { # union
        push @out, make_out_union($reward_rest, $my_txo, $timeslot);
    }

    my $tx = QBitcoin::Transaction->new(
        in              => [ map +{ txo => $_ }, @$my_txo ],
        out             => \@out,
        fee             => -$reward,
        tx_type         => TX_TYPE_STAKE,
        block_sign_data => $block_sign_data,
        received_time   => time(),
    );
    $tx->sign_transaction();
    $tx->size = length $tx->serialize;
    return $tx;
}

# Is there an uncommitted, weight-increasing transaction in the mempool? Only such a
# transaction (coinbase / slashing - not a plain fee) can make a
# sibling block built with a smaller free stake address outweigh our already-published
# block, so we build a sibling only when one is pending. $prev_block and $timeslot are
# those of the sibling block: a slashing transaction must be valid there.
sub _have_weight_tx {
    my ($prev_block, $timeslot) = @_;
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        return 1 if $tx->is_coinbase;
        next unless $tx->is_slashing && !grep { $_->{txo}->tx_out } @{$tx->in};
        return 1 if !$prev_block || $prev_block->slashing_weight_ok($tx, $timeslot);
    }
    return 0;
}

sub generate {
    my $class = shift;
    my ($time) = @_;
    my $timeslot = timeslot($time);
    if ($timeslot < GENESIS_TIME) {
        Warningf("Genesis time " . GENESIS_TIME . " is in future");
        return;
    }
    # The clock the main loop has chosen the slot by, see there. Compared as an integer:
    # a comparison with a float would leave its float value in $timeslot, the block time
    if ($timeslot > int(Time::HiRes::time())) {
        Warningf("Clock jump detected, skip generating block for timeslot %u", $timeslot);
        return;
    }
    # A best-branch switch may have filled a slot that was empty before the current
    # timeslot with a block received from a peer (a weak validator can grab the smoothed
    # reward this way). Try once to generate our own block for that slot and height; if our
    # stake yields a heavier branch it switches over on weight, then we fall through and
    # build the block for the current timeslot on top of it.
    if (defined(my $level = QBitcoin::Generate::Control->generate_level)) {
        QBitcoin::Generate::Control->generate_level(undef); # one contest attempt per filled slot
        # When the filled slot is a past one, contest_level builds a block there and we fall
        # through to build the current-slot block on top. When it is the current slot,
        # contest_level builds our competing block directly in it (there is no separate top
        # block to add) and returns true so we stop here.
        return if $class->contest_level($level, $timeslot);
    }
    # Slashing: if the best branch rests on an equivocated (banned) stake we hold
    # evidence for, that branch is invalid regardless of its weight. Drop the best
    # branch down to the offending block; the normal generation below then rebuilds on
    # the last valid block in the current slot, pulling the slashing tx from the mempool
    # (its slashed UTXO is free again). Skip while we have already staked this slot - we
    # would self-equivocate; the slashing tx waits in the mempool and we retry next slot.
    if (!QBitcoin::Generate::Control->staked_slot($timeslot)) {
        if (defined(my $banned_height = QBitcoin::Slashing->banned_height_in_best())) {
            while (1) {
                my $tip = QBitcoin::Block->blockchain_height;
                last unless defined($tip) && $tip >= $banned_height;
                my $bad = QBitcoin::Block->best_block($tip)
                    or last;
                Debugf("Drop equivocated best block %s height %u for slashing", $bad->hash_str, $tip);
                $bad->unconfirm();
            }
        }
    }
    my $prev_block;
    my $height = QBitcoin::Block->blockchain_height() // -1;
    if ($height >= 0) {
        $prev_block = QBitcoin::Block->best_block($height)
            or die "No prev block height $height for generate";
        if (timeslot($prev_block->time) >= $timeslot) {
            if ($height == 0) {
                Debugf("Skip regenerating genesis block");
                return;
            }
            if ($prev_block->next_block) {
                Infof("Skip generating block on too low height %u time %s", $height + 1, $time);
                return;
            }
            # If current best block is our with the same height than unconfirm it for use the same stake amount
            if (!$prev_block->received_from) {
                if (QBitcoin::Generate::Control->staked_slot($timeslot)) {
                    # Our block already occupies this slot (its stake is published).
                    # Regenerating it would re-sign the same (slot, UTXO) => self-
                    # equivocation, so we never unconfirm it. But if a new weight-
                    # increasing transaction (coinbase/slashing) has
                    # appeared, build a SIBLING competing block with a still-free stake
                    # address (make_stake_tx skips published UTXOs) - like a second
                    # independent validator - WITHOUT unconfirming the published block.
                    if (!_have_weight_tx(QBitcoin::Block->best_block($height - 1), $timeslot)) {
                        Debugf("Keep our published block %s height %u for slot %u, nothing new to add",
                            $prev_block->hash_str, $height, $timeslot);
                        # The decision stands until a new trigger (generate_new) or the next
                        # slot; without closing the gate here every main-loop pass would
                        # re-evaluate it and repeat the message for the rest of the slot
                        QBitcoin::Generate::Control->generated_time($timeslot);
                        return;
                    }
                    Debugf("Slot %u already staked; build a sibling block with a free address", $timeslot);
                    # fall through without unconfirm; make_stake_tx picks a free address
                }
                else {
                    Debugf("Unconfirming our block %s height %u for regenerating", $prev_block->hash_str, $height);
                    $prev_block->unconfirm();
                }
            }
            $height--;
            $prev_block = QBitcoin::Block->best_block($height)
                or die "No prev block height $height for generate";
            if (timeslot($prev_block->time) >= $timeslot) {
                Warningf("Skip generating blocks from far past, time %s", $time);
                return;
            }
        }
    }
    $height++;
    return $class->_generate($timeslot, $height, $prev_block);
}

# Try to generate our own block at the given height to contest a block that filled a slot
# which was effectively empty in our branch (no block, or only an empty/forced one that
# carried no stake). The contested block and its parent are taken from the current best
# branch. The block is built reusing only the contested branch's transactions (the $contest
# flag), not the mempool, so a fee-paying tx the contested branch consumed in that slot is
# available to us too - without it reward would be 0 and we could not stake at all. If the
# result is not a heavier branch, _generate() drops it.
#
# Returns true if it built our block in the CURRENT slot (so generate() must not also build
# a current-slot block on top), false otherwise (a past slot - generate() falls through and
# builds the current-slot block on top of the contested branch).
sub contest_level {
    my $class = shift;
    my ($level, $timeslot) = @_;
    $level >= 1
        or return 0; # genesis has no slot to contest
    my $contested = QBitcoin::Block->best_block($level)
        or return 0;
    my $prev_block = QBitcoin::Block->best_block($level - 1)
        or return 0;
    # Only contest a block received from a peer; our own block we would simply regenerate.
    $contested->received_from
        or return 0;
    my $contested_slot = timeslot($contested->time);
    if ($contested_slot < $timeslot) {
        # Past slot: generate in the latest past slot (the previous one), not the contested
        # block's own slot - a later slot gives our stake more weight and a better chance to
        # outweigh the branch. But cap it at the last slot of $prev_block's forced-block
        # window: a slot beyond that boundary would skip a forced block and make our block
        # invalid ("Forced block missed", see QBitcoin::Block::Validate). The mempool stays
        # free (we pass the $contest flag) for the current-timeslot block generate() builds on
        # top after we return; otherwise our branch could end up without a current-slot block
        # while the contested branch gets one and so weighs more.
        my $max_slot = GENESIS_TIME +
            (int(($prev_block->time - GENESIS_TIME) / BLOCK_INTERVAL / FORCE_BLOCKS) + 1) * FORCE_BLOCKS * BLOCK_INTERVAL;
        my $build_slot = $timeslot - BLOCK_INTERVAL;
        $build_slot = $max_slot if $build_slot > $max_slot;
        Debugf("Contest block %s height %u from past slot %u, build at slot %u",
            $contested->hash_str, $level, $contested_slot, $build_slot);
        $class->_generate($build_slot, $level, $prev_block, 1);
        return 0; # fall through in generate() to build the current-slot block on top
    }
    # Current slot: the contested peer block occupies the current slot at our tip height. The
    # normal generation path cannot beat it - it would build on top of the contested block,
    # and that branch already consumed the slot's fee tx, so our block there would be
    # stakeless (reward 0) with weight +1. Build our competing block in the current slot at
    # the contested height instead, reusing the contested branch's transactions so the fee
    # tx is available and our stake applies. If it outweighs the contested block it switches
    # over and becomes the tip; we are already in the current slot, so no block on top.
    Debugf("Contest block %s height %u in current slot %u", $contested->hash_str, $level, $contested_slot);
    $class->_generate($timeslot, $level, $prev_block, 1);
    return 1; # we hold the current slot; generate() must not build another block on top
}

sub _generate {
    my $class = shift;
    my ($timeslot, $height, $prev_block, $contest) = @_;
    my $upgraded_total = $prev_block ? $prev_block->upgraded : 0;
    my $upgrade_level = level_by_total($upgraded_total);
    foreach my $coinbase (QBitcoin::Coinbase->get_new($timeslot)) {
        # Create new coinbase transaction and add it to mempool (if it's not there)
        QBitcoin::Transaction->new_coinbase($coinbase, $upgrade_level);
    }
    my $prev_height = $prev_block ? $prev_block->height : -1;
    # Just get upper limit for the stake tx size
    my $stake_tx = make_stake_tx("0e0", "", $timeslot, $prev_height);
    my $size = $stake_tx ? $stake_tx->size : 0;
    # True while the signed stake is known to have never left this node; lets us void
    # its (slot, UTXO) commitment if the generated block does not enter the best branch
    my $stake_private = 0;

    my @transactions = QBitcoin::Mempool->choose_for_block($size, $timeslot, $prev_block, $stake_tx && $stake_tx->in, $contest);
    if (!@transactions && ($timeslot - GENESIS_TIME) / BLOCK_INTERVAL % FORCE_BLOCKS != 0) {
        return;
    }

    my $fee = sum0 map { $_->fee } @transactions;
    my $reward_block = QBitcoin::Block->reward($prev_block, $fee, $timeslot);
    # Block reward if the block will be empty
    my $reward_empty = ($timeslot - GENESIS_TIME) % (BLOCK_INTERVAL * FORCE_BLOCKS) ? 0 : $reward_block;
    my $reward = $fee ? $reward_block : $reward_empty;

    if ($reward) {
        $stake_tx or return;
        if (!@{$stake_tx->in}) {
            # Genesis node can validate block with the very first coinbase transaction
            # or create genesis block without validation amount
            if (!$config->{genesis} || QBitcoin::Block->best_weight > 0) {
                # The decision stands until a new trigger (generate_new) or the next
                # slot, as for our published block in generate(): without closing the
                # gate here every main-loop pass would choose the transactions again
                Debugf("Skip generating block for slot %u: no coins to stake for the reward %lu", $timeslot, $reward);
                QBitcoin::Generate::Control->generated_time($timeslot);
                return;
            }
        }
        if (UPGRADE_POW && $height == 0 && !$config->{regtest}) {
            if (GENESIS_COINBASE) {
                return unless btc_synced();
                my $coinbase_value = sum0 map { $_->up->value } grep { $_->is_coinbase } @transactions;
                next unless $coinbase_value >= GENESIS_COINBASE;
            }
            else {
                @transactions = grep { !$_->is_coinbase } @transactions;
            }
        }
        # Generate new stake_tx with correct output value. Must match Block::sign_data,
        # which switches format at the slashing hardfork: before it, prev_hash . concat of
        # non-stake tx hashes (sign_data_pre); after it, prev_hash . timeslot .
        # hash256(concat of non-stake tx hashes). @transactions here holds exactly the
        # non-stake txs (the stake is unshifted to index 0 below).
        my $tx_hashes = "";
        $tx_hashes .= $_->hash foreach @transactions;
        my $prev_hash = $prev_block ? $prev_block->hash : ZERO_HASH;
        my $block_sign_data = $timeslot < SLASHING_START
            ? $prev_hash . $tx_hashes
            : $prev_hash . pack("N", $timeslot) . hash256($tx_hashes);
        $stake_tx = make_stake_tx($reward, $block_sign_data, $timeslot, $prev_height);
        Infof("Generated stake tx %s with input amount %lu, consume %lu fee", $stake_tx->hash_str,
            sum0(map { $_->{txo}->value } @{$stake_tx->in}), -$stake_tx->fee);
        # Slashing self-guard (skip genesis / inputless stake): never (re)stake the
        # startup slot or earlier, and never publish a second, different stake for a
        # (slot, UTXO) we already committed - that would be self-equivocation.
        # Exception: the genesis node may stake skipped forced slots, otherwise a
        # restarted sole staker could never extend a stalled chain (the past-due forced
        # slot stays at or before every future startup slot). The equivocation risk is
        # minimal: if the network is alive these slots are already filled and our
        # lighter catch-up stakes never spread; if it stalled, there is no competing
        # stake to conflict with.
        if ($prev_block && @{$stake_tx->in}) {
            if (!QBitcoin::Generate::Control->may_stake_slot($timeslot)
                && !($config->{genesis} && ($timeslot - GENESIS_TIME) % (BLOCK_INTERVAL * FORCE_BLOCKS) == 0)) {
                Debugf("Skip stake for slot %u: at or before the startup slot %u",
                    $timeslot, QBitcoin::Generate::Control->start_slot // -1);
                return;
            }
            if (QBitcoin::Generate::Control->stake_conflicts($timeslot, $stake_tx)) {
                Warningf("Skip generating block: stake %s would equivocate an already-published stake for slot %u",
                    $stake_tx->hash_str, $timeslot);
                return;
            }
        }
        # It's possible that the $stake_tx has no my_txo, so it may be not unique, already received or pending
        # Ignore if already received or pending (pending means its output TXO is already in %TXO cache)
        if (QBitcoin::Transaction->check_by_hash($stake_tx->hash) ||
            QBitcoin::Transaction->has_pending($stake_tx->hash)) {
            Warningf("Generated stake tx %s already known, skip block generation", $stake_tx->hash_str);
            return;
        }
        $_->{txo}->spent_add($stake_tx) foreach @{$stake_tx->in};
        QBitcoin::TXO->save_all($stake_tx->hash, $stake_tx->out);
        $stake_tx->validate() == 0
            or die "Incorrect generated stake transaction\n";
        $stake_tx->save() == 0
            or die "Can't save stake transaction\n";
        # The signed stake now lives in the global caches: from here it can end up in a
        # block (ours or a peer's pending one via recv_pending_tx below) whether or not
        # our block becomes best. Record it immediately so we never sign a conflicting
        # stake for the same (slot, UTXO). Recording only when the block entered the
        # best branch left a hole: after a lost-on-weight block the next generation in
        # the same slot reused the UTXO with a different block_sign_data, and the
        # equivocation detector (which observes our own blocks too) slashed ourselves.
        QBitcoin::Generate::Control->record_stake($timeslot, $stake_tx);
        $stake_private = 1;
        $stake_tx->process_pending();
        # Our own stake transaction needs no delivery, it is for any pending block which waits for it
        QBitcoin::Block->stake_delivered($stake_tx->hash);
        if (defined(my $block = QBitcoin::Block->recv_pending_tx($stake_tx))) {
            # A pending peer block references this stake's hash: the stake is out (or at
            # least its hash is), so its commitment must stand whatever happens below
            $stake_private = 0;
            Infof("Generated stake tx %s is pending by a block, process it and skip new block generation", $stake_tx->hash_str);
            if (ref($block)) {
                if (my $connection = $block->received_from) {
                    $connection->syncing(0);
                    $connection->request_new_block(undef, $block);
                }
                return;
            }
        }
        unshift @transactions, $stake_tx;
    }
    my $generated = QBitcoin::Block->new({
        height       => $height,
        time         => $timeslot,
        prev_hash    => $prev_block ? $prev_block->hash : undef,
        transactions => \@transactions,
        $prev_block ? ( prev_block => $prev_block ) : (),
    });
    $generated->weight = $generated->self_weight + ( $prev_block ? $prev_block->weight : 0 );
    $generated->merkle_root = $generated->calculate_merkle_root();
    $generated->hash = $generated->calculate_hash();
    $generated->add_tx($_) foreach @transactions;
    QBitcoin::Generate::Control->generated_time($timeslot);
    Debugf("Generated block %s height %u weight %Lu, %u transactions",
        $generated->hash_str, $height, $generated->weight, scalar(@transactions));
    if ($generated->receive()) {
        die "Generated block " . $generated->hash_str . " is invalid\n";
    }
    # Remove the block from cache (and free my utxo) if it was not added as best block
    if (QBitcoin::Block->best_block->hash ne $generated->hash) {
        $generated->free();
        if ($stake_private) {
            # The losing block was never announced (receive() rejects it before the
            # announce path) and free() dropped its stake tx from all caches, so the
            # stake signature never left this node and can never become equivocation
            # evidence. Void its commitment and stop watching it: the same UTXOs may
            # safely (and profitably) stake a different block later in this timeslot
            QBitcoin::Generate::Control->unrecord_stake($timeslot, $stake_tx);
            QBitcoin::Slashing->forget_stake($stake_tx, $timeslot);
        }
    }
    return $generated;
}

1;
