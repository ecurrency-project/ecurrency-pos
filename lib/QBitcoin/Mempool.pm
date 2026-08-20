package QBitcoin::Mempool;
use warnings;
use strict;

# TODO: get transaction weight as fee*age, where age is (time() - $tx->received_time + NN), NN is ~ 10*BLOCK_INTERVAL
# Old transactions will have preferences, and all transactions will be confirmed at one time
# This allow to avoid drop old transactions from the tail of mempool queue
# but transactions with high fee will be confirmed immediately

use QBitcoin::Const;
use QBitcoin::BlockchainParams;
use QBitcoin::Log;
use QBitcoin::ValueUpgraded qw(level_by_total);
use QBitcoin::MinFee qw(min_fee);
use QBitcoin::Transaction;

use constant {
    MAX_PACKAGE_TX       => 64,  # max txs in a package (tx + its unconfirmed ancestors)
    MAX_PACKAGE_FAILURES => 200, # stop selection after this many consecutive unfit packages
};

# Ancestor-package selection (like bitcoin-core BlockAssembler):
# each mempool transaction is a candidate scored by its package - the transaction
# plus all its not-yet-included mempool ancestors, cumulative fee / cumulative size.
# The best-scored package is included as a whole, ancestors before descendants,
# then packages of remaining descendants are rescored without the included part.
# This makes a child spendable in the same block as its unconfirmed parent and
# implements CPFP: an expensive child raises the score of its cheap ancestors.
sub choose_for_block {
    my $class = shift;
    my ($size, $block_time, $prev_block, $can_consume, $branch_only) = @_;
    my $block_height = $prev_block ? $prev_block->height+1 : 0;
    my $upgraded_total = $prev_block ? $prev_block->upgraded : 0;
    # $branch_only: take transactions only from the branch on top of $prev_block, not from
    # the mempool. Used when contesting a block in a past slot, so the mempool stays free
    # for the block in the current timeslot built on top (see QBitcoin::Generate).
    my @mempool;
    if (!$branch_only) {
        @mempool =
            grep { defined($_->min_tx_block_height) && $_->min_tx_block_height <= $block_height &&
                   defined($_->min_tx_time) && $_->min_tx_time <= $block_time }
                QBitcoin::Transaction->mempool_list();
        Debugf("Mempool: %s", join(',', map { $_->hash_str } @mempool)) if @mempool;
    }
    if ($block_height) {
        for (my $block = $prev_block->next_block; $block; $block = $block->next_block) {
            push @mempool, grep { $_->fee >= 0 } @{$block->transactions};
        }
    }
    if ($block_time < SIGN_TOKEN_HASH_START) {
        @mempool = grep { !$_->is_tokens || !$_->token_hash ||  $_->legacy_signature } @mempool;
    }
    else {
        @mempool = grep { !$_->is_tokens || !$_->token_hash || !$_->legacy_signature } @mempool;
    }
    return () unless @mempool;
    if (!$can_consume) {
        @mempool = grep { $_->fee == 0 || $_->coins_created } @mempool;
    }

    my $tx_in_block = $size ? 1 : 0;
    # It's not possible that input was spent in stake transaction
    # b/c we do not use inputs existing in any mempool transaction for stake tx
    my %spent;    # outputs consumed by selected coinbase/slashing transactions, by txo->key
    my %in_block; # hashes of selected transactions
    my @selected;

    # Coinbase and slashing transactions go first: the block layout enforced by
    # Block::Validate (stake, coinbase(s), slashing(s), standard); they are also
    # exempt from the min_fee limit there.
    my @front    = sort { compare_tx() } grep {   $_->coins_created || $_->is_slashing  } @mempool;
    my @standard =                       grep { !($_->coins_created || $_->is_slashing) } @mempool;

    foreach my $tx (@front) {
        if ($tx_in_block + 1 > MAX_TX_IN_BLOCK) {
            return @selected; # block is full
        }
        if ($size + $tx->size > MAX_BLOCK_SIZE) {
            # A slashing transaction may be several times larger than any other one, so
            # there may be room for the other transactions when it does not fit
            next if $tx->is_slashing;
            return @selected; # block is full
        }
        if (UPGRADE_POW && $tx->is_coinbase) {
            next if $upgraded_total >= UPGRADE_MAX_VALUE;
            my $coinbase = $tx->up;
            if ($coinbase->tx_out && $coinbase->tx_out ne $tx->hash) {
                # Already confirmed spent with another upgrade level
                Debugf("Coinbase tx %s already spent in confirmed tx %s",
                    $tx->hash_str, $coinbase->tx_out_str);
                next;
            }
            my $upgrade_level = level_by_total($upgraded_total += $coinbase->value_btc);
            if ($tx->upgrade_level != $upgrade_level) {
                # Re-create coinbase transaction with new upgrade level
                my $new_tx = QBitcoin::Transaction->new_coinbase($coinbase, $upgrade_level);
                Debugf("Upgrade level changed %u -> %u, coinbase tx %s replaced with %s in mempool",
                    $tx->upgrade_level, $upgrade_level, $tx->hash_str, $new_tx->hash_str);
                $tx = $new_tx;
            }
            # pack() the number parts of %spent keys: string concatenation of an
            # lvalue-accessor return would set the string flag on the object's own
            # field and JSON encoders would then render it as a string
            # The number of a btc output does not fit 16 bits: 65536 must not make the key of the output 0
            my $key = $coinbase->btc_tx_hash . pack("V", $coinbase->btc_out_num);
            next if exists $spent{$key}; # spent in previous mempool transaction
            $spent{$key} = 1;
        }
        next if _obstructed($tx, $block_height, \%spent, \%in_block);
        # The block would be invalid with a slashing transaction of a stake too light to win a block
        next if $tx->is_slashing && $prev_block && !$prev_block->slashing_weight_ok($tx, $block_time);
        foreach my $in (@{$tx->in}) {
            $spent{$in->{txo}->key} = 1;
        }
        $in_block{$tx->hash} = 1;
        push @selected, $tx;
        $size += $tx->size;
        $tx_in_block++;
    }

    return @selected unless @standard;

    # Build the dependency graph over the candidates. The inputs are examined here, once
    # for a transaction; the packages are then built by walking the graph only. A package
    # is built many times (for each descendant of its members, and again after each
    # inclusion), so with the inputs examined on each walk a chain of transactions with
    # hundreds of inputs each took seconds to choose from.
    my %cand = map { $_->hash => $_ } @standard;
    my %parents;  # candidate hash -> [ hashes of the candidates whose outputs it spends ]
    my %children; # candidate hash -> [ hashes of candidates spending its outputs ]
    my %spenders; # txo key -> [ hashes of the candidates spending it ]
    my %dead;     # candidate hash -> 1: can not be included in this block
    CAND: foreach my $tx (@standard) {
        my $hash = $tx->hash;
        my (@parents, %is_parent, @keys);
        foreach my $in (@{$tx->in}) {
            my $txo = $in->{txo};
            if ($txo->tx_out && $txo->tx_out ne $hash) {
                # Already confirmed spent
                $dead{$hash} = 1;
                next CAND;
            }
            my $key = $txo->key;
            if (exists $spent{$key}) {
                # spent by a selected coinbase/slashing transaction
                $dead{$hash} = 1;
                next CAND;
            }
            push @keys, $key;
            my $ph = $txo->tx_in;
            if ($cand{$ph}) {
                push @parents, $ph unless $is_parent{$ph}++;
                next;
            }
            next if $in_block{$ph}; # created by a selected coinbase/slashing transaction
            # the input must be confirmed in the best branch below the new block
            if (my $tx_in = QBitcoin::Transaction->get($ph)) {
                if (!defined($tx_in->block_height) || $tx_in->block_height >= $block_height) {
                    # unconfirmed and not a candidate (excluded or filtered out),
                    # or confirmed in a block that will be rolled back
                    $dead{$hash} = 1;
                    next CAND;
                }
            }
            elsif (!QBitcoin::Transaction->get($hash)) {
                # dropped as dependent on $ph
                $dead{$hash} = 1;
                next CAND;
            }
            # otherwise the input is stored in the database, so confirmed in the best branch
        }
        $parents{$hash} = \@parents;
        push @{$children{$_}}, $hash foreach @parents;
        push @{$spenders{$_}}, $hash foreach @keys;
    }
    # Only an output which several candidates spend matters further: at most one of them
    # gets into the block, and no two of them into one package
    my %contested; # candidate hash -> [ keys of its inputs which other candidates spend too ]
    foreach my $key (keys %spenders) {
        my $list = $spenders{$key};
        if (@$list > 1) {
            push @{$contested{$_}}, $key foreach @$list;
        }
        else {
            delete $spenders{$key};
        }
    }
    # candidate hash -> { order => [ member hashes, ancestors first ], fee, size }. The fee
    # and the size are kept current as the ancestors get included, the order is as built
    my %pkg;
    my %capped; # candidate hash -> 1: too many unconfirmed ancestors; retried after some are included
    my %graph = ( cand => \%cand, parents => \%parents, contested => \%contested,
                  in_block => \%in_block, dead => \%dead, capped => \%capped );
    my $build_pkg = sub {
        my ($hash) = @_;
        my %ctx = ( seen => {}, pkg_spent => {}, order => [], fee => 0, size => 0 );
        if (_pkg_dfs($hash, \%ctx, \%graph, 0)) {
            delete $capped{$hash};
            $pkg{$hash} = { order => $ctx{order}, fee => $ctx{fee}, size => $ctx{size} };
            return 1;
        }
        delete $pkg{$hash};
        if ($ctx{capped}) {
            $capped{$hash} = 1;
        }
        else {
            $dead{$hash} = 1;
        }
        return 0;
    };
    foreach my $tx (@standard) {
        next if $dead{$tx->hash};
        $build_pkg->($tx->hash);
    }
    # The candidates by the package score, the best first: a heap of
    # [ package fee, package size, received time, hash ]. An entry holds the score the
    # package had when it was pushed; a package which changes gets a new entry, and the
    # outdated one is dropped when it comes to the top
    my $entry = sub {
        my ($hash) = @_;
        return [ $pkg{$hash}->{fee}, $pkg{$hash}->{size}, $cand{$hash}->received_time // 0, $hash ];
    };
    # a sorted array is a heap
    my @heap = sort { _cmp_entry($a, $b) } map { $entry->($_->hash) } grep { $pkg{$_->hash} } @standard;
    my %failed;   # candidate hash -> 1: package did not fit; cleared if the package shrinks
    my $failures = 0;
    my @included_rates;    # sorted int(fee*1024/size) of selected standard txs with fee > 0
    my $included_zero_fee = 0;

    while (@heap) {
        my $top = $heap[0];
        my $best = $top->[3];
        my $p = $pkg{$best};
        if (!$p || $in_block{$best} || $failed{$best} || $p->{fee} != $top->[0] || $p->{size} != $top->[1]) {
            _heap_pop(\@heap); # outdated
            next;
        }
        # Rebuild: the order of the members is needed, and %dead may have grown since this
        # package was scored. A package which is dead now has no %pkg, its entry is outdated
        $build_pkg->($best)
            or next;
        $p = $pkg{$best};
        if ($p->{fee} != $top->[0] || $p->{size} != $top->[1]) {
            # the score was not current, take the candidate by the right one
            _heap_push(\@heap, $entry->($best));
            next;
        }
        if ($tx_in_block + @{$p->{order}} > MAX_TX_IN_BLOCK || $size + $p->{size} > MAX_BLOCK_SIZE) {
            $failed{$best} = 1;
            last if ++$failures >= MAX_PACKAGE_FAILURES;
            next;
        }
        # The block may contain at most MAX_EMPTY_TX_IN_BLOCK transactions below min_fee
        # (consensus, see Block::Validate); min_fee depends on the final block size, so
        # previously included transactions may fall below it as the block grows
        my $new_min_fee = min_fee($prev_block, $size + $p->{size});
        my $low_fee_tx = $included_zero_fee + _count_below(\@included_rates, $new_min_fee);
        foreach my $tx (map { $cand{$_} } @{$p->{order}}) {
            # Avoid compare floating numbers
            $low_fee_tx++ if $tx->fee == 0 || $tx->fee * 1024 < $new_min_fee * $tx->size;
        }
        if ($low_fee_tx > MAX_EMPTY_TX_IN_BLOCK) {
            my $cur_min_fee = min_fee($prev_block, $size);
            if ($p->{fee} * 1024 < $cur_min_fee * $p->{size} &&
                $included_zero_fee + _count_below(\@included_rates, $cur_min_fee) >= MAX_EMPTY_TX_IN_BLOCK) {
                # No remaining package has feerate above this one, so all are below min_fee
                # and need a low-fee slot; the quota is exhausted and min_fee only grows
                last;
            }
            $failed{$best} = 1;
            last if ++$failures >= MAX_PACKAGE_FAILURES;
            next;
        }
        Debugf("Mempool package for %s: %u txs, fee %li, size %u",
            $cand{$best}->hash_str, scalar(@{$p->{order}}), $p->{fee}, $p->{size}) if @{$p->{order}} > 1;
        foreach my $h (@{$p->{order}}) {
            my $tx = $cand{$h};
            push @selected, $tx;
            $in_block{$h} = 1;
            # The other candidates spending the same outputs can never be included
            foreach my $key (@{$contested{$h} // []}) {
                foreach my $other (@{$spenders{$key}}) {
                    next if $other eq $h;
                    $dead{$other} = 1;
                    delete $pkg{$other};
                    delete $capped{$other};
                }
            }
            $size += $tx->size;
            $tx_in_block++;
            if ($tx->fee == 0) {
                $included_zero_fee++;
            }
            else {
                _insert_rate(\@included_rates, int($tx->fee * 1024 / $tx->size));
            }
        }
        $failures = 0;
        # Rescore the descendants: their remaining (not included) package part changed.
        # A package which has an included transaction loses just it, so it is not built
        # again: with thousands of descendants that was the whole time of the selection.
        # A descendant of a capped or a dead candidate is capped or dead itself (it has
        # all the ancestors of that one), so the walk does not go below them
        my %shrunk;   # candidate hash -> 1: the package lost a member
        my %frontier; # capped candidates right below the included ones and their packages
        foreach my $h (@{$p->{order}}) {
            my ($fee, $tx_size) = ($cand{$h}->fee, $cand{$h}->size);
            my %seen;
            my @stack = @{$children{$h} // []};
            while (defined(my $d = pop @stack)) {
                next if $seen{$d}++;
                if (!$in_block{$d}) { # otherwise a member of this package: only walk through
                    next if $dead{$d};
                    if ($capped{$d}) {
                        $frontier{$d} = 1;
                        next;
                    }
                    my $dp = $pkg{$d}
                        or next;
                    $dp->{fee}  -= $fee;
                    $dp->{size} -= $tx_size;
                    $shrunk{$d} = 1;
                }
                push @stack, @{$children{$d} // []};
            }
        }
        foreach my $d (keys %shrunk) {
            delete $failed{$d}; # the package shrank, it may fit now
            _heap_push(\@heap, $entry->($d));
        }
        # A capped candidate may have few enough ancestors now, and then its children too
        my @retry = keys %frontier;
        while (defined(my $d = pop @retry)) {
            next if !$capped{$d};
            $build_pkg->($d)
                or next;
            _heap_push(\@heap, $entry->($d));
            push @retry, grep { $capped{$_} } @{$children{$d} // []};
        }
    }
    return @selected;
}

# Check inputs of a coinbase/slashing transaction against the current block state
sub _obstructed {
    my ($tx, $block_height, $spent, $in_block) = @_;
    foreach my $in (@{$tx->in}) {
        my $txo = $in->{txo};
        return 1 if $txo->tx_out && $txo->tx_out ne $tx->hash; # already confirmed spent
        return 1 if exists $spent->{$txo->key};                # spent in previous mempool transaction
        my $ph = $txo->tx_in;
        next if $in_block->{$ph};
        if (my $tx_in = QBitcoin::Transaction->get($ph)) {
            return 1 if !defined($tx_in->block_height) || $tx_in->block_height >= $block_height;
        }
        elsif (!QBitcoin::Transaction->get($tx->hash)) {
            return 1; # dropped as dependent on $ph
        }
    }
    return 0;
}

# Depth-first walk over not-yet-included mempool ancestors; emits parents before
# children into $ctx->{order} and sums package fee and size. Walks the graph built by
# choose_for_block() and never looks at the inputs: a package is built many times.
# Returns false if the package is unusable: $ctx->{capped} is set if it exceeds
# MAX_PACKAGE_TX (may shrink after some ancestors are included), otherwise the
# package contains a conflict or a dead ancestor and the root is dead for good.
sub _pkg_dfs {
    my ($hash, $ctx, $graph, $depth) = @_;
    return 1 if $ctx->{seen}{$hash}++;
    return 1 if $graph->{in_block}{$hash};
    if ($depth > MAX_PACKAGE_TX) {
        $ctx->{capped} = 1;
        return 0;
    }
    # A transaction which conflicts with a selected one is dead, never includable
    return 0 if $graph->{dead}{$hash};
    if ($depth && $graph->{capped}{$hash}) {
        # The ancestor has too many ancestors itself, and all of them are ours
        $ctx->{capped} = 1;
        return 0;
    }
    if (my $contested = $graph->{contested}{$hash}) {
        foreach my $key (@$contested) {
            # two members of the package spend the same output; the root needs both,
            # so it is dead, but each member may be valid in another package
            return 0 if $ctx->{pkg_spent}{$key}++;
        }
    }
    foreach my $parent (@{$graph->{parents}{$hash}}) {
        _pkg_dfs($parent, $ctx, $graph, $depth + 1)
            or return 0;
    }
    my $tx = $graph->{cand}{$hash};
    push @{$ctx->{order}}, $hash;
    $ctx->{fee}  += $tx->fee;
    $ctx->{size} += $tx->size;
    if (@{$ctx->{order}} > MAX_PACKAGE_TX) {
        $ctx->{capped} = 1;
        return 0;
    }
    return 1;
}

# Entries of the candidates heap, [ package fee, package size, received time, hash ]:
# package feerate descending (compare without division), then oldest first for determinism
sub _cmp_entry {
    my ($a, $b) = @_;
    return
        $b->[0] * $a->[1] <=> $a->[0] * $b->[1] ||
        $a->[2] <=> $b->[2] ||
        $a->[3] cmp $b->[3];
}

sub _heap_push {
    my ($heap, $entry) = @_;
    my $i = @$heap;
    while ($i) {
        my $up = ($i - 1) >> 1;
        last if _cmp_entry($heap->[$up], $entry) <= 0;
        $heap->[$i] = $heap->[$up];
        $i = $up;
    }
    $heap->[$i] = $entry;
}

sub _heap_pop {
    my ($heap) = @_;
    my $top = $heap->[0];
    my $last = pop @$heap;
    if (@$heap) {
        my $i = 0;
        my $n = @$heap;
        while ((my $child = 2 * $i + 1) < $n) {
            $child++ if $child + 1 < $n && _cmp_entry($heap->[$child + 1], $heap->[$child]) < 0;
            last if _cmp_entry($last, $heap->[$child]) <= 0;
            $heap->[$i] = $heap->[$child];
            $i = $child;
        }
        $heap->[$i] = $last;
    }
    return $top;
}

# $rates is sorted ascending; count entries below $min_fee
sub _count_below {
    my ($rates, $min_fee) = @_;
    my ($lo, $hi) = (0, scalar @$rates);
    while ($lo < $hi) {
        my $mid = ($lo + $hi) >> 1;
        $rates->[$mid] < $min_fee ? ($lo = $mid + 1) : ($hi = $mid);
    }
    return $lo;
}

sub _insert_rate {
    my ($rates, $rate) = @_;
    splice(@$rates, _count_below($rates, $rate + 1), 0, $rate);
}

sub compare_tx {
    # coinbase first, then slashing, then standard: the block layout enforced by
    # Block::Validate (stake, coinbase(s), slashing(s), standard)
    return
        ( $a->coins_created ? 0 : $a->is_slashing ? 1 : 2 ) <=> ( $b->coins_created ? 0 : $b->is_slashing ? 1 : 2 ) ||
        ( $a->up && $b->up ? (
            ($a->up->btc_block_height // 0) <=> ($b->up->btc_block_height // 0) ||
            ($a->up->btc_tx_num       // 0) <=> ($b->up->btc_tx_num       // 0) ||
            ($a->up->btc_out_num      // 0) <=> ($b->up->btc_out_num      // 0)
        ) : 0 ) ||
        $b->fee * $a->size <=> $a->fee * $b->size ||
        ($a->received_time // 0) <=> ($b->received_time // 0) ||
        $a->hash cmp $b->hash;
}

1;
