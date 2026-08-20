package QBitcoin::Transaction;
use warnings;
use strict;
use feature 'state';

use Tie::IxHash;
use Digest::SHA;
use List::Util qw(sum0);
use Scalar::Util qw(refaddr);
use Math::BigFloat;
use QBitcoin::Const;
use QBitcoin::Log;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Accessors qw(mk_accessors);
use QBitcoin::ORM qw(find fetch create delete :types);
use QBitcoin::Crypto qw(hash160 hash256 sha256);
use QBitcoin::Address qw(address_by_hash);
use QBitcoin::TXO;
use QBitcoin::Delegation;
use QBitcoin::Coinbase;
use QBitcoin::Slashing;
use QBitcoin::Slashing::Stored;
use QBitcoin::ValueUpgraded qw(level_by_total);
use QBitcoin::ConnectionList;
use QBitcoin::Notify;
use QBitcoin::ProtocolState qw(skip_scripts blockchain_synced);
use QBitcoin::Generate::Control;
use QBitcoin::Coins;
use Bitcoin::Serialized;

use Role::Tiny::With;
with 'QBitcoin::Transaction::Tokens';
with 'QBitcoin::Transaction::Signature';

use constant FIELDS => {
    id           => NUMERIC, # db primary key for reference links
    hash         => BINARY,
    block_height => NUMERIC,
    block_pos    => NUMERIC,
    fee          => NUMERIC,
    size         => NUMERIC,
    tx_type      => NUMERIC,
    token_id     => NUMERIC,
};

use constant TABLE => 'transaction';

use constant ATTR => qw(
    received_time
    received_from
    in
    out
    up
    input_pending
    input_detached
    blocks
    block_sign_data
    rcvd
    in_raw
    block_time
    drop_immune
    upgrade_level
    token_hash
    slashing
    legacy_signature
);

mk_accessors(keys %{&FIELDS}, ATTR);

my %TRANSACTION;      # in-memory cache transaction objects by tx_hash
my %TX_SEQ_DEPENDS;   # txo depends min_rel_time or min_rel_block_height
my %PENDING_INPUT_TX; # 2-level hash $pending_hash => $hash; value - transaction object
my %PENDING_TX_INPUT; # hash of pending transaction objects by tx_hash
tie(%PENDING_TX_INPUT, 'Tie::IxHash'); # Ordered by age, to remove oldest

my $MEMPOOL_SIZE = 0;           # total size of txs in mempool
my $MEMPOOL_ZERO_FEE_COUNT = 0; # count of zero-fee txs in mempool
my $MEMPOOL_WORST;

END {
    # Free all references to txo for graceful free %TXO hash
    undef %TRANSACTION;
};

sub get_by_hash { # cached or load from database
    my $class = shift;
    my ($tx_hash) = @_;

    return $class->get($tx_hash) // $class->find(hash => $tx_hash);
}

# return block_height or undef for unknown transaction, -1 for mempool (unconfirmed)
sub check_by_hash {
    my $class = shift;
    my ($tx_hash) = @_;

    my $block_height;
    if (my $tx = $class->get($tx_hash)) {
        $block_height = $tx->block_height // -1;
    }
    elsif (my ($tx_hash) = $class->fetch(hash => $tx_hash)) {
        $block_height = $tx_hash->{block_height};
    }
    else {
        return undef;
    }
    return $block_height || "0e0";
}

sub get { # only cached
    my $class = shift;
    my ($tx_hash) = @_;

    return $TRANSACTION{$tx_hash};
}

sub is_mempool_limited {
    $_[0]->{tx_type} == TX_TYPE_STANDARD || is_tokens_type($_[0]->{tx_type});
}

sub _mempool_insert {
    my ($tx) = @_;
    return unless $tx->is_mempool_limited;
    if ($MEMPOOL_SIZE == 0 || (defined($MEMPOOL_WORST) && compare_tx($tx, $MEMPOOL_WORST) > 0)) {
        $MEMPOOL_WORST = $tx;
    }
    $MEMPOOL_SIZE += $tx->size;
    $MEMPOOL_ZERO_FEE_COUNT++ if $tx->fee == 0;
}

sub _mempool_remove {
    my ($tx) = @_;
    return unless $tx->is_mempool_limited;
    $MEMPOOL_SIZE -= $tx->size;
    $MEMPOOL_ZERO_FEE_COUNT-- if $tx->fee == 0;
    if (defined($MEMPOOL_WORST) && $tx->hash eq $MEMPOOL_WORST->hash) {
        undef $MEMPOOL_WORST;
    }
}

sub mempool_worst_tx {
    if (!defined($MEMPOOL_WORST) && $MEMPOOL_SIZE) {
        foreach my $tx (grep { !defined($_->block_height) && $_->is_mempool_limited } values %TRANSACTION) {
            if (!defined($MEMPOOL_WORST) || compare_tx($tx, $MEMPOOL_WORST) > 0) {
                $MEMPOOL_WORST = $tx;
            }
        }
    }
    return $MEMPOOL_WORST;
}

sub add_to_cache {
    my $self = shift;

    if (exists $TRANSACTION{$self->hash}) {
        die "receive already loaded transaction " . $self->hash_str . "\n";
    }
    $TRANSACTION{$self->hash} = $self;

    foreach my $in (@{$self->in}) {
        $in->{txo}->spent_add($self);
    }

    if (!defined($self->block_height)) {
        _mempool_insert($self);
    }
}

sub delete_from_cache {
    my $self = shift;

    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        if (delete $TX_SEQ_DEPENDS{$txo->tx_in}->{$self->hash}) {
            delete $TX_SEQ_DEPENDS{$txo->tx_in} unless %{$TX_SEQ_DEPENDS{$txo->tx_in}};
        }
    }

    _mempool_remove($self);
    delete $TRANSACTION{$self->hash};
}

sub save {
    my $self = shift;

    $self->add_to_cache();

    foreach my $in (@{$self->in}) {
        # Exclude from my utxo spent unconfirmed, do not use them for stake transactions
        $in->{txo}->del_my_utxo() if $self->fee >= 0 && $in->{txo}->is_my;
    }

    # Notify about outputs to tracked addresses (mempool event)
    if (QBitcoin::Notify->enabled()) {
        foreach my $txo (@{$self->out}) {
            QBitcoin::Notify->check_output($txo, $self);
        }
    }

    return 0;
}

sub receive {
    no warnings 'recursion'; # recursion may be deeper than perl default 100 levels
    my $self = shift;

    if ($self->validate_hash() or $self->validate()) {
        foreach my $in (@{$self->in}) {
            $in->{txo}->spent_del($self);
        }
        return -1;
    }

    # Admission control: check if mempool has room for this tx
    if (!want_tx($self)) {
        Debugf("Transaction %s rejected by mempool admission control (fee %li, size %u)",
            $self->hash_str, $self->fee, $self->size);
        foreach my $in (@{$self->in}) {
            $in->{txo}->spent_del($self);
        }
        return undef; # ignored, not invalid
    }

    if ($self->save()) {
        foreach my $in (@{$self->in}) {
            $in->{txo}->spent_del($self);
        }
        return -1;
    }

    # Evict lowest-priority transactions if over limits
    if ($MEMPOOL_SIZE > MAX_MEMPOOL_SIZE * 2) {
        evict_mempool();
    }

    if ($self->is_slashing) {
        # A valid slashing tx (built locally or received) bans the equivocated stake:
        # any block built on it is now invalid. Trigger (re)generation to drop such a
        # branch if it is currently best.
        QBitcoin::Slashing->ban_from_tx($self);
        QBitcoin::Generate::Control->generate_new() if blockchain_synced();
    }

    if ($self->up && !skip_scripts()) {
        # Under the partial validation the lock script of the btc output is not checked (see
        # Coinbase::deserialize), so the record is not stored here: with the transaction dropped
        # when the checkpoint is reached, Coinbase::get_new would build our own coinbase
        # transaction from the record, invalid by the current rules. The record of a confirmed
        # transaction is stored with the transaction (store).
        $self->up->store; # and update $self->up->tx_out here if already stored
    }

    Debugf("Process tx %s fee %li size %u", $self->hash_str, $self->fee, $self->size);
    $self->process_pending();
    return 0;
}

sub received_from_peer {
    my $self = shift;
    return $self->received_from && $self->received_from->can('peer');
}

sub process_pending {
    no warnings 'recursion'; # recursion may be deeper than perl default 100 levels
    my $self = shift;
    if (my $pending = delete $PENDING_INPUT_TX{$self->hash}) {
        foreach my $tx (values %$pending) {
            if (!$tx->add_pending_tx($self)) {
                $tx->drop();
                next;
            }
            if (!$tx->is_pending) {
                Debugf("Process transaction %s pending for %s", $tx->hash_str, $self->hash_str);
                foreach my $in (@{$tx->in}) {
                    $in->{txo}->spent_confirm($tx);
                }
                $tx->calculate_fee();
                $tx->received_from->process_tx($tx);
            }
        }
    }
}

sub add_pending_tx {
    my $self = shift;
    my ($tx) = @_;

    my $tx_in;
    if ($self->{input_pending} && ($tx_in = delete $self->{input_pending}->{$tx->hash})) {
        foreach my $in (grep { defined($_) } values %$tx_in) {
            my $txo = QBitcoin::TXO->get($in);
            if (!$txo) {
                Warningf("Transaction %s has no output %u for tx %s input",
                    $self->hash_str($in->{tx_out}), $in->{num}, $self->hash_str);
                return undef;
            }
            if ($txo->set_redeem_script($in->{redeem_script}) != 0) {
                Warningf("Incorrect redeem_script for input %s on %s", $txo->tx_in_str, $self->hash_str);
                return undef;
            }
            if ($tx->is_pending) {
                $self->{input_detached}->{$tx->hash} //= [];
                push @{$self->{input_detached}->{$tx->hash}}, { txo => $txo, siglist => $in->{siglist} };
            }
            else {
                push @{$self->in}, { txo => $txo, siglist => $in->{siglist} };
            }
            $txo->spent_add($self);
        }
        if (!%{$self->{input_pending}}) {
            delete $self->{input_pending};
        }
    }
    elsif ($self->{input_detached} && ($tx_in = delete $self->{input_detached}->{$tx->hash})) {
        push @{$self->in}, @$tx_in;
        if (!%{$self->{input_detached}}) {
            delete $self->{input_detached};
        }
    }
    if (!($self->{input_pending} && %{$self->{input_pending}}) && !($self->{input_detached} && %{$self->{input_detached}})) {
        $self->in = [ sort { _cmp_inputs($a, $b) } @{$self->in} ];
        delete $PENDING_TX_INPUT{$self->hash};
    }
    $self->received_from->has_pending(1) if $self->received_from;
    return $self;
}

