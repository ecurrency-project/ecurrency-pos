package QBitcoin::Coinbase;
use warnings;
use strict;
use feature 'state';

use Scalar::Util qw(weaken refaddr);
use QBitcoin::Accessors qw(new mk_accessors);
use QBitcoin::Log;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::ORM qw(:types dbh find fetch delete_by for_log DEBUG_ORM);
use QBitcoin::Crypto qw(hash160 hash256);
use QBitcoin::Address qw(script_by_pubkey);
use QBitcoin::ProtocolState qw(btc_synced skip_scripts);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::RedeemScript;
use QBitcoin::ValueUpgraded qw(upgrade_value);
use Bitcoin::Serialized;
use Bitcoin::Transaction;
use Bitcoin::Block;

use constant TABLE => 'coinbase';

use constant FIELDS => {
    btc_block_height => NUMERIC,
    btc_tx_num       => NUMERIC,
    btc_out_num      => NUMERIC,
    btc_tx_hash      => BINARY,
    btc_tx_data      => BINARY,
    merkle_path      => BINARY,
    value            => NUMERIC,
    scripthash       => NUMERIC,
    tx_out           => NUMERIC,
    upgrade_level    => NUMERIC,
};

mk_accessors(keys %{&FIELDS});

my %COINBASE; # just short-live cache for recently produced entries

sub ensure_btc_block {
    my $self = shift;
    # When upgrade finished, btc_block table may be empty.
    # Ensure a stub btc_block row exists for the FK constraint.
    return unless UPGRADE_FINISHED;
    return if Bitcoin::Block->fetch(height => $self->btc_block_height);
    Bitcoin::Block->create({
        height      => $self->btc_block_height,
        hash        => $self->btc_block_hash,
        time        => 0,
        bits        => 0,
        nonce       => 0,
        version     => 0,
        chainwork   => 0,
        scanned     => 1,
        prev_hash   => undef,
        merkle_root => ZERO_HASH,
    });
}

