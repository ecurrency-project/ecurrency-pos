package QBitcoin::Block::Receive;
use warnings;
use strict;

use Scalar::Util qw(refaddr);
use QBitcoin::Const;
use QBitcoin::Log;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::TXO;
use QBitcoin::ProtocolState qw(mempool_synced blockchain_synced skip_scripts last_peer_block_time);
use QBitcoin::CheckPoints qw(checkpoint_hash max_checkpoint_height prev_checkpoint_height);
use QBitcoin::Transaction;
use QBitcoin::ConnectionList;
use QBitcoin::Generate::Control;
use QBitcoin::Notify;
use QBitcoin::Peer;
use Role::Tiny; # This is role for QBitcoin::Block;

# @block_pool - array (by height) of hashes, block by block->hash
# @best_block - pointers to blocks in the main branch
# %descendant - list of block descendants (including pending), as $descendant{$prev_hash}->{$hash}

# Each block has attributes:
# - self_weight - weight calculated by the block contents
# - weight - weight of the branch ended with this block, i.e. self_weight of the block and all its ancestors

# We ignore blocks from peer which has weight less than our best branch
# Last INCORE_LEVELS levels keep in memory, and only then save to the database
# If we receive block with good weight (better than out best) but with unknown ancestor then
# request the ancestor and do not switch the best branch until we have completely linked branch and verify its weight

my @block_pool;
my %block_pool;
my @best_block;
my %descendant;
my $HEIGHT;
my $MIN_INCORE_HEIGHT;
# The best branch from this height up has only the blocks of this node itself: generated here
# or loaded from the database, not received from a peer. The reorg penalty does not protect them.
my $OWN_BRANCH_HEIGHT = 0;

END {
    # free structures
    undef @best_block;
    undef %descendant;
    undef @block_pool;
};

sub best_weight {
    return defined($HEIGHT) ? $best_block[$HEIGHT]->weight : -1;
}

sub blockchain_height {
    return $HEIGHT;
}

sub blockchain_time {
    return defined($HEIGHT) ? timeslot($best_block[$HEIGHT]->time) : 0;
}

sub best_block {
    my $class = shift;
    my ($block_height) = @_;
    $block_height //= $HEIGHT;
    return defined($block_height) ? $best_block[$block_height] : undef;
}

sub min_incore_height {
    return $MIN_INCORE_HEIGHT;
}

sub max_incore_height {
    return $#block_pool;
}

sub to_cache {
    my $self = shift;
    $block_pool[$self->height]->{$self->hash} = $self;
    $block_pool{$self->hash} = $self;
    $self->add_as_descendant();
    $MIN_INCORE_HEIGHT = $self->height if !defined($MIN_INCORE_HEIGHT) || $MIN_INCORE_HEIGHT > $self->height;
}

sub is_cached {
    my $self = shift;
    return exists($block_pool{$self->hash}) && refaddr($block_pool{$self->hash}) == refaddr($self);
}

sub add_as_descendant {
    my $self = shift;
    $descendant{$self->prev_hash}->{$self->hash} = $self if $self->prev_hash;
}

sub del_as_descendant {
    my $self = shift;
    if ($self->prev_hash) {
        delete $descendant{$self->prev_hash}->{$self->hash};
        delete $descendant{$self->prev_hash} unless %{$descendant{$self->prev_hash}};
    }
}

sub descendants {
    my $self = shift;
    return $descendant{$self->hash} ? values %{$descendant{$self->hash}} : ();
}

sub block_pool {
    my $class = shift;
    my ($hash) = @_;
    return $block_pool{$hash};
}