sub add_to_block {
    my $self = shift;
    my ($block) = @_;
    $self->{blocks}->{$block->hash} = 1;
    $self->{received_time} //= $block->time; # for transactions loaded from database, they may be unconfirmed and go to mempool
}

sub del_from_block {
    my $self = shift;
    my ($block) = @_;
    delete $self->{blocks}->{$block->hash};
    if (!%{$self->{blocks}}) {
        if (defined($self->block_height)) {
            # Confirmed, not mempool
            $self->free();
        }
        elsif ($self->is_stake) {
            $self->drop();
        }
    }
}

sub in_blocks {
    my $self = shift;
    return $self->{blocks} ? (keys %{$self->{blocks}}) : ();
}

sub mempool_list {
    my $class = shift;
    return grep { !defined($_->block_height) && $_->fee >= 0 } values %TRANSACTION;
}

# This method calls when the confirmed transaction stored into the database and is not needed in memory anymore
# TXO (input and output) will free from %TXO hash by DESTROY() method, they have weaken reference for this
sub free {
    my $self = shift;
    return if $self->in_blocks;
    if (defined($self->block_height) && !$self->id) {
        die "Attempt to free not stored transaction " . $self->hash_str . " confirmed in block " . $self->block_height . "\n";
    }
    foreach my $in (@{$self->in}) {
        $in->{txo}->spent_del($self);
    }
    $self->delete_from_cache;
}