sub store {
    my $self = shift;
    my $class = ref $self;
    # fetch is more low-level than find and does not create object
    my ($coinbase) = $class->fetch(
        btc_block_height => $self->btc_block_height,
        btc_tx_num       => $self->btc_tx_num,
        btc_out_num      => $self->btc_out_num,
    );
    if ($coinbase) {
        $self->{tx_out} //= $coinbase->{tx_out};
        return;
    }
    $self->ensure_btc_block();
    my $scripthash = QBitcoin::RedeemScript->store($self->scripthash);
    my $sql = "INSERT INTO `" . TABLE . "` (btc_block_height, btc_tx_num, btc_out_num, btc_tx_hash, btc_tx_data, merkle_path, value, scripthash, tx_out, upgrade_level) VALUES (?,?,?,UNHEX(?),UNHEX(?),UNHEX(?),?,?,NULL,?)";
    DEBUG_ORM && Debugf("dbi [%s] values [%u,%u,%u,%s,%s,%s,%lu,%u,%u]", $sql, $self->btc_block_height, $self->btc_tx_num, $self->btc_out_num, for_log($self->btc_tx_hash), for_log($self->btc_tx_data), for_log($self->merkle_path), $self->value, $scripthash->id, $self->upgrade_level);
    my $res = dbh->do($sql, undef, $self->btc_block_height, $self->btc_tx_num, $self->btc_out_num, unpack("H*", $self->btc_tx_hash), unpack("H*", $self->btc_tx_data), unpack("H*", $self->merkle_path), $self->value, $scripthash->id, $self->upgrade_level);
    $res == 1
        or die "Can't store coinbase " . $self->btc_tx_num . ":" . $self->btc_out_num . ": " . (dbh->errstr // "no error") . "\n";
}

sub get_value {
    my $self = shift;
    my ($upgrade_level) = @_;
    return upgrade_value($self->value_btc, $upgrade_level);
}

sub create {
    my $class = shift;
    my $args = @_ == 1 ? $_[0] : { @_ };
    my $attr = @_ == 1 ? { %$args } : $args;
    $attr->{value} = upgrade_value($args->{value_btc}, $attr->{upgrade_level} //= 0);
    my $coinbase = $class->new($attr);
    $coinbase->store;
    return $coinbase;
}

sub store_published {
    my $self = shift;
    my ($tx) = @_;

    my $sql = "UPDATE `" . TABLE . "` SET tx_out = ?, upgrade_level = ?, value = ? WHERE btc_tx_hash = UNHEX(?) AND btc_out_num = ? AND tx_out IS NULL";
    DEBUG_ORM && Debugf("dbi [%s] values [%u,%u,%lu,%s,%u]", $sql, $tx->id, $self->upgrade_level, $self->value, for_log($self->btc_tx_hash), $self->btc_out_num);
    my $res = dbh->do($sql, undef, $tx->id, $self->upgrade_level, $self->value, unpack("H*", $self->btc_tx_hash), $self->btc_out_num);
    $res == 1
        or die "Can't store coinbase " . for_log($self->btc_tx_hash) . ":" . $self->btc_out_num . " as processed: " . (dbh->errstr // "no error") . "\n";
}

sub value_btc {
    my $self = shift; # object or hashref
    return $self->{value_btc} if defined $self->{value_btc};
    my $btc_tx_data_obj = Bitcoin::Serialized->new($self->{btc_tx_data});
    my $btc_transaction = Bitcoin::Transaction->deserialize($btc_tx_data_obj);
    my $out = $btc_transaction->out->[$self->{btc_out_num}];
    $self->{value_btc} = $out->{value} if ref($self) eq __PACKAGE__;
    return $out->{value};
}

sub get_new {
    my $class = shift;
    my ($time) = @_;

    # We often generate new block for the same timeslot. In this case we do not need find for new coinbase w/o generated transaction
    state $prev_time = -1;
    return () if $prev_time >= $time;
    $prev_time = $time;

    my ($matched_block) = Bitcoin::Block->find(
        time    => { '<' => $time - COINBASE_CONFIRM_TIME },
        -sortby => 'height DESC',
        -limit  => 1,
    );
    return () unless $matched_block;
    my $max_height = $matched_block->height - COINBASE_CONFIRM_BLOCKS;
    # TODO: move this to QBitcoin::ORM
    my $sql = "SELECT btc_block_height, btc_tx_num, btc_out_num, btc_tx_hash, btc_tx_data, merkle_path, value, s.hash as scripthash";
    $sql .= " FROM `" . $class->TABLE . "` AS t JOIN `" . QBitcoin::RedeemScript->TABLE . "` AS s ON (t.scripthash = s.id)";
    $sql .= " WHERE tx_out IS NULL AND btc_block_height <= ?";
    my $sth = dbh->prepare($sql);
    DEBUG_ORM && Debugf("sql: [%s] values [%u]", $sql, $max_height);
    $sth->execute($max_height);
    my @coinbase;
    while (my $hash = $sth->fetchrow_hashref()) {
        my $key = $hash->{btc_tx_hash} . $hash->{btc_out_num};
        next if defined($COINBASE{$key}); # transaction for this coinbase already generated (but not stored yet)
        $hash->{value_btc} = value_btc($hash);
        my $coinbase = $class->new($hash);
        $COINBASE{$key} = $coinbase;
        weaken($COINBASE{$key});
        push @coinbase, $coinbase;
    }
    DEBUG_ORM && Debugf("sql: found %u coinbase entries", scalar(@coinbase));
    return @coinbase;
}

sub DESTROY {
    my $self = shift;
    # weaken() only undefine value but do not delete it, so do it from the object destructor
    my $key = $self->{btc_tx_hash} . $self->{btc_out_num};
    if (!defined($COINBASE{$key}) || refaddr($self) == refaddr($COINBASE{$key})) {
        delete $COINBASE{$key};
    }
}

# We do not need to build separate singleton cache for coinbase as we do for txo
# b/c coinbase cannot be dropped, only confirmed
# But tx_out and upgrade_level may vary, these are not attributes of the coinbase, but attributes of the transaction
# save them just as links from related transactions
sub load_stored_coinbase {
    my $class = shift;
    my ($tx_id, $tx_hash) = @_;
    # TODO: move this to QBitcoin::ORM
    my $sql = "SELECT btc_block_height, btc_tx_num, btc_out_num, btc_tx_hash, btc_tx_data, merkle_path, value, s.hash as scripthash, upgrade_level";
    $sql .= " FROM `" . $class->TABLE . "` AS t JOIN `" . QBitcoin::RedeemScript->TABLE . "` AS s ON (t.scripthash = s.id)";
    $sql .= " WHERE tx_out = ?";
    my $sth = dbh->prepare($sql);
    DEBUG_ORM && Debugf("sql: [%s] values [%u]", $sql, $tx_id);
    $sth->execute($tx_id);
    my $coinbase;
    if (my $hash = $sth->fetchrow_hashref()) {
        DEBUG_ORM && Debug("orm found coinbase");
        $hash->{tx_out} = $tx_hash;
        $coinbase = $class->new($hash);
    }
    return $coinbase;
}

sub validate {
    my $self = shift;
    my ($btc_block) = Bitcoin::Block->find(hash => $self->btc_block_hash);
    if (!$btc_block || !$btc_block->height) {
        # unset btc_synced() if last btc block older than COINBASE_CONFIRM_TIME
        # otherwise assume this is not correct coinbase.
        # A coinbase needs COINBASE_CONFIRM_TIME after its btc block, so this can happen
        # only if our btc blockchain lags far behind while btc_synced was still set;
        # rejecting (and resetting btc_synced) is a safe reaction here: an unknown btc block
        # is indistinguishable from a fake one, and silently ignoring invalid coinbases
        # would let them go unpunished
        ($btc_block) = Bitcoin::Block->find(-sortby => 'height DESC', -limit => 1);
        if (!$btc_block || $btc_block->time < time() - COINBASE_CONFIRM_TIME) {
            btc_synced(0);
            Warningf("ECR-PoW blockchain not synced, can't validate coinbase");
            return -1;
        }
        Warningf("Incorrect coinbase transaction based on unexistent ecr-pow block %s", unpack("H*", $self->btc_block_hash));
        return -1;
    }
    if ($btc_block->time < GENESIS_TIME) {
        Warningf("Incorrect coinbase transaction based on early ecr-pow block %s time %u", $btc_block->hash_hex, $btc_block->time);
        return -1;
    }
    if ($btc_block->height >= UPGRADE_MAX_BLOCKS) {
        Warningf("Incorrect coinbase transaction based on late ecr-pow block %s height %u", $btc_block->hash_hex, $btc_block->height);
        return -1;
    }
    # Check merkle path (but ignore mismatch for produced upgrades)
    if (!$btc_block->check_merkle_path($self->btc_tx_hash, $self->btc_tx_num, $self->merkle_path)) {
        Warningf("Merkle path check failed for ecr-pow upgrade transaction %s in block %s",
            unpack("H*", scalar reverse $self->btc_tx_hash), $btc_block->hash_hex);
        return -1;
    }
    $self->{btc_block_height} //= $btc_block->height;
    # The block is identified by its hash, and the height stated next to it must be the height of
    # this block: the confirmation time and the order of the upgrades are counted from the height,
    # and the stored record is found by it
    if ($self->{btc_block_height} != $btc_block->height) {
        Warningf("Incorrect block height %u in upgrade transaction %s, the block %s has height %u",
            $self->{btc_block_height}, unpack("H*", scalar reverse $self->btc_tx_hash), $btc_block->hash_hex, $btc_block->height);
        return -1;
    }

    return 0;
}

sub as_hashref {
    my $self = shift;
    my $value = $self->value; # it's lvalue; prevent convert to float by division
    return {
        btc_block_hash   => unpack("H*", $self->btc_block_hash),
        btc_block_height => $self->btc_block_height+0,
        btc_tx_num       => $self->btc_tx_num+0,
        btc_out_num      => $self->btc_out_num+0,
        btc_tx_data      => unpack("H*", $self->btc_tx_data),
        btc_tx_hash      => unpack("H*", scalar reverse $self->btc_tx_hash),
        merkle_path      => unpack("H*", $self->merkle_path),
        value            => $value / DENOMINATOR,
        scripthash       => unpack("H*", $self->scripthash),
        upgrade_level    => $self->upgrade_level+0,
    };
}

sub serialize {
    my $self = shift;
    # value and scripthash is matched transaction output and can be fetched from btc_tx_data and btc_out_num
    return
        (varint($self->btc_block_height) // return undef) .
        $self->btc_block_hash .
        (varint($self->btc_tx_num)  // return undef) .
        (varint($self->btc_out_num) // return undef) .
        (varstr($self->btc_tx_data) // return undef) .
        (varstr($self->merkle_path) // return undef);
}

sub compress_ecc_pubkey {
    my ($pubkey) = @_;
    return ("\x02" | (substr($pubkey, -1, 1) & "\x01")) . substr($pubkey, 1, 32);
}

sub get_scripthash {
    my $class = shift;
    my ($tx, $out_num) = @_;
    my $out = $tx->out->[$out_num];
    $out->{open_script} eq QBT_BURN_SCRIPT
        or return undef;
    if (@{$tx->out} > $out_num+1 && substr(my $out_script = $tx->out->[$out_num+1]->{open_script}, 0, 1) eq OP_RETURN) {
        my $len = unpack("C", substr($out_script, 1, 1));
        if (!$len || $len < 20 || $len > 75 || length($out_script) != $len + 2) {
            Warningf("Incorrect QBT upgrade script in tx %s, ignore tx_data", $tx->hash_str);
        }
        else {
            Infof("Upgrade by QBT script in tx %s", $tx->hash_str);
            return substr($out_script, 2);
        }
    }
    # OK, make scripthash by first input of this transaction
    my $in = $tx->in->[0]
        or return undef;
    # Witness (P2WPKH) input address is not proofable by SPV, so we cannot use it for coinbase upgrade
    my $input_script = $in->{script};
    if ($input_script eq "") {
        Warningf("Upgrade from empty script in tx %s", $tx->hash_str);
        return undef;
    }
    # Can we reliable get pubkey or scripthash by the bitcoin input script?
    # In particular, how can we distinguish "push <serialized-script>" for P2SH and "push <pubkeyhash>" for P2PKH without unlock-script?
    # Assume the <serialized-script> is longer than 33 bytes.
    # It's not fully reliable but if somebody tries to deceive this algorithm by creating unusually short script
    # then they will simple lost (burn) their money
    if ($input_script =~ /^([\x41-\x48])(??{ ".{" . ord($1) . "}" })\x21(.{33})\z/s) {
        # it's P2PKH: push 72-bytes signature, push 33-bytes pubkey (compressed)
        Infof("Upgrade from P2PKH script in tx %s", $tx->hash_str);
        return hash160(script_by_pubkey($2));
    }
    elsif ($input_script =~ /^([\x41-\x48])(??{ ".{" . ord($1) . "}" })\x41(.{65})\z/s) {
        # it's P2PKH: push 72-bytes signature, push 65-bytes pubkey (uncompressed): legacy but still possible
        # generate output to the address for compressed pubkey
        Infof("Upgrade from P2PKH script in tx %s", $tx->hash_str);
        return hash160(script_by_pubkey(compress_ecc_pubkey($2)));
    }
    elsif ($input_script =~ /^([\x41-\x48])(??{ ".{" . ord($1) . "}" })\z/s) {
        # it's P2PK, push only 72-bytes DER-encoded signature
        # Pubkey is in the locking script, but we cannot fetch it from the input script.
        # P2PK is deprecated and not allowed by bitcoind anymore
        Warningf("Upgrade from P2PK script in tx %s - unsupported", $tx->hash_str);
        return undef;
    }
    elsif (0) {
        # BTC and QBT scripts are not fully compatible
        # It should work correctly in most cases, but isn't it better deterministic "never" than "almost always"?
        # P2SH script may contains only pushes, and the last one contains the serialized script
        Infof("Upgrade from P2SH in tx %s", $tx->hash_str);
        my $last_push_data;
        while ($input_script ne "") {
            my $first_byte = unpack("C", substr($input_script, 0, 1));
            if ($first_byte > 0 && $first_byte < 0x4c) {
                $last_push_data = substr($input_script, 0, $first_byte+1, "");
                substr($last_push_data, 0, 1, "");
            }
            elsif ($first_byte == OP_PUSHDATA1) {
                my $bytes = unpack("C", substr($input_script, 1, 1));
                $last_push_data = substr($input_script, 0, $bytes+2, "");
                substr($last_push_data, 0, 2, "");
                length($last_push_data) == $bytes or return undef;
            }
            elsif ($first_byte == OP_PUSHDATA2) {
                my $bytes = unpack("v", substr($input_script, 1, 2));
                $last_push_data = substr($input_script, 0, $bytes+3, "");
                substr($last_push_data, 0, 3, "");
                length($last_push_data) == $bytes or return undef;
            }
            else {
                return undef;
            }
        }
        return hash160($last_push_data);
    }
    else {
        Warningf("Upgrade from unknown script in tx %s - unsupported", $tx->hash_str);
        return undef;
    }
    return undef;
}

sub deserialize {
    my $class = shift;
    my ($data, $upgrade_level) = @_;
    my $btc_block_height = $data->get_varint() // return undef;
    my $btc_block_hash   = $data->get(32)      // return undef;
    my $btc_tx_num  = $data->get_varint() // return undef;
    my $btc_out_num = $data->get_varint() // return undef;
    my $btc_tx_data = $data->get_string() // return undef;
    my $merkle_path = $data->get_string() // return undef;
    # Deserialize ecr-pow transaction for get upgrade data (value, scripthash)
    my $btc_tx_data_obj = Bitcoin::Serialized->new($btc_tx_data);
    my $transaction = Bitcoin::Transaction->deserialize($btc_tx_data_obj);
    if (!$transaction || $btc_tx_data_obj->length) {
        Warningf("Incorrect ecr-pow upgrade transaction data");
        return undef;
    }
    # The number must be below the count of the outputs. Perl takes an array index from 2^63 on
    # for a negative one, counted from the end: it would be one more number of the same btc output,
    # and so another upgrade of this output for the storage and for the mempool
    if ($btc_out_num >= @{$transaction->out}) {
        Warningf("Incorrect ecr-pow upgrade transaction data %s, no output %u", $transaction->hash_str, $btc_out_num);
        return undef;
    }
    my $out = $transaction->out->[$btc_out_num];
    my $scripthash = $class->get_scripthash($transaction, $btc_out_num);
    if (!$scripthash) {
        if (skip_scripts()) {
            # Below the last checkpoint the lock script may differ from the current one
            # (changed by a hardfork), and the chain there is settled by the checkpoint hash.
            # Transaction::deserialize replaces the zero scripthash with the one of the
            # transaction output; what is not confirmed when the checkpoint is reached is
            # dropped and received again with the full validation.
            Debugf("ECR-POW upgrade transaction %s output open_script does not match the current lock script, accepted below the checkpoint",
                $transaction->hash_str);
        }
        else {
            Warningf("Incorrect ecr-pow upgrade transaction %s output open_script", $transaction->hash_str);
            return undef unless $config->{fake_coinbase};
        }
        $scripthash = ZERO_HASH;
    }

    my $key = $transaction->hash . $btc_out_num;
    return $COINBASE{$key} if defined($COINBASE{$key});
    my $coinbase = $class->new({
        btc_block_height => $btc_block_height,
        btc_block_hash   => $btc_block_hash,
        btc_tx_num       => $btc_tx_num,
        btc_out_num      => $btc_out_num,
        btc_tx_data      => $btc_tx_data,
        btc_tx_hash      => $transaction->hash,
        merkle_path      => $merkle_path,
        upgrade_level    => $upgrade_level,
        value_btc        => $out->{value},
        value            => upgrade_value($out->{value}, $upgrade_level),
        scripthash       => $scripthash,
    });
    $COINBASE{$key} = $coinbase;
    weaken($COINBASE{$key});
    return $coinbase;
}

# for serialize loaded blocks
sub btc_block_hash {
    my $self = shift;
    if (!defined $self->{btc_block_hash}) {
        defined($self->{btc_block_height}) or die "ECR-PoW block unknown for coinbase\n";
        my ($btc_block) = Bitcoin::Block->find(height => $self->{btc_block_height});
        $self->{btc_block_hash} = $btc_block->hash if $btc_block;
    }
    return $self->{btc_block_hash};
}

sub btc_confirm_time {
    my $self = shift;
    if (!defined $self->{btc_confirm_time}) {
        my ($btc_block) = Bitcoin::Block->find(height => $self->btc_block_height + COINBASE_CONFIRM_BLOCKS);
        return undef unless $btc_block;
        $self->{btc_confirm_time} = $btc_block->time;
        #Debugf("btc_confirm_time for coinbase %s:%u set to %s",
        #    unpack("H*", scalar reverse substr($self->btc_tx_hash, -4)), $self->btc_out_num, $self->{btc_confirm_time});
    }
    return $self->{btc_confirm_time};
}

sub min_tx_time {
    my $self = shift;
    return COINBASE_CONFIRM_TIME + ($self->btc_confirm_time // return undef);
}

sub prev {
    my $self = shift;
    my $h = $self->btc_block_height;
    my $t = $self->btc_tx_num;
    my $o = $self->btc_out_num;
    my $sql = "SELECT btc_block_height, btc_tx_num, btc_out_num, btc_tx_hash, tx_out FROM `" . TABLE . "`"
        . " WHERE (btc_block_height < ? OR (btc_block_height = ? AND btc_tx_num < ?)"
        . " OR (btc_block_height = ? AND btc_tx_num = ? AND btc_out_num < ?))"
        . " ORDER BY btc_block_height DESC, btc_tx_num DESC, btc_out_num DESC LIMIT 1";
    my $sth = dbh->prepare($sql);
    $sth->execute($h, $h, $t, $h, $t, $o);
    my $prev = $sth->fetchrow_hashref()
        or return undef;
    # Confirmed but not stored yet?
    my $key = $prev->{btc_tx_hash} . $prev->{btc_out_num};
    if (defined($COINBASE{$key})) {
        $prev->{confirmed} = $COINBASE{$key}->tx_out ? 1 : 0;
    }
    else {
        $prev->{confirmed} = $prev->{tx_out} ? 1 : 0;
    }
    return $prev;
}

sub tx_out_str {
    my $self = shift;
    my $tx_out = $self->tx_out // return undef;
    return unpack("H*", substr($tx_out, 0, 4));
}

1;