sub receive {
    my $self = shift;
    my ($loaded) = @_;

    return 0 if $block_pool{$self->hash};
    # $self->prev_block must be already loaded by prev_block_load in QBitcoin::Protocol
    # Validation is partial (no script checks) while the best branch is below the last
    # checkpoint: the chain there is settled by the checkpoint hash, and the rules may have
    # changed since. Full validation from the checkpoint on, see the switch below.
    skip_scripts(($HEIGHT // -1) < max_checkpoint_height() ? 1 : 0);
    if (my $err = $self->validate()) {
        Warningf("Incorrect block %s from %s: %s", $self->hash_str, $self->received_from ? $self->received_from->peer->id : "me", $err);
        # Incorrect block
        # NB! Incorrect hash is not this case, hash must be checked earlier
        # Drop descendants, it's not possible to receive correct block with the same hash
        $self->free();
        if ($self->received_from) {
            if ($self->received_from->connection) {
                $self->received_from->abort("invalid_block");
            }
        }
        my $cp_hash = checkpoint_hash($self->height);
        if ($cp_hash && $self->hash ne $cp_hash) {
            # A block with a wrong hash at the checkpoint height. If it extends our best branch
            # below the checkpoint, the chain since the previous checkpoint is from a malicious
            # peer (scripts were skipped during IBD): roll back to allow re-syncing from an
            # honest peer. Otherwise it is an invalid block on a side branch, or the checkpoint
            # block is already in our best branch: nothing to roll back.
            if (defined($HEIGHT) && $self->height == $HEIGHT + 1 && $self->prev_block
                && $best_block[$HEIGHT] && $best_block[$HEIGHT]->hash eq $self->prev_block->hash) {
                _rollback_to_checkpoint($self->height);
            }
            # Ban the offending peer so it is not selected as sync peer again.
            # decrease_reputation() with -MIN_REPUTATION ensures the peer drops
            # below the ban threshold regardless of its current score.
            if ($self->received_from) {
                Warningf("Banning peer %s due to checkpoint hash mismatch", $self->received_from->peer->id);
                $self->received_from->peer->decrease_reputation(-QBitcoin::Peer::MIN_REPUTATION);
                if ($self->received_from->connection) {
                    $self->received_from->connection->disconnect();
                }
            }
        }
        return -1;
    }

    $self->to_cache;
    if ($self->prev_block) {
        $self->prev_block->next_block //= $self;
    }

    # Slashing detection: every validated block (best branch or not) reveals its stake's
    # block_sign_data. If the same stake UTXO already signed a different block in this
    # timeslot, that is equivocation - build the slashing transaction. Only once synced
    # (during sync we replay history, where equivocations are too deep to slash anyway).
    if (blockchain_synced() && @{$self->transactions} && $self->transactions->[0]->is_stake) {
        my $stake = $self->transactions->[0];
        if (my $other = QBitcoin::Slashing->observe($stake, timeslot($self->time))) {
            if ($self->time < SLASHING_START) {
                Warningf("Equivocation detected for stake %s vs %s in block %s height %u, but slashing is not yet active",
                    $stake->hash_str, $other->hash_str, $self->hash_str, $self->height);
            }
            else {
                QBitcoin::Slashing->report_equivocation($stake, $other);
            }
        }
    }

    # zero weight for the new block is ok, accept it
    if ($HEIGHT && ($self->weight < $best_block[$HEIGHT]->weight ||
        ($self->weight == $best_block[$HEIGHT]->weight && $self->branch_height <= $HEIGHT))) {
        my $has_weight = $self->received_from ? ($self->received_from->has_weight // -1) : -1;
        Debugf("Received block %s height %u from %s has too low weight for us: %Lu <= %Lu",
            $self->hash_str, $self->height, $self->received_from ? $self->received_from->peer->id : "me",
            $self->weight, $best_block[$HEIGHT]->weight);
        return 0;
    }

    # We have candidate for the new best branch, validate it
    # Find first common block between current best branch and the candidate
    my $class = ref $self;
    my $new_best;
    for ($new_best = $self; $new_best->height > 0; $new_best = $new_best->prev_block) {
        # "root" best_block for this new branch must be already loaded
        my $best_block = $class->best_block($new_best->height-1);
        last if $best_block && $best_block->hash eq $new_best->prev_hash;
        $new_best->prev_block->next_block = $new_best;
    }
    if (defined($HEIGHT) && $new_best->height == 0 && GENESIS_HASH) {
        die "Error receiving alternative branch";
    }
    # $new_best is first block in new branch after fork, i.e $new_nest->prev_block is in the current best branch
    if ($new_best->height < ($HEIGHT // -1)) {
        if ($new_best->height <= max_checkpoint_height()) {
            Debugf("Reject reorg: fork at height %u is at or below checkpoint %u",
                $new_best->height - 1, max_checkpoint_height());
            return 0;
        }
        # The reorg penalty protects the blocks which the other nodes built: it is calculated for
        # the part of our branch from the fork up to the last block received from a peer, as if
        # this block were the best one. Nobody but us may be on our own blocks above it, so they
        # add their weight to the branch, but no penalty: a heavier branch of the peers replaces
        # them as is. Otherwise a node which did not get the blocks of the peers for a while
        # (network, wrong clock) and built its own branch meanwhile would never return to the
        # branch of the network.
        if ($new_best->height < $OWN_BRANCH_HEIGHT) {
            my $peer_height = $OWN_BRANCH_HEIGHT - 1 < $HEIGHT ? $OWN_BRANCH_HEIGHT - 1 : $HEIGHT;
            # the block is stored if it is not in memory already
            my $peer_block = $best_block[$peer_height] // $class->find(height => $peer_height) // $best_block[$HEIGHT];
            if ($best_block[$HEIGHT]->weight + $peer_block->reorg_penalty($new_best->prev_block) >= $self->weight) {
                Debugf("Alternate branch has weight %Lu more than current %Lu but prevent switching because of reorg penalty for %u levels", $self->weight, $best_block[$HEIGHT]->weight, $peer_height - $new_best->height + 1);
                return 0;
            }
        }
        elsif ($HEIGHT - $new_best->height + 1 >= INCORE_LEVELS) {
            Infof("No reorg penalty for %u levels of our own blocks", $HEIGHT - $new_best->height + 1);
        }
        Infof("Check alternate branch started with block %s height %u with weight %Lu (current best weight %Lu)",
            $new_best->hash_str, $new_best->height, $self->weight, $self->best_weight);
    }

    # Reference slot for contesting a filled past slot: the timeslot of the last block in our
    # OLD branch that actually carried stake weight (self_weight above its bare tx count).
    # Empty/forced blocks we produced - e.g. when our own stake coin was too young to add any
    # weight - must NOT raise this bar: otherwise a peer block that filled a later slot with
    # real stake (riding a heavier parent) would sit at or below our empty tip's slot and so
    # never be contested. Walk the old branch from its tip down to the fork; if none carried
    # stake, fall back to the fork point (the last common block).
    my $last_stake_slot = -1;
    for (my $bl = $best_block[$HEIGHT // -1]; $bl && $bl->height >= $new_best->height; $bl = $bl->prev_block) {
        if (@{$bl->transactions} && $bl->transactions->[0]->is_stake) {
            $last_stake_slot = timeslot($bl->time);
            last;
        }
    }

    # reset all txo in the current best branch (started from the fork block) as unspent;
    # then set output in all txo in the new branch and check it against possible double-spend
    for (my $bl = $class->best_block($HEIGHT // $new_best->height); $bl && $bl->height >= $new_best->height; $bl = $bl->prev_block_load) {
        $bl->prev_block_load->next_block = $bl if $bl->prev_block_load;
        Debugf("Remove block %s height %u from the best branch", $bl->hash_str, $bl->height);
        foreach my $tx (reverse @{$bl->transactions}) {
            $tx->unconfirm($bl);
        }
    }
    my $old_best = $class->best_block($new_best->height);
    for (my $bl = $new_best; $bl; $bl = $bl->next_block) {
        Debugf("Add block %s height %u to the best branch", $bl->hash_str, $bl->height);
        my $fail_tx = $bl->validate_chain();

        if ($fail_tx) {
            Debugf("Revert block %s height %u from best branch", $bl->hash_str, $bl->height);
            for (my $bl1 = $bl->prev_block; $bl1 && $bl1->height >= $new_best->height; $bl1 = $bl1->prev_block) {
                Debugf("Revert block %s height %u from the best branch", $bl1->hash_str, $bl1->height);
                foreach my $tx (reverse @{$bl1->transactions}) {
                    $tx->unconfirm($bl1);
                }
            }

            $old_best->prev_block->next_block = $old_best if $old_best && $old_best->prev_block;
            for (my $bl1 = $old_best; $bl1; $bl1 = $bl1->next_block) {
                Debugf("Return block %s height %u to the best branch", $bl1->hash_str, $bl1->height);
                my $num = 0;
                foreach my $tx (@{$bl1->transactions}) {
                    $tx->confirm($bl1, $num++);
                }
            }
            $bl->drop_branch();
            if ($self->received_from) {
                if ($self->received_from->connection) {
                    $self->received_from->abort("incorrect_block");
                }
            }
            return -1;
        }
    }

    # set best branch
    $new_best->prev_block->next_block = $new_best if $new_best->prev_block;
    if ($new_best->height <= QBitcoin::Block->max_db_height && !$loaded) {
        # Remove stored blocks in old best branch to keep database blockchain consistent during saving new branch
        # and do not create huge sql transactions
        QBitcoin::Block->delete_by(height => { '>=' => $new_best->height });
        QBitcoin::Block->max_db_height($new_best->height-1);
    }
    # While installing the new branch, find its lowest block in a slot later than the last
    # stake-carrying block of our old branch ($last_stake_slot): that slot was effectively
    # empty in our branch (we either had no block there or only an empty/forced one), so its
    # block is a candidate to contest (a weak validator may have grabbed the smoothed reward
    # by filling it back in time). Its height is handed to QBitcoin::Generate via
    # generate_level so the next generate() pass tries to contest it on weight. Done
    # structurally here (no generation logic) to keep receive() isolated; generate() decides
    # whether the slot is actually in the past and worth contesting.
    my $contest_level;
    # Our own blocks which replace the blocks of a peer start our part of the branch not lower
    # than at the fork: what is below may be loaded from the database and is not known as ours
    $OWN_BRANCH_HEIGHT = $new_best->height if $OWN_BRANCH_HEIGHT > $new_best->height;
    for (my $bl = $new_best; $bl; $bl = $bl->next_block) {
        if (!defined($contest_level) && timeslot($bl->time) > $last_stake_slot) {
            $contest_level = $bl->height;
        }
        $best_block[$bl->height] = $bl;
        if ($bl->received_from) {
            $OWN_BRANCH_HEIGHT = $bl->height + 1;
            last_peer_block_time(time());
        }
    }
    if (blockchain_synced() && !$loaded && $self->received_from && $contest_level) {
        QBitcoin::Generate::Control->generate_level($contest_level);
        QBitcoin::Generate::Control->generate_new();
    }

    # Notify about confirmed transactions to tracked addresses
    if (!$loaded && blockchain_synced() && QBitcoin::Notify->enabled()) {
        for (my $bl = $new_best; $bl; $bl = $bl->next_block) {
            QBitcoin::Notify->check_block($bl);
        }
    }

    if ($self->received_from && $self->self_weight) {
        $self->received_from->peer->add_reputation(blockchain_synced() ? 2 : 0.02);
        if ($self->rcvd && $self->rcvd ne $self->received_from->peer->ip && $self->rcvd ne "\x00"x16) {
            my $src_peer = QBitcoin::Peer->get_or_create(type_id => PROTOCOL_QBITCOIN, ip => $self->rcvd);
            $src_peer->add_reputation(blockchain_synced() ? 1 : 0.01) if $src_peer;
        }
    }

    if (defined($HEIGHT) && $new_best->height <= $HEIGHT) {
        Debugf("%s block height %u hash %s, best branch altered, weight %Lu, %u transactions",
            $self->received_from ? "received" : "loaded", $self->height,
            $self->hash_str, $self->weight, scalar(@{$self->transactions}));
    }
    else {
        Debugf("%s block height %u hash %s in the best branch, weight %Lu, %u transactions",
            $self->received_from ? "received" : "loaded", $self->height,
            $self->hash_str, $self->weight, scalar(@{$self->transactions}));
    }

    if (blockchain_synced()) {
        my $timeslot = timeslot(time());
        if ($timeslot > timeslot($new_best->time)) {
            QBitcoin::Generate::Control->generate_new();
        }
        elsif ($self->received_from && $old_best && $old_best->prev_block && $self->prev_block
               && $self->prev_block->weight > $old_best->prev_block->weight) {
            QBitcoin::Generate::Control->generate_new();
        }
        my $last_forced_time = $timeslot - ($timeslot - GENESIS_TIME) % (BLOCK_INTERVAL * FORCE_BLOCKS);
        if (!$loaded && timeslot($self->time) >= $last_forced_time) {
            $self->announce_to_peers();
        }
    }

    my $old_height = $HEIGHT;
    if (defined($HEIGHT) && $self->height < $HEIGHT) {
        foreach my $n ($self->height+1 .. $HEIGHT) {
            delete $best_block[$n];
        }
        $HEIGHT = $self->height;
    }

    if ($old_best) {
        # Drop old branch to free my txo for possibility to make new stake transactions
        # Drop if the old branch has the same or less height than the new best branch
        # or if it contains my stake transactions
        # Otherwise it's possible to receive new block with the old branch and it will become the best again
        my $self_branch = 0;
        if ($old_height < $self->height) {
            for (my $bl = $old_best; $bl; $bl = $bl->next_block) {
                if (!$bl->received_from && @{$bl->transactions} && $bl->transactions->[0]->is_stake) {
                    $self_branch = 1;
                    last;
                }
            }
        }
        if ($old_height >= $self->height || $self_branch) {
            $old_best->drop_branch();
        }
    }

    if ($self->height > ($HEIGHT // -1)) {
        # It's the first block in this level
        # Store and free old level (if it's in the best branch)
        $HEIGHT = $self->height;
        if ($HEIGHT >= INCORE_LEVELS) {
            my $class = ref($self);
            $class->cleanup_old_blocks();
        }
    }

    if (skip_scripts() && $HEIGHT >= max_checkpoint_height()) {
        # The last checkpoint is reached: everything from now on is validated by the current
        # rules. Blocks and transactions received so far were validated only partially, and
        # the pending ones (blocks above the checkpoint waiting for their transactions or
        # ancestors, mempool and pending transactions) may be invalid by the current rules.
        # Drop them all, they will be received again with the full validation.
        Infof("Checkpoint height %u reached, full validation from now on", max_checkpoint_height());
        skip_scripts(0);
        QBitcoin::Block->drop_all_pending();
        QBitcoin::Transaction->drop_all_pending();
        $_->drop() foreach QBitcoin::Transaction->mempool_list();
    }

    # Remove transactions with spent inputs from the mempool
    # Do it only when we got new best block
    # b/c the best chain may has several transactions with inputs spent in our chain,
    # and we should not cleanup mempool after receive each of these transactions
    if (mempool_synced() && blockchain_synced()) {
        QBitcoin::Transaction->cleanup_mempool();
    }

    return 0;
}

sub _rollback_to_checkpoint {
    my ($failed_height) = @_;

    my $target_height = prev_checkpoint_height($failed_height);
    Warningf("Rolling back blockchain from height %u to %d to recover from checkpoint failure",
        $HEIGHT // -1, $target_height);

    # Unconfirm and free in-memory blocks (those not yet stored to DB)
    while (defined($HEIGHT) && $HEIGHT > $target_height) {
        my $h = $HEIGHT;
        if (my $bl = delete $best_block[$h]) {
            foreach my $tx (reverse @{$bl->transactions}) {
                $tx->unconfirm($bl);
            }
            $bl->free();
        }
        $HEIGHT--;
    }
    $HEIGHT = undef if defined($HEIGHT) && $HEIGHT < 0;

    # Clear next_block pointer on new best tip
    if (defined($HEIGHT) && $best_block[$HEIGHT]) {
        $best_block[$HEIGHT]->next_block(undef);
    }

    # Handle blocks already stored to DB
    my $class = 'QBitcoin::Block';
    if ($class->max_db_height > $target_height) {
        QBitcoin::Block->delete_since_height($target_height + 1);
        $class->max_db_height($target_height);
    }

    $MIN_INCORE_HEIGHT = undef if defined($MIN_INCORE_HEIGHT) && $MIN_INCORE_HEIGHT > $target_height + 1;
}

sub store_blocks {
    my $class = shift;
    defined($HEIGHT) or return;
    my $time = time();
    for (my $level = QBitcoin::Block->max_db_height + 1; $level <= $HEIGHT; $level++) {
        if ($time - $best_block[$level]->time >= INCORE_TIME) {
            $best_block[$level]->store();
        }
    }
}

sub want_cleanup_branch {
    no warnings 'recursion'; # recursion may be deeper than perl default 100 levels
    my ($block) = @_;
    while (1) {
        return 0 if $block->received_from && $block->received_from->syncing
            && ($block->received_from->has_weight // -1) > QBitcoin::Block->best_weight;
        return 0 if $block->height > ($HEIGHT // -1) - INCORE_LEVELS;
        my @descendants = $block->descendants;
        # avoid too deep recursion
        my $next_block = pop @descendants
            or last;
        foreach my $descendant (@descendants) {
            if (want_cleanup_branch($descendant)) {
                drop_branch($descendant);
            }
            else {
                return 0;
            }
        }
        $block = $next_block;
    }
    return 1;
}

sub cleanup_old_blocks {
    my $class = shift;
    my $first_free_height = ($HEIGHT // -1) - INCORE_LEVELS;
    my $max_db_height = $class->max_db_height;
    $first_free_height = $max_db_height if $first_free_height > $max_db_height;
    for (my $free_height = $MIN_INCORE_HEIGHT // -1; $free_height <= $first_free_height; $free_height++) {
        if ($free_height < $first_free_height) {
            foreach my $bl (values %{$block_pool[$free_height+1]}) {
                next if $best_block[$free_height+1] && $bl->hash eq $best_block[$free_height+1]->hash; # cleanup best branch after all other
                # cleanup only full branches; if prev_block has single descendant then this branch was already checked
                if ($bl->prev_block && scalar($bl->prev_block->descendants) == 1) {
                    if (!$best_block[$free_height] || $bl->prev_block->hash ne $best_block[$free_height]->hash) {
                        next;
                    }
                }
                drop_branch($bl) if want_cleanup_branch($bl);
            }
        }
        last if keys(%{$block_pool[$free_height]}) > 1;
        if ($best_block[$free_height]) {
            foreach my $descendant (grep { $_->is_pending } $best_block[$free_height]->descendants) {
                $descendant->drop_pending() if want_cleanup_branch($descendant);
            }
            my @descendants = $best_block[$free_height]->descendants;
            if (@descendants > 1 || (@descendants == 1 && !$best_block[$free_height+1])) {
                last;
            }
            # we have only best block on this level without descendants in alternate branches, drop it and cleanup the level
            $best_block[$free_height]->free();
            foreach my $descendant (@descendants) {
                $descendant->prev_block(undef);
            }
            delete $best_block[$free_height];
        }
        elsif (%{$block_pool[$free_height]}) {
            last;
        }
        delete $block_pool[$free_height];
        Debugf("Level %u cleared", $free_height);
        $MIN_INCORE_HEIGHT++;
    }
}

sub free {
    my ($block) = @_;

    Debugf("Free block %s height %u from memory cache", $block->hash_str, $block->height);
    if ($block->prev_block) {
        if ($block->prev_block->next_block && $block->prev_block->next_block->hash eq $block->hash) {
            $block->prev_block->next_block(undef);
        }
        $block->prev_block(undef);
    }
    $block->next_block(undef);
    delete $block_pool[$block->height]->{$block->hash};
    delete $block_pool{$block->hash};
    $block->del_as_descendant();
    $block->free_tx();
    $block->drop_pending();
}

sub drop_branch {
    no warnings 'recursion'; # recursion may be deeper than perl default 100 levels
    my ($block) = @_;

    # Change recursion to loop for chain with single descendant to avoid too deep recursion for drop long chains
    # Drop starting with leaves (fresh blocks) to root (blocks with lower height)
    # to prevent too long stake transactions dependency and deep recursion during drop dependent transactions
    my $cur_block = $block;
    while (my @descendants = $cur_block->descendants) {
        $cur_block = pop @descendants;
        foreach my $descendant (@descendants) {
            $descendant->drop_branch(); # recursively
        }
    }
    while (1) {
        my $prev_block = $cur_block->prev_block;
        $cur_block->free();
        last if $cur_block->hash eq $block->hash;
        $cur_block = $prev_block;
    }
}

sub prev_block {
    my $self = shift;
    if (@_) {
        if ($_[0]) {
            $_[0]->hash eq $self->prev_hash
                or die "Incorrect block linking";
            $self->{height} //= $_[0]->height + 1;
            return $self->{prev_block} = $_[0];
        }
        else {
            # It's not set "unexising" prev, it's free pointer which will be load again on demand
            delete $self->{prev_block}; # load again on demand
            return undef;
        }
    }
    return $self->{prev_block} if exists $self->{prev_block}; # undef means we have no such block
    return undef unless $self->prev_hash; # genesis block has no ancestors
    if (my $prev_block = $block_pool{$self->prev_hash}) {
        $self->{prev_block} = $prev_block;
        $self->{height} = $prev_block->height + 1;
    }
    return $self->{prev_block};
}

sub prev_block_load {
    my $self = shift;
    return $self->{prev_block} if exists $self->{prev_block}; # undef means we have no such block
    return undef unless $self->prev_hash; # genesis block has no ancestors
    return $self->{prev_block} if $self->prev_block; # exists in block_pool
    my $class = ref($self);
    if (my $prev_block = $class->find(hash => $self->prev_hash)) {
        $prev_block->to_cache;
        $best_block[$prev_block->height] = $prev_block;
        $self->{prev_block} = $prev_block;
        $self->{height} = $prev_block->height + 1;
    }
    return $self->{prev_block};
}

sub announce_to_peers {
    my $self = shift;

    foreach my $connection (QBitcoin::ConnectionList->connected(PROTOCOL_QBITCOIN)) {
        next if $self->received_from && $connection->peer->id eq $self->received_from->peer->id;
        next unless $connection->protocol->can('announce_block');
        next unless $connection->protocol->greeted;
        $connection->protocol->announce_block($self);
    }
}

sub unconfirm {
    my $self = shift;

    $self->hash eq $best_block[$HEIGHT]->hash
        or die "Can unconfirm only best block";
    my $height = $HEIGHT;
    foreach my $tx (reverse @{$self->transactions}) {
        $tx->unconfirm($self);
    }
    $self->free();
    delete $best_block[$height]
        if $best_block[$height] && refaddr($best_block[$height]) == refaddr($self);
    $HEIGHT--;
}

1;