# Drop the transaction from mempool and all dependent transactions if any
sub drop {
    no warnings 'recursion'; # recursion may be deeper than perl default 100 levels
    my $self = shift;
    if (!$TRANSACTION{$self->hash} && !exists $PENDING_TX_INPUT{$self->hash}) {
        Debugf("Attempt to drop not cached transaction %s (already dropped?)", $self->hash_str);
        return 1;
    }
    if (defined($self->block_height)) {
        Errf("Attempt to drop confirmed transaction %s, block height %u", $self->hash_str, $self->block_height);
        die "Can't drop confirmed transaction " . $self->hash_str . "\n";
    }
    if ($self->in_blocks) {
        Debugf("Transaction %s is in loaded unconfirmed blocks, do not drop", $self->hash_str);
        return;
    }
    if ($self->drop_immune) {
        Debugf("Transaction %s is drop-immune, do not drop", $self->hash_str);
        return;
    }
    foreach my $out (@{$self->out}) {
        foreach my $dep_tx ($out->spent_list, $out->spent_pending) {
            Infof("Drop transaction %s dependent on %s", $dep_tx->hash_str, $self->hash_str);
            $dep_tx->drop()
                or return; # Do not drop the tx if any dependent transaction is in unconfirmed block, at any depth
        }
    }
    foreach my $in (@{$self->in}, map { @$_ } values %{$self->input_detached // {}}) {
        $in->{txo}->spent_del($self);
    }
    if ($self->is_pending) {
        Debugf("Drop pending transaction %s", $self->hash_str);
        delete $PENDING_TX_INPUT{$self->hash};
        foreach my $tx_in (keys(%{$self->input_detached // {}}), keys(%{$self->input_pending // {}})) {
            delete $PENDING_INPUT_TX{$tx_in}->{$self->hash};
            delete $PENDING_INPUT_TX{$tx_in} unless %{$PENDING_INPUT_TX{$tx_in}};
        }
    }
    else {
        Debugf("Drop transaction %s from mempool", $self->hash_str);
        foreach my $out (@{$self->out}) {
            $out->del_my_utxo if $out->is_my;
        }
        foreach my $txo (map { $_->{txo} } @{$self->in}) {
            if ($txo->is_my && $txo->unspent) {
                # add to my_utxo list only if it was confirmed in the best branch
                my $class = ref $self;
                my $tx_in = $class->get($txo->tx_in);
                if (!$tx_in || defined($tx_in->block_height)) {
                    $txo->add_my_utxo;
                }
            }
        }
        $self->delete_from_cache;
    }
    return 1;
}

# Remove unneeded stake transactions and transactions with confirmed spent inputs
sub cleanup_mempool {
    my $class = shift;
    my @tx = grep { !$_->in_blocks && !defined($_->block_height) } values %TRANSACTION;
    foreach my $tx (@tx) {
        if ($tx->is_stake) {
            if ($tx->drop()) {
                Infof("Drop stake tx %s not related to any known blocks", $tx->hash_str);
            }
            next;
        }
        if (UPGRADE_POW && $tx->is_coinbase) {
            my $drop;
            if ($tx->up->tx_out) {
                $drop = "already spent in " . $tx->hash_str($tx->up->tx_out);
            }
            elsif (my $best = QBitcoin::Block->best_block) {
                if (($best->upgraded // 0) >= UPGRADE_MAX_VALUE) {
                    $drop = "upgrade threshold reached";
                }
            }
            if ($drop) {
                if ($tx->drop()) {
                    Infof("Drop coinbase tx %s from mempool: %s", $tx->hash_str, $drop);
                }
            }
            next;
        }
        if ($tx->is_slashing) {
            # A slashing tx is kept only while it can be included (see want_tx): it may be
            # accepted for a block which is gone now, or the last stakes became heavier.
            if (!QBitcoin::Slashing->includable($tx)) {
                if ($tx->drop()) {
                    Infof("Drop slashing tx %s: its stake is too light to win a block", $tx->hash_str);
                }
                next;
            }
            # A slashing tx intentionally double-spends the equivocating stake's UTXO:
            # its input is "already spent" by the block we mean to slash. Keep it so we
            # can land it by unconfirming that block (see QBitcoin::Generate). Drop only
            # once the target is buried deeper than the slashing window can reorg.
            my $db_height = QBitcoin::Block->max_db_height // 0;
            my $buried = 1;
            foreach my $in (@{$tx->in}) {
                my $out = $in->{txo}->tx_out;
                if (!$out) {
                    $buried = 0;
                    last;
                }
                my $spent_tx = $class->get($out)
                    or next; # Spent transaction not in cache, maybe already confirmed and freed
                my $h = $spent_tx->block_height;
                if (!defined($h) || $h > $db_height) {
                    $buried = 0;
                    last;
                }
            }
            if ($buried && $tx->drop()) {
                Infof("Drop slashing tx %s: target buried beyond the slashing window", $tx->hash_str);
            }
            next;
        }
        if ($tx->is_tokens && time() >= SIGN_TOKEN_HASH_START) {
            if ($tx->legacy_signature && $tx->token_hash) {
                if ($tx->drop()) {
                    Infof("Drop legacy-signature token tx %s", $tx->hash_str);
                }
                next;
            }
        }
        my $spent_txo;
        foreach my $in (@{$tx->in}) {
            my $txo = $in->{txo};
            if ($txo->tx_out) {
                # Already confirmed spent
                $spent_txo = $txo;
                last;
            }
        }
        if ($spent_txo) {
            if ($tx->drop()) {
                Infof("Drop mempool tx %s b/c input %s:%u was already spent in %s",
                    $tx->hash_str, $spent_txo->tx_in_str, $spent_txo->num, $tx->hash_str($spent_txo->tx_out));
            }
            next;
        }
    }
}

sub store {
    my $self = shift;
    $self->is_cached or die "store not cached transaction " . $self->hash_str;
    # we are in sql transaction
    if ($self->is_tokens && length($self->token_hash // "")) {
        my ($tokens_tx) = QBitcoin::Transaction->fetch(hash => $self->token_hash);
        $self->token_id = $tokens_tx->{id};
    }
    $self->create();
    if ($self->is_slashing && $self->slashing) {
        # Persist the equivocation evidence so the transaction can be rebuilt (and its
        # hash re-verified) on load.
        QBitcoin::Slashing::Stored->create({
            tx_id => $self->id,
            %{$self->slashing->stored_fields},
        });
    }
    foreach my $in (@{$self->in}) {
        $in->{txo}->store_spend($self),
    }
    foreach my $txo (@{$self->out}) {
        $txo->store($self);
    }
    if (my $coinbase = $self->up) {
        $coinbase->store; # if not stored on receive (partial validation)
        $coinbase->store_published($self);
    }
}

sub hash_str {
    my $arg = pop;
    my $hash = ref($arg) ? $arg->hash : $arg;
    return unpack("H*", substr($hash, 0, 4));
}

sub serialize {
    my $self = shift;

    my $data = pack("c", $self->tx_type);
    $data .= $self->slashing->serialize if $self->is_slashing && $self->slashing; # equivocation evidence
    $data .= varstr($self->token_hash // "") if $self->is_tokens;
    $data .= varint(scalar @{$self->in});
    # Slashing inputs spend the equivocated UTXOs without a signature, so they carry an
    # empty siglist and empty redeem_script (the evidence authorizes the spend).
    if ($self->is_slashing) {
        $data .= serialize_input_noscript($_) foreach @{$self->in};
    }
    elsif ($self->is_clawback) {
        # The clawed back outputs are spent without their scripts, the same form as a slashing input
        $data .= $self->is_clawback_input($_) ? serialize_input_noscript($_) : serialize_input($_) foreach @{$self->in};
    }
    else {
        $data .= serialize_input($_) foreach @{$self->in};
    }
    $data .= varint(scalar @{$self->out});
    $data .= serialize_output($_) foreach @{$self->out};
    if (my $coinbase = $self->is_coinbase) {
        $data .= UPGRADE_POW ? varint($self->upgrade_level) . serialize_coinbase($self->up) : pack("Q<", $self->coins_created);
    }
    return $data;
}

sub serialize_unsigned {
    my $self = shift;

    my $data = pack("c", $self->tx_type);
    $data .= $self->slashing->serialize if $self->is_slashing && $self->slashing; # equivocation evidence
    $data .= varstr($self->token_hash // "") if $self->is_tokens;
    $data .= varint(scalar @{$self->in});
    if ($self->in_raw) {
        $data .= serialize_input_raw($_) foreach @{$self->in_raw};
    }
    else {
        $data .= $self->is_clawback_input($_) ? serialize_input_noscript($_) : serialize_input_unsigned($_) foreach @{$self->in};
    }
    $data .= varint(scalar @{$self->out});
    $data .= serialize_output($_) foreach @{$self->out};
    return $data;
}

# The hash signed by an input: hash256 of the signed data. The data has the same parts in the same order
# for all the sighash types:
#   the transaction type;
#   the count of the inputs signed by all the signatures and these inputs: all the inputs of the transaction,
#   or none with SIGHASH_ANYONECANPAY;
#   the count of the outputs signed by all the signatures and these outputs: all the outputs of the transaction
#   with SIGHASH_ALL, or none;
#   if none of the outputs: the count of the own outputs of the input and these outputs, that is the output
#   with the number of the input for SIGHASH_SINGLE, or none;
#   after the own output, if all the inputs are signed: its number, which is the number of the input among them;
#   if none of the inputs: the input itself;
#   the token hash, the block sign data of a stake.
# An input without the output of its number has nothing to sign with SIGHASH_SINGLE: there is no hash for it,
# so the signature is not valid. Signing no outputs instead would make it a signature of SIGHASH_NONE.
# The signatures of a stake sign the block too, and the block sign data does not cover the stake itself:
# only a signature of all its inputs and outputs signs the whole block. There is no hash of a stake for the other
# sighash types: anyone could change what such a signature does not sign, and that would be another valid block
# with the same signature.
# The sighash type is not a part of the signed data, so the data itself must tell what it covers: otherwise
# a signature of one type would fit another transaction as a signature of another type. Each part tells its own size
# and the counts before a part tell if it is there, so the data is read back in one way only. A signature without
# SIGHASH_ANYONECANPAY has at least its own input among all the inputs and a valid transaction has an output,
# so the counts are not the same for any two sighash types: a signature fits one type only.
# The signed data is hashed by parts and is never built as a string. All the inputs are the same for all
# the signatures without SIGHASH_ANYONECANPAY, all the outputs are the same for all the signatures with
# SIGHASH_ALL | SIGHASH_ANYONECANPAY: they are hashed once and each signature continues from that state,
# so the signatures of all the inputs hash the transaction once and not once per input.
# The hash is cached, so many checks of the same input do not repeat it. Reset when block_sign_data changes.
sub sign_hash {
    my $self = shift;
    my ($input_num, $sighash_type) = @_;

    # A stake is signed as a whole only: its signature is the signature of the block
    return undef if $self->is_stake && $sighash_type != SIGHASH_ALL;
    # So is a clawback: its clawed back inputs have no signatures of their own, so anyone could add
    # an output of the token as such an input to a transaction which is not signed as a whole
    return undef if $self->is_clawback && $sighash_type != SIGHASH_ALL;

    my $per_input = ($sighash_type & SIGHASH_ANYONECANPAY) || $sighash_type == SIGHASH_SINGLE;
    my $cached_hash = $per_input ? \$self->{sign_hash}->[$sighash_type]->[$input_num] : \$self->{sign_hash}->[$sighash_type];
    return $$cached_hash if defined($$cached_hash);

    my $data = pack("C", $self->tx_type);
    my $anyonecanpay = $sighash_type & SIGHASH_ANYONECANPAY;
    $sighash_type &= ~SIGHASH_ANYONECANPAY;
    my $sha;
    if ($anyonecanpay) {
        # None of the inputs is signed by all the signatures, the own input goes after the outputs
        $sha = Digest::SHA->new(256)->add($data, varint(0));
    }
    else {
        $self->{sign_inputs} //= Digest::SHA->new(256)->add($data, varint(scalar @{$self->in}),
            map { serialize_input_for_sign($_) } @{$self->in});
        $sha = $self->{sign_inputs}->clone;
    }
    if ($sighash_type == SIGHASH_ALL) {
        if ($anyonecanpay && $self->{sign_outputs}) {
            $sha = $self->{sign_outputs}->clone;
        }
        else {
            $sha->add(varint(scalar @{$self->out}), map { serialize_output($_) } @{$self->out});
            # The own input goes after the outputs, so they are hashed once for all the inputs signed this way
            $self->{sign_outputs} = $sha->clone if $anyonecanpay;
        }
    }
    elsif ($sighash_type == SIGHASH_SINGLE || $sighash_type == SIGHASH_NONE) {
        # None of the outputs is signed by all the signatures, the own outputs of the input follow: one or none
        my @own = $sighash_type == SIGHASH_SINGLE ? ( $self->out->[$input_num] // return undef ) : ();
        $sha->add(varint(0), varint(scalar @own), map { serialize_output($_) } @own);
        # The number of the own output is the number of the input among all the signed inputs: without it
        # the signature would fit any other input of the same key with the same output
        $sha->add(varint($input_num)) if @own && !$anyonecanpay;
    }
    else {
        Warningf("Unsupported sighash type %s in transaction %s", $sighash_type, $self->hash_str);
        return undef;
    }
    $sha->add(serialize_input_for_sign($self->in->[$input_num])) if $anyonecanpay;
    # We do not need to sign coinbase transactions
    if ($self->is_tokens && length($self->token_hash // "")) {
        $sha->add($self->token_hash);
    }
    if ($self->is_stake) {
        # It's stake tx which signs block, add block info
        $sha->add($self->block_sign_data);
    }
    return $$cached_hash = sha256($sha->digest);
}

sub type_as_text {
    my $self = shift;
    return TX_TYPES_NAMES->[$self->tx_type];
}

# For JSON RPC output
sub as_hashref {
    my $self = shift;
    my $res = {
        size => $self->size //= length($self->serialize),
        in   => $self->in_raw ? [ map { inputraw_as_hashref($_) } @{$self->in_raw} ] : [ map { input_as_hashref($_) } @{$self->in} ],
        out  => [ map { $self->output_as_hashref($_) } @{$self->out} ],
        type => $self->type_as_text,
    };
    $res->{hash} = $res->{txid} = unpack("H*", $self->hash) if defined $self->hash;
    $res->{fee} = $self->fee / DENOMINATOR if defined $self->fee;
    $res->{up} = $self->up->as_hashref if $self->up;
    $res->{coins_created} = $self->coins_created / DENOMINATOR if !UPGRADE_POW && defined $self->coins_created;
    $res->{time} = $self->received_time if defined $self->received_time;
    $res->{token_id} = unpack("H*", $self->token_hash // "") if $self->is_tokens;
    return $res;
}

sub input_as_hashref {
    my $in = shift;
    $in->{siglist} or die "Undefined siglist during input_as_hashref";
    # An input spent without its script (slashing, clawback) may have no redeem_script: its address is of its txo
    my $redeem_script = $in->{txo}->redeem_script // "";
    my $alg = 0;
    $alg = unpack("xC", $in->{siglist}->[0]) if @{$in->{siglist}} && length($in->{siglist}->[0]) > 1;
    my $hash = !defined($in->{txo}->redeem_script) ? $in->{txo}->scripthash :
        $alg & CRYPT_ALGO_POSTQUANTUM ? hash256($redeem_script) : hash160($redeem_script);
    return {
        txid          => unpack("H*", $in->{txo}->tx_in),
        num           => $in->{txo}->num+0,
        siglist       => [ map { unpack("H*", $_) } @{$in->{siglist}} ],
        redeem_script => unpack("H*", $redeem_script),
        address       => address_by_hash($hash),
    };
}

sub inputraw_as_hashref {
    my $in = shift;
    $in->{siglist} or die "Undefined siglist during input_as_hashref";
    my $redeem_script = $in->{redeem_script} // "";
    my $hash;
    if ($redeem_script) {
        my $alg = 0;
        $alg = unpack("xC", $in->{siglist}->[0]) if @{$in->{siglist}} && length($in->{siglist}->[0]) > 1;
        $hash = $alg & CRYPT_ALGO_POSTQUANTUM ? hash256($redeem_script) : hash160($redeem_script);
    }
    return {
        txid          => unpack("H*", $in->{tx_out}),
        num           => $in->{num}+0,
        siglist       => [ map { unpack("H*", $_) } @{$in->{siglist} // []} ],
        redeem_script => unpack("H*", $redeem_script),
        $redeem_script ? ( address => address_by_hash($hash) ) : (),
    };
}

sub serialize_siglist {
    my $siglist = shift;
    return varint(scalar @$siglist) . join("", map { varstr($_) } @$siglist);
}

sub serialize_input_unsigned {
    my $in = shift;
    return $in->{txo}->tx_in . varint($in->{txo}->num) . serialize_siglist($in->{siglist} // []) . varstr($in->{txo}->redeem_script // "");
}

sub serialize_input_raw {
    my $in = shift;
    return $in->{tx_out} . varint($in->{num}) . serialize_siglist($in->{siglist} // []) . varstr($in->{redeem_script} // "");
}

sub serialize_input {
    my $in = shift;
    my $siglist = $in->{siglist} // die "Undefined siglist during serialize_input";
    my $redeem_script = $in->{txo}->redeem_script // die "Undefined redeem_script during serialize_input";
    return $in->{txo}->tx_in . varint($in->{txo}->num) . serialize_siglist($siglist) . varstr($redeem_script);
}

sub serialize_input_for_sign {
    my $in = shift;
    return $in->{txo}->tx_in . varint($in->{txo}->num);
}

# Slashing input: no signature, no redeem_script (the equivocation evidence authorizes
# the spend). Serialized canonically as empty siglist + empty redeem_script so every
# node produces byte-identical slashing transactions.
sub serialize_input_noscript {
    my $in = shift;
    return $in->{txo}->tx_in . varint($in->{txo}->num) . serialize_siglist([]) . varstr("");
}

sub deserialize_siglist {
    my $data = shift;
    my $num = $data->get_varint() // return undef;
    $num <= MAX_SIGLIST_SIZE or return undef;
    my @siglist = map { $data->get_string() // return undef } 1 .. $num;
    return \@siglist;
}

sub deserialize_input {
    my $data = shift;
    my $tx_out = $data->get(32) // return undef;
    my $num = $data->get_varint() // return undef;
    $num < MAX_OUTPUTS_PER_TX or return undef;
    my $siglist = deserialize_siglist($data) // return undef;
    my $redeem_script = $data->get_string() // return undef;
    return {
        tx_out        => $tx_out,
        num           => $num,
        siglist       => $siglist,
        redeem_script => $redeem_script,
    };
}

sub serialize_output {
    my $out = shift;
    return pack("Q<", $out->value) . varstr($out->scripthash) . varstr($out->data);
}

sub deserialize_output {
    my $data = shift;
    return {
        value      => unpack("Q<", $data->get(8) // return undef),
        scripthash => ( $data->get_string() // return undef ),
        data       => ( $data->get_string() // return undef ),
    };
}

sub output_as_hashref {
    my $self = shift;
    my $out = shift;
    my $value = $out->value;
    my $res = {
        value   => Math::BigFloat->new($value) / DENOMINATOR,
        address => $out->address,
    };
    if ($self->is_tokens) {
        $res = { %$res, %{$self->token_output_as_hashref($out)} };
    }
    elsif (length($out->data)) {
        if (ord($out->data) eq ord(TXO_DATA_TAG)) {
            $res->{tag} = substr($out->data, 1);
        }
        else {
            $res->{data} = unpack("H*", $out->data);
        }
    }
    return $res;
}

sub serialize_coinbase {
    my $coinbase = shift;
    return $coinbase->serialize;
}

sub deserialize_coinbase {
    my ($data, $upgrade_level) = @_;
    return QBitcoin::Coinbase->deserialize($data, $upgrade_level);
}

sub deserialize {
    my $class = shift;
    my ($data) = @_;
    my $start_index = $data->index;
    my $tx_type = unpack("c", $data->get(1));
    my $slashing;
    if ($tx_type == TX_TYPE_SLASHING) {
        $slashing = QBitcoin::Slashing->deserialize($data) // return undef;
    }
    my $token_hash;
    $token_hash = $data->get_string() if is_tokens_type($tx_type);
    my $inputs = $data->get_varint // return undef;
    $inputs <= MAX_INPUTS_PER_TX or return undef;
    my @input  = map { deserialize_input($data)  // return undef } 1 .. $inputs;
    my $outputs = $data->get_varint // return undef;
    $outputs <= MAX_OUTPUTS_PER_TX or return undef;
    my @output = map { deserialize_output($data) // return undef } 1 .. $outputs;
    my $up;
    my $upgrade_level;
    if ($tx_type == TX_TYPE_COINBASE) {
        if (UPGRADE_POW) {
            $upgrade_level = $data->get_varint;
            $upgrade_level < level_by_total(MAX_VALUE)
                or return undef;
            $up = deserialize_coinbase($data, $upgrade_level) // return undef;
            # Below the last checkpoint the lock script is not checked (see Coinbase::deserialize),
            # take the scripthash from the transaction output as the full validation would require
            $up->scripthash = $output[0]->{scripthash} if skip_scripts() && $up->scripthash eq ZERO_HASH && @output;
        }
        else {
            $up = unpack("Q<", $data->get(8) // return undef);
        }
    }
    my $end_index = $data->index;
    $data->index = $start_index;
    my $tx_raw_data = $data->get($end_index - $start_index);
    my $hash = tx_data_hash($tx_raw_data);

    # A slashing transaction carries two stake transactions
    my $max_size = $tx_type == TX_TYPE_SLASHING ? MAX_SLASHING_TX_SIZE : MAX_TX_SIZE;
    if ($end_index - $start_index > $max_size) {
        Warningf("Transaction size %u exceeds maximum %u", $end_index - $start_index, $max_size);
        return undef;
    }

    my $self = $class->new(
        in_raw        => \@input,
        out           => create_outputs(\@output, $hash, is_tokens_type($tx_type) ? $token_hash || $hash : undef),
        $up ? UPGRADE_POW ? ( up => $up, upgrade_level => $upgrade_level ) : ( coins_created => $up ) : (),
        tx_type       => $tx_type,
        is_tokens_type($tx_type) ? ( token_hash => $token_hash ) : (),
        $slashing ? ( slashing => $slashing ) : (),
        hash          => $hash,
        size          => $end_index - $start_index,
        received_time => time(),
    );
    return $self;
}

sub is_pending {
    my $self = shift;
    return exists $PENDING_TX_INPUT{$self->hash};
}

sub has_pending {
    my $class = shift;
    my ($hash) = @_;
    return exists $PENDING_TX_INPUT{$hash};
}

sub load_txo {
    my $self = shift;

    # Slashing inputs are spent without a signature (no redeem_script): load them in
    # "unsigned" mode so the empty redeem_script is accepted; validate_slashing checks
    # the equivocation evidence instead of the input scripts.
    $self->load_inputs($self->is_slashing)
        or return undef; # transaction has no such output or incorrect redeem script
    $_->save foreach @{$self->out};

    if ($self->input_pending || $self->input_detached) {
        # put the transaction into separate "waiting" pull (limited size) and reprocess it by each received transaction
        foreach my $tx_in (keys %{$self->input_pending // {}}) {
            Debugf("Save transaction %s as pending for %s", $self->hash_str, $self->hash_str($tx_in));
            # request pending inputs
            if (!$PENDING_INPUT_TX{$tx_in}) {
                $self->received_from->request_tx($tx_in) if $self->received_from && $self->received_from->can('request_tx');
            }
            $PENDING_INPUT_TX{$tx_in}->{$self->hash} = $self;
        }
        foreach my $tx_in (keys %{$self->input_detached // {}}) {
            Debugf("Save transaction %s dependent on pending %s", $self->hash_str, $self->hash_str($tx_in));
            $PENDING_INPUT_TX{$tx_in}->{$self->hash} = $self;
        }
        $PENDING_TX_INPUT{$self->hash} = $self;
        foreach my $in (map { @$_ } values %{$self->input_detached // {}}) {
            $in->{txo}->spent_add($self);
        }
        $self->drop_immune = 1;
        if (keys %PENDING_TX_INPUT > MAX_PENDING_TX) {
            foreach my $pending_tx_hash (keys %PENDING_TX_INPUT) {
                my $pending_tx = $PENDING_TX_INPUT{$pending_tx_hash}
                    or next; # already dropped as dependent in this loop
                if ($pending_tx->drop()) {
                    Debugf("Drop old pending transaction %s", $pending_tx->hash_str);
                    last if keys %PENDING_TX_INPUT <= MAX_PENDING_TX;
                }
            }
        }
        delete $self->{drop_immune};
    }
    else {
        $self->calculate_fee();
    }

    foreach my $in (@{$self->in}) {
        $in->{txo}->spent_add($self);
    }

    return $self;
}

sub calculate_fee {
    my $self = shift;

    # "+0" is needed to avoid rounding float values in case of NV value exists in addition to IV
    $self->fee = sum0(map { $_->{txo}->value+0 } @{$self->in}) + $self->coins_created - sum0(map { $_->value+0 } @{$self->out});
}

sub coins_created {
    my $self = shift;

    if (UPGRADE_POW) {
        return $self->up ? $self->up_value : 0;
    }
    else {
        return $self->{coins_created} // 0;
    }
}

sub create_outputs {
    my ($outputs, $hash, $token_hash) = @_;
    my @txo;
    my $num = 0;
    foreach my $out (@$outputs) {
        my $txo = QBitcoin::TXO->new_txo({
            value      => $out->{value},
            scripthash => $out->{scripthash},
            data       => $out->{data},
            tx_in      => $hash,
            num        => $num++,
            length($token_hash // "") ? ( token_hash => $token_hash ) : (),
        });
        push @txo, $txo;
    }
    return \@txo;
}

# get inputs as hashes from $self->in_raw
# and save them to $self->in and $self->input_pending
# request input_pending from remote ($self->received_from)
sub load_inputs {
    my $self = shift;
    my ($unsigned) = @_;
    # An input may have no redeem_script if the transaction is not signed yet ($unsigned) or the input
    # is spent without its script: all the inputs of a slashing, the clawed back inputs of a clawback

    my @loaded_inputs;
    my @need_load_txo;
    my %unknown_inputs;
    my %pending_inputs;
    my $inputs = delete $self->{in_raw};
    foreach my $in (@$inputs) {
        if (my $txo = QBitcoin::TXO->get($in)) {
            unless ((($unsigned || $self->is_clawback_input($in)) && $in->{redeem_script} eq "") || $txo->set_redeem_script($in->{redeem_script}) == 0) {
                Warningf("Incorrect redeem_script for input %s on %s", $txo->tx_in_str, $self->hash_str);
                return undef;
            }
            if (exists $PENDING_TX_INPUT{$in->{tx_out}}) {
                Infof("input %s:%u is pending in transaction %s",
                    $self->hash_str($in->{tx_out}), $in->{num}, $self->hash_str);
                $pending_inputs{$in->{tx_out}} //= [];
                push @{$pending_inputs{$in->{tx_out}}}, {
                    txo     => $txo,
                    siglist => $in->{siglist},
                };
            }
            else {
                push @loaded_inputs, {
                    txo     => $txo,
                    siglist => $in->{siglist},
                };
            }
        }
        else {
            push @need_load_txo, $in;
        }
    }

    if (@need_load_txo) {
        # var @txo here needed to prevent free txo objects as unused just after load
        my @txo = QBitcoin::TXO->load(@need_load_txo);
        my $class = ref $self;
        foreach my $in (@need_load_txo) {
            if (my $txo = QBitcoin::TXO->get($in)) {
                unless ((($unsigned || $self->is_clawback_input($in)) && $in->{redeem_script} eq "") || $txo->set_redeem_script($in->{redeem_script}) == 0) {
                    Warningf("Incorrect redeem_script for input %s on %s", $txo->tx_in_str, $self->hash_str);
                    return undef;
                }
                if (exists $PENDING_TX_INPUT{$in->{tx_out}}) {
                    Infof("input %s:%u is pending in transaction %s",
                        $self->hash_str($in->{tx_out}), $in->{num}, $self->hash_str);
                    $pending_inputs{$in->{tx_out}} //= [];
                    push @{$pending_inputs{$in->{tx_out}}}, {
                        txo     => $txo,
                        siglist => $in->{siglist},
                    };
                }
                else {
                    push @loaded_inputs, {
                        txo     => $txo,
                        siglist => $in->{siglist},
                    };
                }
            }
            else {
                if ($class->check_by_hash($in->{tx_out})) {
                    Warningf("Transaction %s has no output %u for tx %s input",
                        $self->hash_str($in->{tx_out}), $in->{num}, $self->hash_str);
                    return undef;
                }
                else {
                    Infof("input %s:%u not found in transaction %s",
                        $self->hash_str($in->{tx_out}), $in->{num}, $self->hash_str);
                    $unknown_inputs{$in->{tx_out}}->{$in->{num}} = $in;
                }
            }
        }
    }
    $self->in = [ sort { _cmp_inputs($a, $b) } @loaded_inputs ];
    $self->input_pending  = \%unknown_inputs if %unknown_inputs;
    $self->input_detached = \%pending_inputs if %pending_inputs;
    return $self;
}

sub _cmp_inputs {
    my ($in1, $in2) = @_;
    return $in1->{txo}->tx_in cmp $in2->{txo}->tx_in || $in1->{txo}->num <=> $in2->{txo}->num;
}

sub tx_data_hash {
    my ($tx_raw_data) = @_;
    return hash256($tx_raw_data);
}

sub calculate_hash {
    my $self = shift;
    my $tx_raw_data = $self->serialize;
    $self->size = length($tx_raw_data);
    $self->hash = tx_data_hash($tx_raw_data);
}

sub is_standard { $_[0]->{tx_type} == TX_TYPE_STANDARD }
sub is_stake    { $_[0]->{tx_type} == TX_TYPE_STAKE    }
sub is_coinbase { $_[0]->{tx_type} == TX_TYPE_COINBASE }
# A tokens transaction of any type, see TOKENS_TX_TYPES
sub is_tokens   { is_tokens_type($_[0]->{tx_type}) }
sub is_clawback { $_[0]->{tx_type} == TX_TYPE_TOKENS_CLAWBACK }
sub is_slashing { $_[0]->{tx_type} == TX_TYPE_SLASHING }

sub validate_coinbase {
    my $self = shift;
    # Each upgrade should correspond fixed and deterministic tx hash for qbitcoin
    if (@{$self->in}) {
        Warningf("Mixed input and coinbase in the transaction %s", $self->hash_str);
        return -1;
    }
    if (@{$self->out} != 1) {
        Warningf("Incorrect coinbase transaction %s: %u outputs, must be 1", $self->hash_str, scalar @{$self->out});
        return -1;
    }
    if ($self->out->[0]->data ne '') {
        Warningf("Incorrect transaction %s, coinbase can't contain data", $self->hash_str);
        return -1;
    }
    if (UPGRADE_POW) {
        if (!$self->up) {
            Warningf("Incorrect transaction %s, no coinbase information nor inputs", $self->hash_str);
            return -1;
        }
        $self->up->validate() == 0
            or return -1;
        if ($self->up->scripthash ne $self->out->[0]->scripthash) {
            Warningf("Mismatch scripthash for coinbase transaction %s", $self->hash_str);
            return -1 unless $config->{fake_coinbase};
            $self->up->scripthash = $self->out->[0]->scripthash;
        }
        if ($self->out->[0]->value != coinbase_value($self->up_value)) {
            Warningf("Mismatch value for coinbase transaction %s", $self->hash_str);
            return -1;
        }
    }
    else {
        Warningf("Coinbase denied, invalid transaction %s", $self->hash_str);
        return -1 unless $config->{fake_coinbase};
    }
    return 0;
}

sub validate_hash {
    my $self = shift;

    # Do not use calculate_hash() here: it would overwrite $self->hash. That hash is the
    # identity key under which the transaction's outputs are registered in the global TXO
    # cache and its inputs are marked as spent (see load_txo). If we changed it here and the
    # transaction is then rejected, the cleanup (spent_del / weakened %TXO entries) would use
    # the new hash and fail to release the old registrations, leaking the transaction and its
    # txo (observed as "Attempt to override already loaded txo" on the next attempt).
    my $tx_raw_data = $self->serialize;
    my $hash = tx_data_hash($tx_raw_data);
    if ($hash ne $self->hash) {
        # The most common cause is non-canonical input order: inputs must be serialized
        # sorted by (tx_in, num), the same order the node uses to compute the hash.
        Warningf("Incorrect serialized transaction has different hash: %s != %s (inputs must be sorted by tx_in, num)",
            $self->hash_str($hash), $self->hash_str);
        return -1;
    }
    $self->size = length($tx_raw_data);
    return 0;
}

sub validate {
    my $self = shift;

    if ($self->is_coinbase) {
        return 0 if skip_scripts();
        if (UPGRADE_FINISHED) {
            Warningf("Coinbase transaction %s rejected: upgrade finished", $self->hash_str);
            return -1;
        }
        return $self->validate_coinbase;
    }
    if ($self->is_slashing) {
        return 0 if skip_scripts();
        return $self->validate_slashing;
    }
    # Transaction must contains at least one output (can't spend all inputs as fee)
    if (!@{$self->out}) {
        Warningf("No outputs in transaction %s", $self->hash_str);
        return -1;
    }
    # Transaction must contains at least one input
    if (!@{$self->in} && !$self->is_stake) {
        Warningf("No inputs in transaction %s", $self->hash_str);
        return -1;
    }
    foreach my $out (@{$self->out}) {
        if ($out->value < 0 || $out->value > MAX_VALUE) {
            Warningf("Incorrect output value %ld in transaction %s", $out->value, $self->hash_str);
            return -1;
        }
        if (length($out->data) > MAX_TXO_DATA_SIZE) {
            Warningf("Too large output data size %u in transaction %s", length($out->data), $self->hash_str);
            return -1;
        };
        if (length($out->scripthash) > 32) {
            Warningf("Incorrect scripthash size %u in transaction %s", length($out->scripthash), $self->hash_str);
            return -1;
        }
    }
    my $class = ref $self;
    my %inputs;
    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        if ($inputs{$txo->key}++) {
            Warningf("Input %s:%u included in transaction %s twice",
                $txo->tx_in_str, $txo->num, $self->hash_str);
            return -1;
        }
        if (length($txo->redeem_script // "") > MAX_REDEEM_SCRIPT_SIZE) {
            Warningf("Too large redeem script size %u in transaction %s input %s:%u",
                length($txo->redeem_script), $self->hash_str, $txo->tx_in_str, $txo->num);
            return -1;
        }
        if (length(serialize_siglist($in->{siglist} // [])) > MAX_SIGLIST_SIZE) {
            Warningf("Too large siglist size in transaction %s input %s:%u",
                $self->hash_str, $txo->tx_in_str, $txo->num);
            return -1;
        }
    }
    if ($self->is_stake) {
        if ($self->fee >= 0) {
            Warningf("Fee for stake transaction %s is %li, not negative",
                $self->hash_str, $self->fee);
            return -1;
        }
        if (!skip_scripts()) {
            # A slashing refund can never be staked (see txo_stakeable)
            foreach my $in (@{$self->in}) {
                if (!$class->txo_stakeable($in->{txo})) {
                    Warningf("Stake transaction %s spends slashing refund %s:%u",
                        $self->hash_str, $in->{txo}->tx_in_str, $in->{txo}->num);
                    return -1;
                }
            }
        }
    }
    elsif ($self->is_standard || $self->is_tokens) {
        if ($self->fee < 0) {
            Warningf("Fee for standard transaction %s is %li, can't be negative",
                $self->hash_str, $self->fee);
            return -1;
        }
        if ($self->fee == 0 && $self->size > MAX_EMPTY_TX_SIZE) {
            Warningf("Transaction %s with zero fee has too large size %u, fee must be at least 1 satoshi if size > %u bytes",
                $self->hash_str, $self->size, MAX_EMPTY_TX_SIZE);
            return -1;
        }
        # Signcheck for stake transaction depends on block it relates to,
        # so skip this check while block_sign_data is not known, check from valid_for_block()
        if (!skip_scripts()) {
            $self->check_input_script == 0
                or return -1;
        }
        # Is this a token transaction?
        if ($self->is_tokens) {
            $self->validate_tokens_tx() == 0
                or return -1;
        }
    }
    else {
        Warningf("Unknown type %d for transaction %s", $self->tx_type, $self->hash_str);
        return -1;
    }
    return 0;
}

# TX_TYPE_SLASHING: trustless penalty for equivocation. Carries evidence that one
# validator signed two conflicting blocks (same stake UTXO, same timeslot); spends the
# shared UTXOs without a signature and refunds each owner its value minus SLASHING_FINE
# (the fine is the fee). The whole transaction is deterministic given the evidence, so
# we re-derive its inputs/outputs and require an exact match - any deviation is invalid.
sub validate_slashing {
    my $self = shift;

    my $evidence = $self->slashing or do {
        Warningf("Slashing transaction %s has no evidence", $self->hash_str);
        return -1;
    };
    if (!@{$self->in}) {
        Warningf("Slashing transaction %s has no inputs", $self->hash_str);
        return -1;
    }
    if (!@{$self->out}) {
        Warningf("Slashing transaction %s has no outputs", $self->hash_str);
        return -1;
    }
    # A received transaction is limited on deserialization; the one this node builds
    # for the stakes it has seen is not deserialized, and peers must be able to receive it
    if ($self->size > MAX_SLASHING_TX_SIZE) {
        Warningf("Slashing transaction %s size %u exceeds maximum %u",
            $self->hash_str, $self->size, MAX_SLASHING_TX_SIZE);
        return -1;
    }
    my $info = $evidence->verify($self->in);
    if (!$info) {
        Warningf("Slashing transaction %s carries invalid equivocation evidence", $self->hash_str);
        return -1;
    }
    my $shared = $info->{shared};
    if (@{$self->in} != keys %$shared) {
        Warningf("Slashing transaction %s spends %u inputs but evidence has %u equivocated UTXOs",
            $self->hash_str, scalar @{$self->in}, scalar keys %$shared);
        return -1;
    }
    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        if (!$shared->{$txo->key}) {
            Warningf("Slashing transaction %s spends non-equivocated input %s:%u",
                $self->hash_str, $txo->tx_in_str, $txo->num);
            return -1;
        }
        # A slashed UTXO must be a stakeable one, so a slashing refund can never be
        # slashed again. The evidence only proves double-signing, not that the signed
        # stakes could enter a valid block - so without this rule a malicious delegate
        # (whose covenant branch only allows spending into a stake) could fabricate
        # conflicting stake signatures on the refund and grind the owner's coins down
        # SLASHING_FINE at a time. Together with the stake-input rule above this makes
        # an owner's standard spend the only way out for a refund.
        if (!(ref $self)->txo_stakeable($txo)) {
            Warningf("Slashing transaction %s spends slashing refund %s:%u",
                $self->hash_str, $txo->tx_in_str, $txo->num);
            return -1;
        }
        if (@{$in->{siglist} // []}) {
            Warningf("Slashing transaction %s input %s:%u must carry no signature",
                $self->hash_str, $txo->tx_in_str, $txo->num);
            return -1;
        }
    }
    # Outputs must be the canonical, deterministic refund.
    my @want = QBitcoin::Slashing->canonical_outputs($self->in);
    if (@want != @{$self->out}) {
        Warningf("Slashing transaction %s has %u outputs, expected %u canonical refunds",
            $self->hash_str, scalar @{$self->out}, scalar @want);
        return -1;
    }
    for my $i (0 .. $#want) {
        if (serialize_output($self->out->[$i]) ne serialize_output($want[$i])) {
            Warningf("Slashing transaction %s output %u is not the canonical refund", $self->hash_str, $i);
            return -1;
        }
    }
    if ($self->fee <= 0) {
        Warningf("Slashing transaction %s fine (fee) %li must be positive", $self->hash_str, $self->fee);
        return -1;
    }
    return 0;
}

sub valid_for_block {
    my $self = shift;
    my ($block) = @_;
    if ($self->is_stake) {
        $self->block_sign_data = $block->sign_data;
        delete $self->{sign_hash}; # signed data includes block_sign_data
        if (!skip_scripts()) {
            $self->check_input_script == 0
                or return -1;
        }
    }
    if ($self->is_tokens && $self->token_hash) {
        if (timeslot($block->time) < SIGN_TOKEN_HASH_START) {
            return -1 if !$self->legacy_signature;
        }
        else {
            return -1 if $self->legacy_signature;
        }
    }
    if (!skip_scripts()) {
        ( $self->min_tx_time // "Inf" ) <= timeslot($block->time)
            or return -1;
        ( $self->min_tx_block_height // "Inf" ) <= $block->height
            or return -1;
    }
    return 0;
}

sub check_input_script {
    my $self = shift;
    # The scripts set the locks anew, nothing is kept from the previous check:
    # a stake transaction is checked for each block, and its scripts may set other locks there
    $self->{min_tx_time} = -1;
    $self->{min_tx_block_height} = -1;
    delete $self->{min_tx_rel_time};
    delete $self->{min_tx_rel_block_height};
    delete @$_{qw(min_rel_time min_rel_block_height)} foreach @{$self->in};
    # Slashing inputs are spent without a signature, so there is no input script to
    # evaluate (the txo may not even have its redeem_script revealed); the equivocation
    # evidence is checked by validate_slashing instead. Reached lazily via
    # min_tx_time()/min_tx_block_height() for a mempool slashing tx.
    return 0 if $self->is_slashing;
    foreach my $num (0 .. $#{$self->in}) {
        my $in = $self->in->[$num];
        # A clawed back output is spent by the token permission, not by its script (validate_tokens_tx)
        next if $self->is_clawback_input($in);
        if ($in->{txo}->check_script($in->{siglist}, $self, $num) != 0) {
            Warningf("Unmatched check script for input %s:%u in transaction %s",
                $in->{txo}->tx_in_str, $in->{txo}->num, $self->hash_str);
            return -1;
        }
        # Set txo min_rel_time to STAKE_MATURITY if previous tx is stake or slashing:
        if (($self->is_standard || $self->is_tokens) && ($in->{min_rel_time} // -1) < STAKE_MATURITY) {
            my $tx_in_type = (ref $self)->type_by_hash($in->{txo}->tx_in);
            if (!defined($tx_in_type)) {
                Errf("No input transaction %s for txo", $in->{txo}->tx_in_str);
                return -1;
            }
            if ($tx_in_type == TX_TYPE_STAKE || $tx_in_type == TX_TYPE_SLASHING) {
                $in->{min_rel_time} = STAKE_MATURITY;
            }
        }
    }
    return 0;
}

sub type_by_hash {
    my $class = shift;
    my ($hash) = @_;

    if (my $tx = $class->get($hash)) {
        return $tx->tx_type;
    }
    elsif (my ($tx_hashref) = $class->fetch(hash => $hash)) {
        return $tx_hashref->{tx_type};
    }
    else {
        return undef;
    }
}

# Can this output be an input of a stake transaction? A slashing refund cannot:
# equivocation means the staking setup is broken (or a delegate is dishonest), so the
# punished coins are banned from staking and from repeated slashing (both enforced in
# validate()) until the owner moves them with a standard spend. An unknown creating tx
# passes: a real txo implies its transaction is known, only synthetic txos in tests
# resolve to undef. Memoized on the txo: the answer never changes for a given output.
sub txo_stakeable {
    my $class = shift;
    my ($txo) = @_;
    return $txo->{stakeable} //=
        ($class->type_by_hash($txo->tx_in) // 0) == TX_TYPE_SLASHING ? 0 : 1;
}

sub announce {
    my $self = shift;
    my $recv_peer = $self->received_from_peer ? $self->received_from->peer : undef;
    foreach my $connection (QBitcoin::ConnectionList->connected(PROTOCOL_QBITCOIN)) {
        next if $recv_peer && $connection->peer->id eq $recv_peer->id;
        next unless $connection->protocol->can("announce_tx");
        next unless $connection->protocol->greeted;
        $connection->protocol->announce_tx($self);
    }
}

sub pre_load {
    my $class = shift;
    my ($attr) = @_;
    if (!$TRANSACTION{$attr->{hash}}) {
        # Load TXO for inputs and outputs
        my @outputs = QBitcoin::TXO->load_stored_outputs($attr->{id}, $attr->{hash});
        $attr->{out} = \@outputs;
        if ($attr->{tx_type} == TX_TYPE_COINBASE) {
            if (UPGRADE_POW) {
                my $upgrade = QBitcoin::Coinbase->load_stored_coinbase($attr->{id}, $attr->{hash});
                if ($upgrade) {
                    $attr->{up} = $upgrade;
                    $attr->{upgrade_level} = $upgrade->upgrade_level;
                    $attr->{up_value} = $upgrade->value;
                }
                else {
                    Errf("No coinbase for transaction %s", lc unpack("H*", substr($attr->{hash}, 0, 4)));
                }
            }
            else {
                $attr->{coins_created} = sum0(map { $_->value } @outputs) + $attr->{fee};
            }
            $attr->{in} = [];
        }
        else {
            my @in_txo = QBitcoin::TXO->load_stored_inputs($attr->{id}, $attr->{hash});
            my @inputs;
            foreach my $txo (@in_txo) {
                push @inputs, {
                    txo     => $txo,
                    siglist => $txo->siglist,
                };
            }
            $attr->{in} = \@inputs;
        }
        if ($attr->{tx_type} == TX_TYPE_SLASHING) {
            my ($s) = QBitcoin::Slashing::Stored->find(tx_id => $attr->{id});
            if (!$s) {
                Errf("No evidence for slashing transaction %s", unpack("H*", $attr->{hash}));
                die "No evidence for slashing transaction " . unpack("H*", $attr->{hash}) . "\n";
            }
            $attr->{slashing} = QBitcoin::Slashing->from_row($s);
        }
        if (is_tokens_type($attr->{tx_type})) {
            my $token_hash;
            if ($attr->{token_id} ) {
                my ($token_tx) = QBitcoin::Transaction->fetch(id => $attr->{token_id});
                if (!$token_tx) {
                    Errf("No token transaction id %u for transaction %s", $attr->{token_id}, unpack("H*", $attr->{hash}));
                    die "No token transaction id $attr->{token_id} for transaction " . unpack("H*", $attr->{hash}) . "\n";
                }
                $token_hash = $token_tx->{hash};
                $attr->{token_hash} = $token_tx->{hash};
            }
            else {
                $token_hash = $attr->{hash};
            }
            foreach my $out (@{$attr->{out}}) {
                $out->token_hash = $token_hash;
            }
        }
    }
    return $attr;
}

sub new {
    my $class = shift;
    my $attr = @_ == 1 ? $_[0] : { @_ };
    # tx inputs are not sorted in the database, so sort them here for get deterministic transaction hash
    $attr->{in} = [ sort { _cmp_inputs($a, $b) } @{$attr->{in}} ];
    my $self = bless $attr, $class;
    return $self;
}

sub on_load {
    my $self = shift;

    my $hash = $self->hash;
    if ($TRANSACTION{$hash}) {
        $self = $TRANSACTION{$hash};
    }
    else {
        # Verify the integrity of the data loaded from the database. Compute the hash into a
        # local variable instead of via calculate_hash(): the latter would overwrite
        # $self->hash and $self->size, which are exactly the stored values we are validating
        # against (and which serve as identity keys elsewhere, see the note in validate_hash).
        my $tx_raw_data = $self->serialize;
        my $calc_hash = tx_data_hash($tx_raw_data);
        if ($calc_hash ne $hash) {
            Errf("Incorrect hash for loaded transaction %s != %s", $self->hash_str($calc_hash), $self->hash_str($hash));
            Errf("Serialized transaction in hex: %s", unpack("H*", $tx_raw_data));
            die "Incorrect hash for loaded transaction " . $self->hash_str($calc_hash) . " != " . $self->hash_str($hash) . "\n";
        }
        if (($self->size // -1) != length($tx_raw_data)) {
            Errf("Incorrect size for loaded transaction %s: %s != %u",
                $self->hash_str, $self->size // "undef", length($tx_raw_data));
            die "Incorrect size for loaded transaction " . $self->hash_str . ": " . ($self->size // "undef") . " != " . length($tx_raw_data) . "\n";
        }
        # TODO: set $self->legacy_signature for token transactions confirmed before SIGN_TOKEN_HASH_START
    }

    return $self;
}

sub confirm {
    my $self = shift;
    my ($block, $pos) = @_;

    $self->block_height = $block->height;
    $self->block_pos = $pos;
    $self->block_time = $block->time;
    if (my $coinbase = $self->up) {
        $coinbase->tx_out = $self->hash;
        $coinbase->upgrade_level = $self->upgrade_level;
        $coinbase->value = $self->up_value;
        QBitcoin::Coins->add_coinbase($self->up_value);
    }
    elsif ($self->is_stake) {
        # block reward is the negated fee of the stake transaction; the static part of it
        # is freshly emitted coins (the dynamic part recirculates the reward fund)
        if (-$self->fee) {
            QBitcoin::Coins->add_static(QBitcoin::Block->static_reward($block->prev_block, $block->time));
        }
    }
    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        $txo->tx_out = $self->hash;
        $txo->siglist = $in->{siglist};
        $txo->del_my_utxo if $txo->is_my; # for stake transaction
    }
    foreach my $txo (@{$self->out}) {
        next unless $txo->unspent;
        # An output marked as a delegation registration makes its address ours
        # (see Delegation::register_output), so register before the is_my check
        QBitcoin::Delegation->register_output($txo);
        $txo->add_my_utxo if $txo->is_my;
    }
    # min proper block_height and time should be recalculated for depended transactions
    if (exists $TX_SEQ_DEPENDS{$self->hash}) {
        foreach my $tx (values %{$TX_SEQ_DEPENDS{$self->hash}}) {
            delete $tx->{min_tx_rel_time};
            delete $tx->{min_tx_rel_block_height};
        }
    }
    _mempool_remove($self);
}

sub unconfirm {
    my $self = shift;
    my ($block) = @_;
    Debugf("unconfirm transaction %s (confirmed in block height %u)", $self->hash_str, $self->block_height);
    $self->is_cached or die "unconfirm not cached transaction " . $self->hash_str;
    $self->block_height = undef;
    $self->block_time = undef;
    $self->block_pos = undef;
    foreach my $in (@{$self->in}) {
        my $txo = $in->{txo};
        $txo->tx_out = undef;
        $txo->siglist = undef;
        # TXO will be returned to list of my utxo later, on drop the branch and free the block
    }
    foreach my $txo (@{$self->out}) {
        $txo->del_my_utxo() if $txo->is_my;
    }
    if ($self->id) {
        # Transaction will be deleted by "foreign key (block_height) references block (height) on delete cascade" on replace block
        # $self->delete;
        $self->id = undef;
    }
    if (my $coinbase = $self->up) {
        $coinbase->tx_out = undef;
        QBitcoin::Coins->del_coinbase($self->up_value);
    }
    elsif ($self->is_stake && $block) {
        if (-$self->fee) {
            QBitcoin::Coins->del_static(QBitcoin::Block->static_reward($block->prev_block, $block->time));
        }
    }
    # dependent transactions with seq limits should not be confirmed
    if (exists $TX_SEQ_DEPENDS{$self->hash}) {
        foreach my $tx (values %{$TX_SEQ_DEPENDS{$self->hash}}) {
            $tx->{min_tx_rel_time} = undef if exists $tx->{min_tx_rel_time};
            $tx->{min_tx_rel_block_height} = undef if exists $tx->{min_tx_rel_block_height};
        }
    }
    _mempool_insert($self);
}

sub is_cached {
    my $self = shift;

    return exists($TRANSACTION{$self->hash}) && refaddr($TRANSACTION{$self->hash}) == refaddr($self);
}

sub txo_height {
    my $class = shift;
    my ($txo) = @_;
    my $block_time;
    my $block_height;
    if (my $tx_in = $class->get($txo->tx_in)) {
        # block_time may be differ from the time of the best block with block_height if we're checking alternative branch
        $block_time = $tx_in->block_time;
        if (!defined($block_height = $tx_in->block_height)) {
            return undef;
        }
    }
    elsif (my ($tx_hashref) = $class->fetch(hash => $txo->tx_in)) {
        $block_height = $tx_hashref->{block_height};
    }
    else {
        # tx generated this txo should be loaded during tx validation
        Errf("No input transaction %s for txo", $txo->tx_in_str);
        return undef;
    }
    return wantarray ? ($block_height, $block_time) : $block_height;
}

sub txo_time {
    my $class = shift;
    my ($txo) = @_;

    my ($block_height, $block_time) = $class->txo_height($txo);
    if (!$block_time) {
        defined($block_height) or return undef;
        # The transaction was loaded from the database, so we can get block time from the blockchain
        my $block = QBitcoin::Block->best_block($block_height) // QBitcoin::Block->find(height => $block_height)
            or die "Can't find block height $block_height\n";
        $block_time = $block->time;
    }
    return $block_time;
}

sub stake_weight {
    my $self = shift;
    my ($block) = @_;
    my $weight = 0;
    if ($self->is_stake) {
        my $class = ref $self;
        foreach my $in (map { $_->{txo} } @{$self->in}) {
            my $in_block_time = $class->txo_time($in);
            if (!defined($in_block_time)) {
                Warningf("Can't get stake_weight for %s with unconfirmed input %s:%u",
                    $self->hash_str, $in->tx_in_str, $in->num);
                return undef;
            }
            my $value = $in->value; # prevent convertion to float
            $weight += $value * ((timeslot($block->time) - timeslot($in_block_time)) / BLOCK_INTERVAL);
        }
        # Prevent int64 overflow, too large weight will not give more advantage, so just set it to maximum value
        $weight = MAX_INT64 if $weight > MAX_INT64;
    }
    return int($weight / 0x10000); # prevent int64 overflow for total blockchain weight
}

# Weight a slashing transaction contributes to its block: the slashed stake UTXOs are
# aged exactly like stake inputs (value * slot-age), so a slashing tx carries enough
# weight to outweigh the equivocating stake it replaces. Returns undef if an input is
# not yet confirmed (block self_weight is then recomputed later).
sub slashing_weight {
    my $self = shift;
    my ($block_time) = @_;
    my $weight = 0;
    my $class = ref $self;
    foreach my $in (map { $_->{txo} } @{$self->in}) {
        my $in_block_time = $class->txo_time($in);
        if (!defined($in_block_time)) {
            Warningf("Can't get slashing_weight for %s with unconfirmed input %s:%u",
                $self->hash_str, $in->tx_in_str, $in->num);
            return undef;
        }
        $weight += $in->value * ((timeslot($block_time) - timeslot($in_block_time)) / BLOCK_INTERVAL);
    }
    $weight = MAX_INT64 if $weight > MAX_INT64;
    return int($weight / 0x10000); # prevent int64 overflow for total blockchain weight
}

sub coinbase_weight {
    my $self = shift;
    my ($block_time) = @_;
    my $weight = 0;
    if (my $coinbase = $self->up) {
        # Early confirmation should have more weight than later
        my $confirm_time = $coinbase->btc_confirm_time // return 0;
        my $base_time = timeslot($confirm_time);
        my $virtual_time = timeslot($confirm_time - COINBASE_WEIGHT_TIME); # MB negative, it's ok
        $weight = $self->up_value * ($base_time - $virtual_time) / BLOCK_INTERVAL;
        $weight *= ($base_time - $virtual_time) / (timeslot($block_time) - $virtual_time);
        $weight = MAX_INT64 if $weight > MAX_INT64;
    }
    return int($weight / 0x10000); # prevent int64 overflow for total blockchain weight
}

sub up_value {
    my $self = shift;
    return $self->{up_value} //= $self->up->get_value($self->upgrade_level);
}

sub coinbase_value {
    my ($value) = @_;
    state $permil = 1000 - int(UPGRADE_FEE * 1000);
    use integer;
    return $value * $permil / 1000;
}

# Create a transaction with already exising coinbase output
sub new_coinbase {
    my $class = shift;
    my ($coinbase, $upgrade_level) = @_;

    my $value = $coinbase->get_value($upgrade_level);
    my $txo = QBitcoin::TXO->new_txo({
        value      => coinbase_value($value),
        scripthash => $coinbase->scripthash,
    });
    my $self = $class->new(
        in            => [],
        out           => [ $txo ],
        up            => $coinbase,
        tx_type       => TX_TYPE_COINBASE,
        fee           => $value - $txo->value,
        received_time => time(),
        upgrade_level => $upgrade_level,
    );
    $self->calculate_hash;
    if (my $cached = $class->get($self->hash)) {
        Debugf("Coinbase transaction %s for ecr-pow %s:%u already in %s",
            $self->hash_str, $class->hash_str(scalar reverse $coinbase->btc_tx_hash), $coinbase->btc_out_num,
            $cached->block_height ? "blockchain" : "mempool");
        $self = $cached;
    }
    else {
        QBitcoin::TXO->save_all($self->hash, $self->out);
        $self->save(); # Add coinbase tx to mempool
        Infof("Generated new coinbase transaction %s for ecr-pow output %s:%u value %lu fee %lu",
            $self->hash_str, $class->hash_str(scalar reverse $coinbase->btc_tx_hash), $coinbase->btc_out_num,
            $txo->value, $self->fee);
        $self->announce();
    }
    return $self;
}

# $self->{min_tx_time}, $self->{min_tx_block_height}: minimal time and block_height for transaction set by checklocktimeverify opcode
# Set to -1 if unlimited (default), undef if unknown (loaded from database, need to check)
# $self->{min_tx_rel_time}, $self->{min_tx_rel_block_height}: minimal time and block_height for transaction
# These set by both checklocktimeverify and checksequenceverify opcode to minimum block height and time of all inputs
# Methods min_tx_time and min_tx_block_height cache calculated values to $self->{min_tx_rel_time} and $self->{min_tx_rel_block_height} keys
# Set these values to undef means that dependent transaction is not confirmed, so the transaction should not be confirmed too
# Delete these values means these values are unknown and should be recalculated in input scripts

# For standard transaction this can be set by check_input_script() if it execute "checklocktimeverify" opcode
sub set_min_tx_time {
    my $self = shift;
    my ($val) = @_;

    if (defined($self->{min_tx_time}) && $self->{min_tx_time} < $val) {
        $self->{min_tx_time} = $val;
    }
}

sub min_tx_time {
    my $self = shift;

    if ($self->up) {
        return $self->up->min_tx_time;
    }
    if (exists $self->{min_tx_rel_time}) {
        return $self->{min_tx_rel_time};
    }
    if (!exists $self->{min_tx_time}) {
        # min_tx_time may be unknown if the transaction was loaded from database
        # and then unconfirmed (moved to mempool)
        $self->check_input_script;
    }
    my $min_tx_time = $self->{min_tx_time};
    foreach my $in (@{$self->in}) {
        my $min_rel_time = $in->{min_rel_time}
            or next;
        my $txo = $in->{txo};
        # reset $self->{min_tx_rel_time} if previous tx confirmed or unconfirmed
        $TX_SEQ_DEPENDS{$txo->tx_in}->{$self->hash} = $self if $self->is_cached;
        my $txo_time = QBitcoin::Transaction->txo_time($txo);
        if (defined($txo_time)) {
            $min_tx_time = $min_rel_time + $txo_time if defined($min_tx_time) && $min_tx_time < $min_rel_time + $txo_time;
        }
        else {
            $min_tx_time = undef;
        }
    }
    return $self->{min_tx_rel_time} = $min_tx_time;
}

sub set_min_tx_block_height {
    my $self = shift;
    my ($val) = @_;

    if (defined($self->{min_tx_block_height}) && $self->{min_tx_block_height} < $val) {
        $self->{min_tx_block_height} = $val;
    }
}

sub min_tx_block_height {
    my $self = shift;

    if ($self->up) {
        return -1;
    }
    if (exists $self->{min_tx_rel_block_height}) {
        return $self->{min_tx_rel_block_height};
    }
    if (!exists $self->{min_tx_block_height}) {
        # min_tx_block_height may be unknown if the transaction was loaded from database
        # and then unconfirmed (moved to mempool)
        $self->check_input_script;
    }
    my $min_tx_height = $self->{min_tx_block_height};
    foreach my $in (@{$self->in}) {
        my $min_rel_height = $in->{min_rel_block_height}
            or next;
        my $txo = $in->{txo};
        $TX_SEQ_DEPENDS{$txo->tx_in}->{$self->hash} = $self; # reset $self->{min_tx_rel_block_height} if previous tx confirmed or unconfirmed
        my $txo_height = QBitcoin::Transaction->txo_height($txo);
        if (defined($txo_height)) {
            $min_tx_height = $min_rel_height + $txo_height if defined($min_tx_height) && $min_tx_height < $min_rel_height + $txo_height;
        }
        else {
            $min_tx_height = undef;
        }
    }
    return $self->{min_tx_rel_block_height} = $min_tx_height;
}

sub drop_all_pending {
    my $class = shift;
    my ($connection) = @_;
    # without $connection: drop all pending transactions
    foreach my $tx_hash (keys %PENDING_TX_INPUT) {
        my $tx = $PENDING_TX_INPUT{$tx_hash}
            or next;
        if (!$connection || $tx->received_from_peer && $tx->received_from->peer->id eq $connection->peer->id) {
            $tx->drop();
        }
    }
}

sub compare_tx {
    # coinbase first
    my ($a, $b) = @_;
    return
        $b->fee * $a->size <=> $a->fee * $b->size ||
        ($a->received_time // 0) <=> ($b->received_time // 0) ||
        $a->hash cmp $b->hash;
}

use constant DESC_PACKAGE_TX => 64; # bound for the descendant walk, as MAX_PACKAGE_TX in QBitcoin::Mempool

# Cumulative fee and size of the transaction with its unconfirmed descendants;
# the walk is bounded, a partial aggregate is enough for eviction ordering
sub _desc_aggregate {
    my ($tx) = @_;
    my ($fee, $size, $count) = (0, 0, 0);
    my %seen = ($tx->hash => 1);
    my @stack = ($tx);
    while (defined(my $t = pop @stack)) {
        $fee  += $t->fee;
        $size += $t->size;
        last if ++$count > DESC_PACKAGE_TX;
        foreach my $out (@{$t->out}) {
            foreach my $sp ($out->spent_list) {
                next if defined $sp->block_height;
                next if $seen{$sp->hash}++;
                push @stack, $sp;
            }
        }
    }
    return ($fee, $size);
}

# worst first: lowest feerate, then latest received
sub _cmp_evict {
    my ($sa, $ta, $sb, $tb) = @_;
    return
        $sa->[0] * $sb->[1] <=> $sb->[0] * $sa->[1] ||
        ($tb->received_time // 0) <=> ($ta->received_time // 0) ||
        $ta->hash cmp $tb->hash;
}

sub want_tx {
    my ($tx) = @_;

    # A slashing transaction which can not be included now (its stake is too light to win
    # a block) is of no use, and it may be megabytes of somebody's data. It is not invalid:
    # a block of another branch may contain it, then it is requested for that block.
    if ($tx->is_slashing && !skip_scripts()) {
        return QBitcoin::Block->awaits_tx($tx->hash) || QBitcoin::Slashing->includable($tx);
    }

    # Coinbase, burn, and stake transactions are never limited
    return 1 unless $tx->is_mempool_limited;

    # Reject zero-fee tx if limit reached
    if ($tx->fee == 0 && $MEMPOOL_ZERO_FEE_COUNT >= MAX_MEMPOOL_ZERO_FEE_TX) {
        return 0;
    }

    # Reject if mempool over size limit and this tx is not better than worst evictable.
    # Admission compares plain feerates (an incoming tx has no descendants yet, and the
    # worst tx is tracked cheaply); eviction ranks by descendant score, see evict_mempool
    if ($MEMPOOL_SIZE + $tx->size > MAX_MEMPOOL_SIZE) {
        return 0 if $tx->fee == 0;
        my $worst = mempool_worst_tx();
        if (!$worst) {
            Errf("Mempool over size limit but no evictable transaction found, rejecting transaction %s fee %li size %u",
                $tx->hash_str, $tx->fee, $tx->size);
            return 0;
        }
        # Accept only if strictly better than worst
        return compare_tx($tx, $worst) < 0 ? 1 : 0;
    }

    return 1;
}

sub evict_mempool {
    my @mempool =
        grep { !defined($_->block_height)
               && $_->is_mempool_limited
               && !$_->in_blocks
               && !$_->drop_immune
               && !($_->received_from_peer && $_->received_from->syncing)
        } values %TRANSACTION;
    # Order by descendant score: the rate of the transaction alone or with all its
    # unconfirmed descendants, whichever is better. A cheap parent paid for by its
    # descendants (CPFP) is evicted after single transactions with a lower cumulative
    # rate; drop() cascades to the descendants, so the whole chain goes together.
    my %score;
    foreach my $tx (@mempool) {
        my ($desc_fee, $desc_size) = _desc_aggregate($tx);
        $score{$tx->hash} = $tx->fee * $desc_size >= $desc_fee * $tx->size
            ? [ $tx->fee, $tx->size ]
            : [ $desc_fee, $desc_size ];
    }
    foreach my $tx (sort { _cmp_evict($score{$a->hash}, $a, $score{$b->hash}, $b) } @mempool) {
        last if $MEMPOOL_SIZE <= MAX_MEMPOOL_SIZE && $MEMPOOL_ZERO_FEE_COUNT <= MAX_MEMPOOL_ZERO_FEE_TX;
        next unless $MEMPOOL_SIZE > MAX_MEMPOOL_SIZE || ($MEMPOOL_ZERO_FEE_COUNT > MAX_MEMPOOL_ZERO_FEE_TX && $tx->fee == 0);
        next unless $TRANSACTION{$tx->hash}; # already dropped with an evicted ancestor
        Infof("Evict tx %s fee %li size %u from mempool", $tx->hash_str, $tx->fee, $tx->size);
        $tx->drop();
    }
}

1;
