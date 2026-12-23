package QBitcoin::Utils;
use warnings;
use strict;
use feature 'state';

# Utility functions for QBitcoin REST and RPC interfaces

use Exporter qw(import);
our @EXPORT_OK = qw(
    TRUE
    FALSE
    get_address_txs
    get_address_utxo
    address_received
    address_balance
    addresses_received
    addresses_balance
    addresses_stats
    tokens_received
    tokens_balance
    all_tokens_balance
    addresses_tokens_balance
    get_tokens_txs
    get_tokens_info
    create_txo
    estimate_fee
    target_tx_size
    check_tx_tokens_balance
);

use Cpanel::JSON::XS;
use List::Util qw(sum0 min max);
use QBitcoin::Log;
use QBitcoin::Const;
use QBitcoin::ORM qw(dbh DEBUG_ORM);
use QBitcoin::Address qw(scripthash_by_address);
use QBitcoin::RedeemScript;
use QBitcoin::TXO;
use QBitcoin::Transaction;
use QBitcoin::Block;
use QBitcoin::Mempool;
use QBitcoin::MinFee qw(min_fee MIN_FEE FEE_LINEAR_SIZE);
use QBitcoin::ProtocolState qw(blockchain_synced mempool_synced);

use constant {
    FALSE => Cpanel::JSON::XS::false,
    TRUE  => Cpanel::JSON::XS::true,
};

use constant MAX_TXO_PER_ADDRESS => 10_000;
# An sql statement has a limit for the number of bound values (999 for old SQLite)
use constant SQL_IN_LIMIT        => 500;

my $SQL_IS_TOKEN_TRANSFER = "LENGTH(data) = 9 AND SUBSTR(data, 1, 1) = UNHEX('" . unpack("H2", TOKEN_TXO_TYPE_TRANSFER) . "')";
my $SQL_TOKENS_TX_TYPES = "(" . join(",", @{&TOKENS_TX_TYPES}) . ")";

# returns list of arrays [ txid, value, block_height ] for blockchain and [ txid, value, received_time ] for mempool
sub get_address_txs {
    my ($address, $last_seen, $chain_limit, $mempool_limit) = @_;
    my $scripthash = eval { scripthash_by_address($address) }
        or return ();
    $chain_limit //= MAX_TXO_PER_ADDRESS;
    $mempool_limit //= MAX_TXO_PER_ADDRESS;
    my @txs_chain;

    my ($skip_before, $skip_before_id);
    my $script = QBitcoin::RedeemScript->find(hash => $scripthash);
    if ($last_seen) {
        if ($skip_before = QBitcoin::Transaction->get($last_seen)) {
            $skip_before_id = $skip_before->id; # undef if not in DB
        }
        elsif (($skip_before) = QBitcoin::Transaction->fetch(hash => $last_seen)) {
            $skip_before_id = $skip_before->{id};
        }
    }

    my @txs_inmem;
    if (!$skip_before_id) {
        my $in_skip = $skip_before ? 1 : 0;
        for (my $height = QBitcoin::Block->blockchain_height // -1; $height > QBitcoin::Block->max_db_height; $height--) {
            my $block = QBitcoin::Block->best_block($height)
                or next;
            foreach my $tx (reverse @{$block->transactions}) {
                if ($in_skip) {
                    if ($tx->hash eq $last_seen) {
                        $in_skip = 0;
                    }
                    next;
                }
                my $tx_data;
                for (my $num = 0; $num < @{$tx->out}; $num++) {
                    my $out = $tx->out->[$num];
                    next if $out->scripthash ne $scripthash;
                    if ($tx_data) {
                        $tx_data->[1] += $out->value;
                    }
                    else {
                        $tx_data = [ $tx->hash, $out->value, $height, $tx->block_pos ];
                    }
                }
                foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
                    if ($tx_data) {
                        $tx_data->[1] -= $in->{txo}->value;
                    }
                    else {
                        $tx_data = [ $tx->hash, -$in->{txo}->value, $height, $tx->block_pos ];
                    }
                }
                push @txs_inmem, $tx_data if $tx_data;
            }
        }
    }

    if (@txs_inmem < $chain_limit && $script) {
        my @txs_in = dbh->selectall_array("SELECT hash, amount, block_height, block_pos FROM `" . QBitcoin::Transaction->TABLE . "` tx JOIN (SELECT tx_in, SUM(value) AS amount FROM `" . QBitcoin::TXO->TABLE . "` txo WHERE scripthash = ? AND (? IS NULL OR tx_in < ?) GROUP BY tx_in ORDER BY tx_in DESC LIMIT ?) AS t ON (tx_in = id)", undef, $script->id, $skip_before_id, $skip_before_id, $chain_limit - @txs_inmem);
        my @txs_out = dbh->selectall_array("SELECT hash, amount, block_height, block_pos FROM `" . QBitcoin::Transaction->TABLE . "` tx JOIN (SELECT tx_out, -SUM(value) AS amount FROM `" . QBitcoin::TXO->TABLE . "` txo WHERE scripthash = ? AND tx_out IS NOT NULL AND (? IS NULL OR tx_out < ?) GROUP BY tx_out ORDER BY tx_out DESC LIMIT ?) AS t ON (tx_out = id)", undef, $script->id, $skip_before_id, $skip_before_id, $chain_limit - @txs_inmem);
        my %txs_in = map { $_->[0] => $_ } @txs_in;
        foreach my $tx (@txs_out) {
            if (exists $txs_in{$tx->[0]}) {
                $txs_in{$tx->[0]}->[1] += $tx->[1];
            }
            else {
                push @txs_in, $tx;
            }
        }
        undef @txs_out;
        undef %txs_in;
        # $_->[1]+0: SUM() amounts are fetched as strings, numify for JSON encoding
        @txs_chain = map [ $_->[0], $_->[1]+0, $_->[2] ],
            sort { $b->[2] <=> $a->[2] || $b->[3] <=> $a->[3] }
                @txs_inmem, @txs_in;
    }
    else {
        @txs_chain = map [ $_->[0], $_->[1], $_->[2] ], @txs_inmem;
    }
    splice @txs_chain, $chain_limit if @txs_chain > $chain_limit;
    undef @txs_inmem;

    my @txs_mempool;
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        my $tx_data;
        for (my $num = 0; $num < @{$tx->out}; $num++) {
            my $out = $tx->out->[$num];
            next if $out->scripthash ne $scripthash;
            if ($tx_data) {
                $tx_data->[1] += $out->value;
            }
            else {
                $tx_data = [ $tx->hash, $out->value, $tx->received_time ];
            }
        }
        foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
            if ($tx_data) {
                $tx_data->[1] -= $in->{txo}->value;
            }
            else {
                $tx_data = [ $tx->hash, -$in->{txo}->value, $tx->received_time ];
            }
        }
        push @txs_mempool, $tx_data if $tx_data;
        last if @txs_mempool == $mempool_limit;
    }

    return (\@txs_chain, \@txs_mempool);
}

# The address functions below are calculated for a list of addresses at once: the scripts
# are searched and the outputs are summed in the database by one query for all of them,
# and the blocks and the mempool in memory are passed once.

# Returns { address => scripthash }, incorrect addresses are skipped
sub _scripthashes {
    my ($addresses) = @_;
    my %scripthash;
    foreach my $address (@$addresses) {
        my $scripthash = eval { scripthash_by_address($address) }
            or next;
        $scripthash{$address} = $scripthash;
    }
    return \%scripthash;
}

# Returns { script id in the database => scripthash } for the scripts which are stored
sub _stored_scripts {
    my @scripthashes = @_;
    my %stored;
    while (my @chunk = splice(@scripthashes, 0, SQL_IN_LIMIT)) {
        $stored{$_->{id}} = $_->{hash} foreach QBitcoin::RedeemScript->fetch(hash => \@chunk);
    }
    return \%stored;
}

# Run the query with ":scripts" replaced by the list of the script ids; this list must be
# the first of the bound values in the query
sub _select_by_scripts {
    my ($sql, $stored, @values) = @_;
    my @script_ids = keys %$stored;
    my @result;
    while (my @chunk = splice(@script_ids, 0, SQL_IN_LIMIT)) {
        push @result, dbh->selectall_array($sql =~ s/:scripts/join(",", ("?") x @chunk)/er, undef, @chunk, @values);
    }
    return @result;
}

sub _by_address {
    my ($scripthash, $value) = @_;
    return { map { $_ => $value->{$scripthash->{$_}} } keys %$scripthash };
}

# Add the inputs and the outputs of the transaction to the stats of their addresses,
# $stats is { scripthash => [ funded_sum, funded_cnt, spent_sum, spent_cnt, tx_cnt ] }
sub _count_tx {
    my ($stats, $tx) = @_;
    my %involved;
    foreach my $in (@{$tx->in}) {
        my $address_stats = $stats->{$in->{txo}->scripthash}
            or next;
        $address_stats->[2] += $in->{txo}->value;
        $address_stats->[3]++;
        $involved{$in->{txo}->scripthash} = $address_stats;
    }
    foreach my $out (@{$tx->out}) {
        my $address_stats = $stats->{$out->scripthash}
            or next;
        $address_stats->[0] += $out->value;
        $address_stats->[1]++;
        $involved{$out->scripthash} = $address_stats;
    }
    $_->[4]++ foreach values %involved;
}

# Returns { address => stats }, without incorrect addresses
sub addresses_stats {
    my ($addresses) = @_;
    # funded_sum, funded_cnt, spent_sum, spent_cnt, tx_cnt
    my $scripthash = _scripthashes($addresses);
    my $chain = { map { $_ => [ 0, 0, 0, 0, 0 ] } values %$scripthash };
    my %mempool = map { $_ => [ 0, 0, 0, 0, 0 ] } values %$scripthash;
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    my $stored = _stored_scripts(keys %$chain);
    my $sql = "SELECT scripthash, IFNULL(SUM(value), 0), COUNT(*), IFNULL(SUM(CASE WHEN tx_out IS NULL THEN 0 ELSE value END), 0), COUNT(tx_out), COUNT(DISTINCT tx_in)+COUNT(DISTINCT tx_out) FROM `" . QBitcoin::TXO->TABLE . "` WHERE scripthash IN (:scripts) GROUP BY scripthash";
    foreach my $result (_select_by_scripts($sql, $stored)) {
        my $script_id = shift @$result;
        # SUM() results come from the driver as strings (DECIMAL type); numify them
        # so JSON encoders render the stats as numbers
        $chain->{$stored->{$script_id}} = [ map { $_ + 0 } @$result ];
    }
    # Calculate transactions with both inputs and outputs to this address
    $sql = "SELECT t1.scripthash, COUNT(DISTINCT t1.tx_in) FROM `" . QBitcoin::TXO->TABLE . "` t1 JOIN `" . QBitcoin::TXO->TABLE . "` t2 ON (t1.tx_in = t2.tx_out AND t1.scripthash = t2.scripthash) WHERE t1.scripthash IN (:scripts) GROUP BY t1.scripthash";
    foreach my $result (_select_by_scripts($sql, $stored)) {
        $chain->{$stored->{$result->[0]}}->[4] -= $result->[1];
    }
    for (my $height = $max_db_height + 1; $height <= $blockchain_height; $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        _count_tx($chain, $_) foreach @{$block->transactions};
    }
    _count_tx(\%mempool, $_) foreach QBitcoin::Transaction->mempool_list();

    my %result;
    foreach my $address (keys %$scripthash) {
        foreach my $stats ([ chain_stats => $chain ], [ mempool_stats => \%mempool ]) {
            my ($funded_sum, $funded_cnt, $spent_sum, $spent_cnt, $tx_cnt) = @{$stats->[1]->{$scripthash->{$address}}};
            $result{$address}->{$stats->[0]} = {
                funded_txo_sum   => $funded_sum,
                funded_txo_count => $funded_cnt,
                spent_txo_sum    => $spent_sum,
                spent_txo_count  => $spent_cnt,
                tx_count         => $tx_cnt,
            };
        }
    }
    return \%result;
}

# Returns { address => value }, without incorrect addresses
sub addresses_received {
    my ($addresses, $minconf) = @_;
    $minconf //= 0;
    my $scripthash = _scripthashes($addresses);
    my $value = { map { $_ => 0 } values %$scripthash };
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    my $max_height = $blockchain_height - ($minconf ? $minconf - 1 : 0);
    my $stored = _stored_scripts(keys %$value);
    my @result;
    if ($max_height < $max_db_height) {
        my $sql = "SELECT scripthash, SUM(value) FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` tx_in ON (tx_in = tx_in.id) WHERE scripthash IN (:scripts) AND tx_in.block_height <= ? GROUP BY scripthash";
        @result = _select_by_scripts($sql, $stored, $max_height);
    }
    else {
        my $sql = "SELECT scripthash, SUM(value) FROM `" . QBitcoin::TXO->TABLE . "` WHERE scripthash IN (:scripts) GROUP BY scripthash";
        @result = _select_by_scripts($sql, $stored);
    }
    # SUM() is fetched as a string, numify for JSON encoding
    $value->{$stored->{$_->[0]}} = $_->[1] + 0 foreach @result;

    my @txs = map { @{$_->transactions} }
        grep { $_ } map { QBitcoin::Block->best_block($_) } $max_db_height + 1 .. $max_height;
    push @txs, QBitcoin::Transaction->mempool_list() if !$minconf;
    foreach my $tx (@txs) {
        foreach my $out (@{$tx->out}) {
            $value->{$out->scripthash} += $out->value if exists $value->{$out->scripthash};
        }
    }

    return _by_address($scripthash, $value);
}

sub address_received {
    my ($address, $minconf) = @_;
    return addresses_received([ $address ], $minconf)->{$address};
}

# Returns { address => value }, without incorrect addresses
sub addresses_balance {
    my ($addresses, $minconf) = @_;
    $minconf //= 0;
    my $scripthash = _scripthashes($addresses);
    my $value = { map { $_ => 0 } values %$scripthash };
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    my $max_height = $blockchain_height - ($minconf ? $minconf - 1 : 0);
    # Transactions which have not enough confirmations, their outputs are not counted
    # and so are not subtracted when they are spent
    my %fresh_tx;
    my $stored = _stored_scripts(keys %$value);
    my @result;
    if ($max_height < $max_db_height) {
        my ($last_tx) = QBitcoin::Transaction->fetch(block_height => { '<=', $max_height }, -sortby => 'id DESC', -limit => 1);
        my $last_id = $last_tx ? $last_tx->{id} : 0;
        my $sql = "SELECT scripthash, SUM(value) FROM `" . QBitcoin::TXO->TABLE . "` WHERE scripthash IN (:scripts) AND tx_out IS NULL AND tx_in <= ? GROUP BY scripthash";
        @result = _select_by_scripts($sql, $stored, $last_id);
        my $fresh_sql = "SELECT hash FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` ON (id = tx_in) WHERE scripthash IN (:scripts) AND tx_out IS NULL AND tx_in > ?";
        $fresh_tx{$_->[0]} = 1 foreach _select_by_scripts($fresh_sql, $stored, $last_id);
    }
    else {
        my $sql = "SELECT scripthash, SUM(value) FROM `" . QBitcoin::TXO->TABLE . "` WHERE scripthash IN (:scripts) AND tx_out IS NULL GROUP BY scripthash";
        @result = _select_by_scripts($sql, $stored);
    }
    # SUM() is fetched as a string, numify for JSON encoding
    $value->{$stored->{$_->[0]}} = $_->[1] + 0 foreach @result;

    my @spends;
    for (my $height = $max_db_height + 1; $height <= $blockchain_height; $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        foreach my $tx (@{$block->transactions}) {
            push @spends, map { [ $tx, $_->{txo} ] } grep { exists $value->{$_->{txo}->scripthash} } @{$tx->in};
            my @out = grep { exists $value->{$_->scripthash} } @{$tx->out}
                or next;
            if ($height <= $max_height) {
                $value->{$_->scripthash} += $_->value foreach @out;
            }
            else {
                $fresh_tx{$tx->hash} = 1;
            }
        }
    }
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        push @spends, map { [ $tx, $_->{txo} ] } grep { exists $value->{$_->{txo}->scripthash} } @{$tx->in};
        my @out = grep { exists $value->{$_->scripthash} } @{$tx->out}
            or next;
        if (!$minconf) {
            $value->{$_->scripthash} += $_->value foreach @out;
        }
        else {
            $fresh_tx{$tx->hash} = 1;
        }
    }
    foreach (@spends) {
        my ($tx, $txo) = @$_;
        next if exists $fresh_tx{$txo->tx_in};
        my $first_spent = $txo->tx_out;
        ($first_spent) = sort { $a cmp $b } map { $_->hash } $txo->spent_list unless $first_spent;
        next if $first_spent && $first_spent ne $tx->hash;
        $value->{$txo->scripthash} -= $txo->value;
    }

    return _by_address($scripthash, $value);
}

sub address_balance {
    my ($address, $minconf) = @_;
    return addresses_balance([ $address ], $minconf)->{$address};
}

sub _add_token_data {
    my ($utxo, $data) = @_;
    return if !defined($data);
    if (length($data) == 9 && substr($data, 0, 1) eq TOKEN_TXO_TYPE_TRANSFER) {
        $utxo->{token_amount} = unpack("Q<", substr($data, 1, 8));
    }
    # The token attributes may follow the permissions (a creation output); the permissions
    # are spent all the same (validate_tokens_tx)
    elsif (length($data) >= 2 && substr($data, 0, 1) eq TOKEN_TXO_TYPE_PERMISSIONS) {
        my $permissions = unpack("C", substr($data, 1, 1));
        my @perms;
        push (@perms, 'mint') if $permissions & TOKEN_PERMISSION_MINT;
        push (@perms, 'clawback') if $permissions & TOKEN_PERMISSION_CLAWBACK;
        $utxo->{token_permissions} = \@perms;
    }
}

sub get_address_utxo {
    my ($address, $limit) = @_;
    my $scripthash = eval { scripthash_by_address($address) }
        or return ();
    my %txo_chain;
    my $txo_cnt = 0;
    if (my $script = QBitcoin::RedeemScript->find(hash => $scripthash)) {
        my %token_hash;
        foreach my $txo (dbh->selectall_array("SELECT tx_in.hash, num, value, tx_in.block_height, tx_in.block_pos, tx_in.tx_type, tx_in.id, tx_in.token_id, data FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` tx_in ON (tx_in = tx_in.id) WHERE tx_out IS NULL AND scripthash = ? ORDER BY tx_in.block_height DESC, tx_in.block_pos DESC LIMIT ?", undef, $script->id, $limit // MAX_TXO_PER_ADDRESS)) {
            my $utxo = {
                value        => $txo->[2],
                block_height => $txo->[3],
                block_pos    => $txo->[4],
                tx_type      => TX_TYPES_NAMES->[$txo->[5]],
            };
            if (is_tokens_type($txo->[5])) {
                if ($txo->[7]) {
                    if (!exists $token_hash{$txo->[7]}) {
                        my ($token_tx) = QBitcoin::Transaction->fetch(id => $txo->[7]);
                        $token_hash{$txo->[7]} = $token_tx ? $token_tx->{hash} : undef;
                    }
                    $utxo->{token_id} = $token_hash{$txo->[7]};
                }
                else {
                    $utxo->{token_id} = $token_hash{$txo->[6]} = $txo->[0];
                }
                _add_token_data($utxo, $txo->[8]);
            }
            elsif (defined($txo->[8]) && length($txo->[8]) > 0) {
                $utxo->{data} = $txo->[8];
            }
            $txo_chain{$txo->[0]}->[$txo->[1]] = $utxo;
            $txo_cnt++;
        }
        if (!defined($limit) && $txo_cnt >= MAX_TXO_PER_ADDRESS) {
            Infof("Too many UTXO for address %s", $address);
        }
    }
    for (my $height = QBitcoin::Block->max_db_height + 1; $height <= (QBitcoin::Block->blockchain_height // -1); $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        foreach my $tx (@{$block->transactions}) {
            for (my $num = 0; $num < @{$tx->out}; $num++) {
                my $out = $tx->out->[$num];
                next if $out->scripthash ne $scripthash;
                next unless $out->unspent;
                my $utxo = {
                    value        => $out->value,
                    block_height => $height,
                    block_pos    => $tx->block_pos,
                    tx_type      => $tx->type_as_text,
                };
                $utxo->{data} = $out->data if defined $out->data;
                if ($tx->is_tokens) {
                    $utxo->{token_id} = $tx->token_hash || $tx->hash;
                    _add_token_data($utxo, $out->data);
                }
                $txo_chain{$tx->hash}->[$num] = $utxo;
            }
            foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
                my $txid = $in->{txo}->tx_in;
                if (exists $txo_chain{$txid}) {
                    $txo_chain{$txid}->[$in->{txo}->num] = undef;
                    delete $txo_chain{$txid} unless grep { defined } @{ $txo_chain{$txid} };
                }
            }
        }
    }
    my %txo_mempool;
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        for (my $num = 0; $num < @{$tx->out}; $num++) {
            my $out = $tx->out->[$num];
            next if $out->scripthash ne $scripthash;
            next unless $out->unspent;
            my $utxo = { value => $out->value, tx_type => $tx->type_as_text };
            $utxo->{data} = $out->data if defined $out->data;
            if ($tx->is_tokens) {
                $utxo->{token_id} = $tx->token_hash || $tx->hash;
                _add_token_data($utxo, $out->data);
            }
            $txo_mempool{$tx->hash}->[$num] = $utxo;
        }
        foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
            my $txid = $in->{txo}->tx_in;
            if ($txo_chain{$txid}) {
                $txo_chain{$txid}->[$in->{txo}->num] = undef;
                delete $txo_chain{$txid} unless grep { defined } @{ $txo_chain{$txid} };
            }
            elsif ($txo_mempool{$txid}) {
                $txo_mempool{$txid}->[$in->{txo}->num] = undef;
                delete $txo_mempool{$txid} unless grep { defined } @{ $txo_mempool{$txid} };
            }
        }
    }

    return wantarray ? (\%txo_chain, \%txo_mempool) : \%txo_chain;
}

sub _unpack_data_value {
    if (dbh->get_info(17) eq "SQLite") {
        state $created =
            dbh->sqlite_create_function('data2int64', 1, sub {
                 return defined $_[0] ? unpack("Q<", $_[0]) : undef;
            });
        return "data2int64(SUBSTR(data, 2, 8))";
    }
    elsif (dbh->get_info(17) eq "PostgreSQL") {
        return "GET_BYTE(data, 1)::BIGINT + (GET_BYTE(data, 2)::BIGINT << 8) + (GET_BYTE(data, 3)::BIGINT << 16) + (GET_BYTE(data, 4)::BIGINT << 24) + (GET_BYTE(data, 5)::BIGINT << 32) + (GET_BYTE(data, 6)::BIGINT << 40) + (GET_BYTE(data, 7)::BIGINT << 48) + (GET_BYTE(data, 8)::BIGINT << 56)";
    }
    else { # MySQL
        return "CAST(CONV(HEX(REVERSE(SUBSTR(data, 2, 8))), 16, 10) AS UNSIGNED)";
    }
}

sub tokens_received {
    my ($address, $token_hash, $minconf) = @_;
    my $scripthash = eval { scripthash_by_address($address) }
        or return undef;
    my $value = 0;
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    if ((my $script = QBitcoin::RedeemScript->find(hash => $scripthash)) && (my ($token_tx) = QBitcoin::Transaction->fetch(hash => $token_hash))) {
        my $result;
        state $unpack_value = _unpack_data_value();
        my $sql = "SELECT IFNULL(SUM($unpack_value), 0) AS value FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` tx_in ON (tx_in = tx_in.id) WHERE scripthash = ? AND tx_in.tx_type IN $SQL_TOKENS_TX_TYPES AND IFNULL(tx_in.token_id, tx_in.id) = ?+0 AND $SQL_IS_TOKEN_TRANSFER";
        if ($minconf && $blockchain_height - $minconf + 1 < $max_db_height) {
            $sql .= " AND tx_in.block_height <= ?";
            ($result) = dbh->selectall_array($sql, undef, $script->id, $token_tx->{id}, $blockchain_height - $minconf + 1);
        }
        else {
            ($result) = dbh->selectall_array($sql, undef, $script->id, $token_tx->{id});
        }
        $value = $result->[0] // 0;
        $value += 0;
    }
    if ($minconf && $blockchain_height - $minconf + 1 <= $max_db_height) {
        return $value;
    }

    for (my $height = $max_db_height + 1; $height <= $blockchain_height - $minconf + 1; $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        foreach my $tx (grep { $_->is_tokens && ($_->token_hash || $_->hash) eq $token_hash } @{$block->transactions}) {
            $value += sum0 map { unpack("Q<", substr($_->data, 1, 8)) }
                grep { $_->scripthash eq $scripthash && $_->is_token_transfer }
                    @{$tx->out};
        }
    }
    if (!$minconf) {
        foreach my $tx (grep { $_->is_tokens && ($_->token_hash || $_->hash) eq $token_hash } QBitcoin::Transaction->mempool_list()) {
            $value += sum0 map { unpack("Q<", substr($_->data, 1, 8)) }
                grep { $_->scripthash eq $scripthash && $_->is_token_transfer }
                    @{$tx->out};
        }
    }

    return $value;
}

sub tokens_balance {
    my ($address, $token_hash, $minconf) = @_;
    my $scripthash = eval { scripthash_by_address($address) }
        or return undef;
    my $value = 0;
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    my %fresh_inputs;
    my $token_id;
    if ((my $script = QBitcoin::RedeemScript->find(hash => $scripthash)) && (my ($token_tx) = QBitcoin::Transaction->fetch(hash => $token_hash))) {
        $token_id = $token_tx->{id};
        my $result;
        my $last_tx;
        state $unpack_value = _unpack_data_value();
        if ($minconf && $blockchain_height - $minconf + 1 < $max_db_height) {
            ($last_tx) = QBitcoin::Transaction->fetch(block_height => { '<=', $blockchain_height - $minconf + 1 }, -sortby => 'id DESC', -limit => 1);
        }
        my $sql = "SELECT SUM($unpack_value) FROM `" . QBitcoin::TXO->TABLE . "` AS txo JOIN `" . QBitcoin::Transaction->TABLE . "` AS tx_in ON (tx_in.id = txo.tx_in) WHERE tx_out IS NULL AND scripthash = ? AND tx_in.tx_type IN $SQL_TOKENS_TX_TYPES AND IFNULL(tx_in.token_id, tx_in.id) = ?+0 AND $SQL_IS_TOKEN_TRANSFER";
        if (defined $last_tx) {
            $sql .= " AND tx_in <= ?";
            ($result) = dbh->selectall_array($sql, undef, $script->id, $token_id, $last_tx->{id});
            # Store inputs that have not enough confirmations to exclude them later
            my $fresh_inputs_sql = "SELECT hash FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` ON (id = tx_in) WHERE scripthash = ? AND tx_out IS NULL AND tx_in > ?";
            %fresh_inputs = map { $_->[0] => 1 } dbh->selectall_array($fresh_inputs_sql, undef, $script->id, $last_tx->{id});
        }
        else {
            ($result) = dbh->selectall_array($sql, undef, $script->id, $token_id);
        }
        DEBUG_ORM && Debugf("sql: [%s], values: [%s]", $sql, join(',', $script->id, $token_id, $last_tx ? $last_tx->{id} : ()));
        DEBUG_ORM && Debugf("result: [%u]", $result->[0] // 0);
        $value = $result->[0] // 0;
        $value += 0;
    }

    for (my $height = $max_db_height + 1; $height <= $blockchain_height; $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        foreach my $tx (@{$block->transactions}) {
            foreach my $in (grep { $_->{txo}->scripthash eq $scripthash && $_->{txo}->is_token_transfer } @{$tx->in}) {
                next if exists $fresh_inputs{$in->{txo}->tx_in};
                my $first_spent = $in->{txo}->tx_out;
                ($first_spent) = sort { $a cmp $b } map { $_->hash } $in->{txo}->spent_list unless $first_spent;
                next if $first_spent && $first_spent ne $tx->hash;
                # Decrease value if it was correct tokens output, i.e if $_->{txo}->tx_in is tokens transaction with correct token id
                if (my $tx_in = QBitcoin::Transaction->get($in->{txo}->tx_in)) {
                    next if !$tx_in->is_tokens || ( ($tx_in->token_hash || $tx_in->hash) ne $token_hash );
                }
                else {
                    my ($tx_in) = QBitcoin::Transaction->fetch(hash => $in->{txo}->tx_in);
                    next if !is_tokens_type($tx_in->{tx_type}) || ($tx_in->{token_id} || $tx_in->{id}) != $token_id;
                }
                $value -= unpack("Q<", substr($in->{txo}->data, 1, 8));
            }
            if ($tx->is_tokens && ($tx->token_hash || $tx->hash) eq $token_hash) {
                if (!$minconf || $height <= $blockchain_height - $minconf + 1) {
                    foreach my $out (grep { $_->scripthash eq $scripthash && $_->is_token_transfer } @{$tx->out}) {
                        $value += unpack("Q<", substr($out->data, 1, 8));
                    }
                }
                elsif (grep { $_->scripthash eq $scripthash } @{$tx->out}) {
                    $fresh_inputs{$tx->hash} = 1;
                }
            }
        }
    }
    foreach my $tx (grep { $_->is_tokens && ($_->token_hash || $_->hash) eq $token_hash } QBitcoin::Transaction->mempool_list()) {
        if (!$minconf) {
            foreach my $out (grep { $_->scripthash eq $scripthash && $_->is_token_transfer } @{$tx->out}) {
                $value += unpack("Q<", substr($out->data, 1, 8));
            }
        }
        elsif (grep { $_->scripthash eq $scripthash } @{$tx->out}) {
            $fresh_inputs{$tx->hash} = 1;
        }
    }
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        foreach my $in (grep { $_->{txo}->scripthash eq $scripthash && $_->{txo}->is_token_transfer } @{$tx->in}) {
            next if exists $fresh_inputs{$in->{txo}->tx_in};
            my $first_spent = $in->{txo}->tx_out;
            ($first_spent) = sort { $a cmp $b } map { $_->hash } $in->{txo}->spent_list unless $first_spent;
            next if $first_spent && $first_spent ne $tx->hash;
            # Decrease value if it was correct tokens output, i.e if $_->{txo}->tx_in is tokens transaction with correct token id
            if (my $tx_in = QBitcoin::Transaction->get($in->{txo}->tx_in)) {
                next if !$tx_in->is_tokens || ( ($tx_in->token_hash || $tx_in->hash) ne $token_hash );
            }
            else {
                my ($tx_in) = QBitcoin::Transaction->fetch(hash => $in->{txo}->tx_in);
                next if !is_tokens_type($tx_in->{tx_type}) || ($tx_in->{token_id} || $tx_in->{id}) != $token_id;
            }
            $value -= unpack("Q<", substr($in->{txo}->data, 1, 8));
        }
    }

    return $value;
}

# The token balances of the addresses, { scripthash => { token hash => value } }, without the token outputs
# which the transaction spends. $fresh_inputs has the transactions whose outputs are not counted in the balances
sub _tokens_spent {
    my ($value, $fresh_inputs, $token_hash_by_id, $tx) = @_;
    foreach my $in (@{$tx->in}) {
        my $txo = $in->{txo};
        my $address_value = $value->{$txo->scripthash}
            or next;
        next unless $txo->is_token_transfer;
        next if exists $fresh_inputs->{$txo->tx_in};
        my $first_spent = $txo->tx_out;
        ($first_spent) = sort { $a cmp $b } map { $_->hash } $txo->spent_list unless $first_spent;
        next if $first_spent && $first_spent ne $tx->hash;
        # Decrease value if it was correct tokens output, i.e if $txo->tx_in is tokens transaction with correct token id
        my $tokens;
        if (my $tx_in = QBitcoin::Transaction->get($txo->tx_in)) {
            next unless $tx_in->is_tokens;
            $tokens = $tx_in->token_hash || $tx_in->hash;
        }
        else {
            my ($tx_in) = QBitcoin::Transaction->fetch(hash => $txo->tx_in);
            next if !is_tokens_type($tx_in->{tx_type});
            if ($tx_in->{token_id}) {
                $tokens = $token_hash_by_id->{$tx_in->{token_id}}
                    or next;
            }
            else {
                $tokens = $tx_in->{hash};
            }
        }
        $address_value->{$tokens} -= unpack("Q<", substr($txo->data, 1, 8));
    }
}

# The same with the token outputs of the transaction, if it has enough confirmations;
# otherwise the transaction is added to $fresh_inputs
sub _tokens_received {
    my ($value, $fresh_inputs, $tx, $confirmed) = @_;
    $tx->is_tokens
        or return;
    my @out = grep { exists $value->{$_->scripthash} } @{$tx->out}
        or return;
    if ($confirmed) {
        foreach my $out (grep { $_->is_token_transfer } @out) {
            $value->{$out->scripthash}->{$tx->token_hash || $tx->hash} += unpack("Q<", substr($out->data, 1, 8));
        }
    }
    else {
        $fresh_inputs->{$tx->hash} = 1;
    }
}

# Returns { address => { token hash => value } }, without incorrect addresses
sub addresses_tokens_balance {
    my ($addresses, $minconf) = @_;
    $minconf //= 0;
    my $scripthash = _scripthashes($addresses);
    my $value = { map { $_ => {} } values %$scripthash };
    my %token_hash_by_id;
    my $max_db_height = QBitcoin::Block->max_db_height;
    my $blockchain_height = QBitcoin::Block->blockchain_height // -1;
    my $max_height = $blockchain_height - ($minconf ? $minconf - 1 : 0);
    my %fresh_inputs;
    my $stored = _stored_scripts(keys %$value);
    my @result;
    state $unpack_value = _unpack_data_value();
    my $sql = "SELECT scripthash, IFNULL(tx_in.token_id, tx_in.id), SUM($unpack_value) FROM `" . QBitcoin::TXO->TABLE . "` AS txo JOIN `" . QBitcoin::Transaction->TABLE . "` AS tx_in ON (tx_in.id = txo.tx_in) WHERE scripthash IN (:scripts) AND tx_out IS NULL AND tx_in.tx_type IN $SQL_TOKENS_TX_TYPES AND $SQL_IS_TOKEN_TRANSFER";
    my $group_by = "GROUP BY scripthash, IFNULL(tx_in.token_id, tx_in.id)";
    if ($max_height < $max_db_height) {
        my ($last_tx) = QBitcoin::Transaction->fetch(block_height => { '<=', $max_height }, -sortby => 'id DESC', -limit => 1);
        my $last_id = $last_tx ? $last_tx->{id} : 0;
        @result = _select_by_scripts("$sql AND tx_in <= ? $group_by", $stored, $last_id);
        # Store inputs that have not enough confirmations to exclude them later
        my $fresh_inputs_sql = "SELECT hash FROM `" . QBitcoin::TXO->TABLE . "` JOIN `" . QBitcoin::Transaction->TABLE . "` ON (id = tx_in) WHERE scripthash IN (:scripts) AND tx_out IS NULL AND tx_in > ?";
        $fresh_inputs{$_->[0]} = 1 foreach _select_by_scripts($fresh_inputs_sql, $stored, $last_id);
    }
    else {
        @result = _select_by_scripts("$sql $group_by", $stored);
    }
    my @token_ids = keys %{{ map { $_->[1] => 1 } @result }};
    while (my @chunk = splice(@token_ids, 0, SQL_IN_LIMIT)) {
        my @token_txs = QBitcoin::Transaction->fetch(
            tx_type => TX_TYPE_TOKENS,
            id      => \@chunk,
        );
        $token_hash_by_id{$_->{id}} = $_->{hash} foreach @token_txs;
    }
    foreach my $result (@result) {
        my ($script_id, $token_id, $amount) = @$result;
        my $token_hash = $token_hash_by_id{$token_id}
            or next;
        $value->{$stored->{$script_id}}->{$token_hash} = $amount + 0;
    }

    for (my $height = $max_db_height + 1; $height <= $blockchain_height; $height++) {
        my $block = QBitcoin::Block->best_block($height)
            or next;
        foreach my $tx (@{$block->transactions}) {
            _tokens_spent($value, \%fresh_inputs, \%token_hash_by_id, $tx);
            _tokens_received($value, \%fresh_inputs, $tx, $height <= $max_height);
        }
    }
    _tokens_received($value, \%fresh_inputs, $_, !$minconf) foreach QBitcoin::Transaction->mempool_list();
    _tokens_spent($value, \%fresh_inputs, \%token_hash_by_id, $_) foreach QBitcoin::Transaction->mempool_list();

    return _by_address($scripthash, $value);
}

sub all_tokens_balance {
    my ($address, $minconf) = @_;
    return addresses_tokens_balance([ $address ], $minconf)->{$address};
}

sub _matched_token {
    my ($txid, $token_hash, $token_id) = @_;
    if (my $tx = QBitcoin::Transaction->get($txid)) {
        return $tx->is_tokens && ($tx->token_hash || $tx->hash) eq $token_hash;
    }
    elsif ($token_id && (($tx) = QBitcoin::Transaction->fetch(hash => $txid))) {
        return is_tokens_type($tx->{tx_type}) && ($tx->{token_id} || $tx->{id}) == $token_id;
    }
    else {
        return undef;
    }
}

# returns list of arrays [ txid, value, block_height ] for blockchain and [ txid, value, received_time ] for mempool
sub get_tokens_txs {
    my ($address, $token_hash, $last_seen, $chain_limit, $mempool_limit) = @_;
    my $scripthash = eval { scripthash_by_address($address) }
        or return ();
    $chain_limit //= MAX_TXO_PER_ADDRESS;
    $mempool_limit //= MAX_TXO_PER_ADDRESS;
    my @txs_chain;

    my ($skip_before, $skip_before_id);
    if ($last_seen) {
        if ($skip_before = QBitcoin::Transaction->get($last_seen)) {
            $skip_before_id = $skip_before->id; # undef if not in DB
        }
        elsif (($skip_before) = QBitcoin::Transaction->fetch(hash => $last_seen)) {
            $skip_before_id = $skip_before->{id};
        }
    }
    my $token_id;
    my $script = QBitcoin::RedeemScript->find(hash => $scripthash);
    if ($script) {
        if (my ($token_tx) = QBitcoin::Transaction->fetch(hash => $token_hash)) {
            $token_id = $token_tx->{id};
        }
    }

    my @txs_inmem;
    if (!$skip_before_id) {
        my $in_skip = $skip_before ? 1 : 0;
        for (my $height = QBitcoin::Block->blockchain_height // -1; $height > QBitcoin::Block->max_db_height; $height--) {
            my $block = QBitcoin::Block->best_block($height)
                or next;
            foreach my $tx (reverse @{$block->transactions}) {
                if ($in_skip) {
                    if ($tx->hash eq $last_seen) {
                        $in_skip = 0;
                    }
                    next;
                }
                my $tx_data;
                if ($tx->is_tokens && ($tx->token_hash || $tx->hash) eq $token_hash) {
                    for (my $num = 0; $num < @{$tx->out}; $num++) {
                        my $out = $tx->out->[$num];
                        next if $out->scripthash ne $scripthash;
                        next if !$out->is_token_transfer;
                        my $value = unpack("Q<", substr($out->data, 1, 8));
                        if ($tx_data) {
                            $tx_data->[1] += $value;
                        }
                        else {
                            $tx_data = [ $tx->hash, $value+0, $height, $tx->block_pos ];
                        }
                    }
                }
                foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
                    _matched_token($in->{txo}->tx_in, $token_hash, $token_id)
                        or next;
                    next if !$in->{txo}->is_token_transfer;
                    my $value = unpack("Q<", substr($in->{txo}->data, 1, 8));
                    if ($tx_data) {
                        $tx_data->[1] -= $value;
                    }
                    else {
                        $tx_data = [ $tx->hash, -$value, $height, $tx->block_pos ];
                    }
                }
                push @txs_inmem, $tx_data if $tx_data;
            }
        }
    }

    if (@txs_inmem < $chain_limit && $script && $token_id) {
        state $unpack_value = _unpack_data_value();
        my @txs_in = dbh->selectall_array("SELECT hash, SUM($unpack_value) AS amount, block_height, block_pos FROM `" . QBitcoin::Transaction->TABLE . "` tx JOIN `" . QBitcoin::TXO->TABLE . "` txo ON (tx_in = id) WHERE scripthash = ? AND (? IS NULL OR tx_in < ?) AND tx_type IN $SQL_TOKENS_TX_TYPES AND IFNULL(token_id, id) = ?+0 AND $SQL_IS_TOKEN_TRANSFER GROUP BY tx_in ORDER BY tx_in DESC LIMIT ?", undef, $script->id, $skip_before_id, $skip_before_id, $token_id, $chain_limit - @txs_inmem);
        my @txs_out = dbh->selectall_array("SELECT hash, amount, block_height, block_pos FROM `" . QBitcoin::Transaction->TABLE . "` tx JOIN (SELECT tx_out, -SUM($unpack_value) AS amount FROM `" . QBitcoin::TXO->TABLE . "` txo JOIN `" . QBitcoin::Transaction->TABLE . "` tx_in ON (tx_in.id = tx_in) WHERE scripthash = ? AND tx_out IS NOT NULL AND (? IS NULL OR tx_out < ?) AND tx_type IN $SQL_TOKENS_TX_TYPES AND IFNULL(token_id, id) = ?+0 AND $SQL_IS_TOKEN_TRANSFER GROUP BY tx_out ORDER BY tx_out DESC LIMIT ?) AS t ON (tx_out = id)", undef, $script->id, $skip_before_id, $skip_before_id, $token_id, $chain_limit - @txs_inmem);
        my %txs_in = map { $_->[0] => $_ } @txs_in;
        foreach my $tx (@txs_out) {
            if (exists $txs_in{$tx->[0]}) {
                $txs_in{$tx->[0]}->[1] += $tx->[1];
            }
            else {
                push @txs_in, $tx;
            }
        }
        undef @txs_out;
        undef %txs_in;
        @txs_chain = map [ $_->[0], $_->[1]+0, $_->[2] ],
            sort { $b->[2] <=> $a->[2] || $b->[3] <=> $a->[3] }
                @txs_inmem, @txs_in;
    }
    else {
        @txs_chain = map [ $_->[0], $_->[1], $_->[2] ], @txs_inmem;
    }
    splice @txs_chain, $chain_limit if @txs_chain > $chain_limit;
    undef @txs_inmem;

    my @txs_mempool;
    foreach my $tx (QBitcoin::Transaction->mempool_list()) {
        my $tx_data;
        if ($tx->is_tokens && ($tx->token_hash || $tx->hash) eq $token_hash) {
            for (my $num = 0; $num < @{$tx->out}; $num++) {
                my $out = $tx->out->[$num];
                next if $out->scripthash ne $scripthash;
                next if !$out->is_token_transfer;
                my $value = unpack("Q<", substr($out->data, 1, 8));
                if ($tx_data) {
                    $tx_data->[1] += $value;
                }
                else {
                    $tx_data = [ $tx->hash, $value+0, $tx->received_time ];
                }
            }
        }
        foreach my $in (grep { $_->{txo}->scripthash eq $scripthash } @{$tx->in}) {
            _matched_token($in->{txo}->tx_in, $token_hash, $token_id)
                or next;
            next if !$in->{txo}->is_token_transfer;
            my $value = unpack("Q<", substr($in->{txo}->data, 1, 8));
            if ($tx_data) {
                $tx_data->[1] -= $value;
            }
            else {
                $tx_data = [ $tx->hash, -$value, $tx->received_time ];
            }
        }
        push @txs_mempool, $tx_data if $tx_data;
        last if @txs_mempool == $mempool_limit;
    }

    return (\@txs_chain, \@txs_mempool);
}

# The number of transactions get_tokens_info follows the permissions of a token through
use constant TOKEN_INFO_MAX_TXS => 8;

# The amount of the token issued and the permissions it has, by the transaction which creates it and
# by the confirmed transactions which spend its permissions. A permission is an output: only
# a transaction of the token which spends it may mint, and the permission stays only in the outputs
# of this transaction. The history of a token has no limit and there is no index of its unspent
# outputs, so at most TOKEN_INFO_MAX_TXS such transactions are looked at:
# - a permission is lost if no output seen has it; an output not followed to its end has it;
# - the amount is the created one and the minted by the transactions seen: all issued tokens if
#   the mint permission is lost, a lower estimate otherwise (the mint may exceed it at any moment);
# - the burned tokens are not subtracted.
sub _tokens_issued {
    my ($token_tx) = @_;
    my $token_hash = $token_tx->hash;
    my $supply = 0;
    my $permissions = 0;
    my %seen;
    my @txs = ($token_tx);
    while (my $tx = shift @txs) {
        # Integers, not sum0: the amounts are up to 64 bit
        my ($in_value, $out_value) = (0, 0);
        foreach my $txo (grep { ($_->token_hash // "") eq $token_hash && $_->is_token_transfer } map { $_->{txo} } @{$tx->in}) {
            $in_value += unpack("Q<", substr($txo->data, 1, 8));
        }
        foreach my $out (grep { $_->is_token_transfer } @{$tx->out}) {
            $out_value += unpack("Q<", substr($out->data, 1, 8));
        }
        if ($out_value > $in_value) {
            # The amount of one transaction is limited, the amount of the token is not
            my $minted = $out_value - $in_value;
            $supply = $minted > MAX_UINT64 - $supply ? MAX_UINT64 : $supply + $minted;
        }
        foreach my $out (@{$tx->out}) {
            my $data = $out->data;
            length($data) >= 2 && substr($data, 0, 1) eq TOKEN_TXO_TYPE_PERMISSIONS
                or next;
            my $out_permissions = unpack("C", substr($data, 1, 1));
            my $spent_by = $out->tx_out; # in the best branch
            if (!$spent_by) {
                $permissions |= $out_permissions;
            }
            elsif (exists $seen{$spent_by}) {
                next;
            }
            elsif (keys(%seen) >= TOKEN_INFO_MAX_TXS) {
                $permissions |= $out_permissions;
            }
            else {
                $seen{$spent_by} = 1;
                my $next_tx = QBitcoin::Transaction->get_by_hash($spent_by);
                # Spent by a transaction which is not of the token: the permission is lost
                push @txs, $next_tx if $next_tx && $next_tx->is_tokens && ($next_tx->token_hash // "") eq $token_hash;
            }
        }
    }
    return ($supply, $permissions);
}

sub get_tokens_info {
    my ($token_hash) = @_;
    my ($token_tx) = QBitcoin::Transaction->get_by_hash($token_hash)
        or return undef;
    # A token is the transaction which creates it, not a transfer of it
    $token_tx->is_tokens && !length($token_tx->token_hash // "")
        or return undef;
    my $data = $token_tx->token_info;
    my $res = {
        token_id => unpack("H*", $token_tx->hash),
        decimals => $data->{decimals} // TOKEN_DEFAULT_DECIMALS,
        issuer   => $token_tx->in->[0]->{txo}->address,
    };
    $res->{name} = $data->{name} if defined $data->{name};
    $res->{symbol} = $data->{symbol} if defined $data->{symbol};
    if ($token_tx->block_height) {
        if (my $block = QBitcoin::Block->best_block($token_tx->block_height) // QBitcoin::Block->find(height => $token_tx->block_height)) {
            $res->{create_time} = $block->time;
        }
    }
    my ($supply, $permissions) = _tokens_issued($token_tx);
    $res->{total_supply}     = $supply;
    $res->{mint_allowed}     = $permissions & TOKEN_PERMISSION_MINT     ? TRUE : FALSE;
    $res->{clawback_allowed} = $permissions & TOKEN_PERMISSION_CLAWBACK ? TRUE : FALSE;
    return $res;
}

sub create_txo {
    my $out = shift;
    my @txo;
    my $token_id;
    my $token_data;
    my @token_attr;
    my $data;
    foreach my $key (keys %$out) {
        if ($key eq "token_id") {
            $token_id = pack("H*", $out->{$key});
        }
        elsif ($key eq "token_amount") {
            $token_data = TOKEN_TXO_TYPE_TRANSFER . pack("Q<", $out->{$key} );
        }
        elsif ($key eq "token_permissions") {
            my $permissions = 0;
            if (!ref($out->{$key})) {
                $permissions = hex($1) if $out->{$key} =~ /^0x([0-9a-fA-F]{2})$/;
            }
            else {
                foreach my $attr (@{$out->{$key}}) {
                    if ($attr eq "mint") {
                        $permissions |= TOKEN_PERMISSION_MINT;
                    }
                    elsif ($attr eq "clawback") {
                        $permissions |= TOKEN_PERMISSION_CLAWBACK;
                    }
                }
            }
            $token_attr[unpack("C", TOKEN_TXO_TYPE_PERMISSIONS)] = pack("C", $permissions);
        }
        elsif ($key eq "token_decimals") {
            $token_attr[unpack("C", TOKEN_TXO_TYPE_DECIMALS)] = pack("C", $out->{$key});
        }
        elsif ($key eq "token_name") {
            $token_attr[unpack("C", TOKEN_TXO_TYPE_NAME)] = pack("C", length($out->{$key})) . $out->{$key};
        }
        elsif ($key eq "token_symbol") {
            $token_attr[unpack("C", TOKEN_TXO_TYPE_SYMBOL)] = pack("C", length($out->{$key})) . $out->{$key};
        }
        elsif ($key eq "data") {
            # Raw data payload for a regular output, hex-encoded
            return undef if defined($data);
            $out->{$key} =~ /^(?:[0-9a-fA-F][0-9a-fA-F])*\z/
                or return undef;
            $data = pack("H*", $out->{$key});
        }
        elsif ($key eq "tag") {
            # Tag string label for a regular output (see TXO_DATA_TAG); used to
            # partition the genesis-reward UTXOs between validator nodes
            return undef if defined($data);
            length($out->{$key})
                or return undef;
            $data = TXO_DATA_TAG . $out->{$key};
        }
        elsif (my $scripthash = eval { scripthash_by_address($key) }) {
            $out->{$key} =~ /^[0-9]+$/ && $out->{$key} <= MAX_VALUE
                or return undef;
            # +0: the client may send the amount as a decimal string (and the regex
            # match above marks even a JSON number as string), numify for JSON encoding
            push @txo, { scripthash => $scripthash, value => $out->{$key}+0 };
        }
        else {
            return undef;
        }
    }
    if (defined($data)) {
        # data/tag labels exactly one regular address output
        return undef if defined($token_id);
        @txo == 1 && !defined($txo[0]->{data})
            or return undef;
        length($data) <= MAX_TXO_DATA_SIZE
            or return undef;
        $txo[0]->{data} = $data;
    }
    if (defined($token_id)) {
        @txo == 1 or return undef;
        if (@token_attr) {
            return undef if defined($token_data);
            $token_data = "";
            foreach my $attr (0 .. $#token_attr) {
                next unless defined $token_attr[$attr];
                $token_data .= pack("C", $attr) . $token_attr[$attr];
            }
        }
        $txo[0]->{data} = $token_data;
    }
    return ([ map { QBitcoin::TXO->new_txo($_) } @txo ], $token_id);
}

# Returns ($error, $warning). $error is set for transactions the consensus would
# reject (mint without permission, overflow, malformed data); burning tokens is
# consensus-legal, so it is reported as $warning and the transaction is allowed.
sub check_tx_tokens_balance {
    my ($tx) = @_;

    my $in_value = 0;
    my $permissions = 0;
    my @warnings;
    foreach my $txo (map { $_->{txo} } grep { defined($_->{txo}->token_hash) && length($_->{txo}->data // "") > 0 } @{$tx->in}) {
        if (!$txo->token_hash || !$tx->is_tokens || $txo->token_hash ne $tx->token_hash) {
            # sprintf %u: concatenating the num accessor return would mark the live
            # txo's num field as string for JSON encoding
            push @warnings, sprintf("Input %s:%u burns tokens", $txo->tx_in_str, $txo->num);
            next;
        }
        my $txo_type = substr($txo->data, 0, 1);
        if ($txo_type eq TOKEN_TXO_TYPE_TRANSFER) {
            length($txo->data) == 9 or next;
            my $transfer_value = unpack("Q<", substr($txo->data, 1, 8));
            if ($transfer_value > MAX_UINT64 - $in_value) {
                return (sprintf("Input %s:%u causes integer overflow", $txo->tx_in_str, $txo->num));
            }
            $in_value += $transfer_value;
        }
        elsif ($txo_type eq TOKEN_TXO_TYPE_PERMISSIONS) {
            if (length($txo->data) >= 2) {
                my $in_permissions = unpack("C", substr($txo->data, 1, 1));
                $permissions |= $in_permissions;
            }
        }
    }
    if ($tx->is_tokens && $tx->token_hash) {
        my $out_value = 0;
        foreach my $out (grep { length($_->data // "") > 0 } @{$tx->out}) {
            my $txo_type = substr($out->data, 0, 1);
            if ($txo_type eq TOKEN_TXO_TYPE_TRANSFER) {
                length($out->data) == 9 or return ("Incorrect data length in token transfer output");
                my $transfer_value = unpack("Q<", substr($out->data, 1, 8));
                if ($transfer_value > MAX_UINT64 - $out_value) {
                    return ("Output causes integer overflow");
                }
                $out_value += $transfer_value;
            }
            else {
                my $data = $tx->unpack_token_info($out->data)
                    or return ("Incorrect data in token output");
                if ($data->{permissions} && ($data->{permissions} & ~$permissions)) {
                    return ("Attempt to gain token permission");
                }
                if ($data->{decimals} || $data->{symbol} || $data->{name}) {
                    return ("Attempt to change token attributes");
                }
            }
        }
        if ($in_value < $out_value && !($permissions & TOKEN_PERMISSION_MINT)) {
            return ("Attempt to mint tokens without permission");
        }
        if ($in_value > $out_value) {
            push @warnings, "Transaction burns " . ($in_value - $out_value) . " token units";
        }
    }
    return (undef, @warnings ? join("; ", @warnings) : undef);
}

# estimate_fee($tx_size, $economical, @targets) - the lowest fee rates with which a transaction
# of the given size is included as a paying one in the next blocks, by the number of blocks.
# min_fee of a block grows with its size and applies to all its transactions (see
# QBitcoin::MinFee and Block::Validate), so the rate fits a block when it is not less than
# min_fee of the block with the stake, this transaction and all mempool transactions paying
# this rate or more. Transactions which do not fit such block at their own rate wait for the
# only slot for a transaction below min_fee (MAX_EMPTY_TX_IN_BLOCK); the estimate does not
# rely on this slot and is above their rate.
# The rate for the next blocks is found on the blocks built of the mempool one after another:
# the transactions before us leave it, and min_fee for the same block size reduces with each
# block. New transactions hold min_fee up, so only the economical estimate counts on this
# reduction; the conservative one is not less than the rate needed after the best block
# with the same transactions remaining.
# After the blocks which take the whole mempool no transaction is before us, and the block
# before ours is not known: it depends on the transactions received by that time. The estimate
# for these targets is the rate of a paying transaction in a block after an empty one with
# min_fee on the floor. Such rate fits a block of this transaction after any block: min_fee
# does not exceed it while the blocks are not above MAX_BLOCK_SIZE / 2.
# The rate for a size fits any smaller transaction. Without the size the estimate is for
# the size which depends on the target, see target_tx_size().
# Returns ({ $target => $fee_per_kb }, $error), the fee is in satoshi per 1024 bytes
sub estimate_fee {
    my ($tx_size, $economical, @targets) = @_;
    blockchain_synced() && mempool_synced()
        or return (undef, "Blockchain is not synced");
    my $height = QBitcoin::Block->blockchain_height;
    defined $height
        or return (undef, "Blockchain is not initialized");
    my $best_block = QBitcoin::Block->best_block($height)
        or return (undef, "Best block not found");
    # In the order of choosing for a block: the most paying transactions first, then the older ones.
    # Rates are integer as in the block validation
    my @mempool = map { [ int($_->fee * 1024 / $_->size), $_->size ] }
        sort { $b->fee * $a->size <=> $a->fee * $b->size || ($a->received_time // 0) <=> ($b->received_time // 0) }
        grep { ($_->is_standard || $_->is_tokens) && $_->fee > 0 } QBitcoin::Transaction->mempool_list();
    my $stake_size = stake_size($height);
    my %targets; # by the transaction size
    push @{$targets{$tx_size // target_tx_size($_)}}, $_ foreach @targets;
    my %fee;
    foreach my $size (keys %targets) {
        my $fee = fee_by_blocks($best_block, $stake_size, $size, $economical, max(@{$targets{$size}}), [ @mempool ]);
        $fee{$_} = $fee->[min($_, scalar @$fee) - 1] foreach @{$targets{$size}};
    }
    return (\%fee, undef);
}

# The transaction size for the estimate without the size, by the target: the estimate for the
# next block is for a large transaction and fits almost any one, the estimates for the next
# targets are for smaller ones. So the estimates show the range of the rates which make sense
# now even if the mempool is taken by the next block; a transaction larger than the size for
# its target may be below min_fee of its block and wait for the slot for such transaction.
use constant TARGET_TX_SIZE => (FEE_LINEAR_SIZE, FEE_LINEAR_SIZE >> 2, FEE_LINEAR_SIZE >> 4, FEE_LINEAR_SIZE >> 6);

sub target_tx_size {
    my ($target) = @_;
    my @tx_size = TARGET_TX_SIZE;
    return $tx_size[min($target, scalar @tx_size) - 1];
}

# The fee rates for a transaction of $tx_size by the number of blocks, from 0 for the next
# block, for $blocks at most, see estimate_fee(). @$mempool is as for block_fee(),
# the transactions of the blocks are removed from it
sub fee_by_blocks {
    my ($best_block, $stake_size, $tx_size, $economical, $blocks, $mempool) = @_;
    my $size = $stake_size + $tx_size;
    my $empty_block = QBitcoin::Block->new(size => $stake_size, min_fee => MIN_FEE);
    my @fee;
    for (my $prev_block = $best_block; ; $prev_block = take_block($prev_block, $stake_size, $mempool)) {
        if (@fee && !@$mempool) {
            # No transaction is before us; the rate which fits a block fits any target after it
            push @fee, min(block_fee($empty_block, $size, $mempool), $fee[-1]);
            last;
        }
        my $fee = block_fee($prev_block, $size, $mempool);
        $fee = max($fee, block_fee($best_block, $size, $mempool)) if !$economical && @fee;
        # The rate which fits a block fits any target after it
        push @fee, @fee ? min($fee, $fee[-1]) : $fee;
        last if @fee >= $blocks;
    }
    return \@fee;
}

# The lowest fee rate with which a transaction is included as a paying one in the block
# after $prev_block; $size is the block size with this transaction and without the mempool ones
sub block_fee {
    my ($prev_block, $size, $mempool) = @_;
    my $fee = max(min_fee($prev_block, $size), MIN_FEE);
    for (my $i = 0; $i < @$mempool; ) {
        my $rate = $mempool->[$i]->[0];
        last if $rate < $fee; # we are above these transactions, they do not enlarge the block for us
        # Transactions with the same rate: the older ones are chosen first, so all of them are before us
        my $same_rate_size = 0;
        $same_rate_size += $mempool->[$i++]->[1] while $i < @$mempool && $mempool->[$i]->[0] == $rate;
        my $fee_with = min_fee($prev_block, $size + $same_rate_size);
        # These transactions do not fit the block at their rate, and neither do we behind them
        return $rate + 1 if $fee_with > $rate;
        $size += $same_rate_size;
        $fee = max($fee_with, MIN_FEE);
    }
    return $fee;
}

# The block after $prev_block built of the mempool by the rules of QBitcoin::Mempool::choose_for_block,
# each transaction by itself (without packages). Removes the chosen transactions from @$mempool,
# returns the block as the previous one for the next block: with its size and min_fee only
sub take_block {
    my ($prev_block, $size, $mempool) = @_;
    my @rates; # of the chosen transactions, descending
    my @rest;
    my $failures = 0;
    while (my $tx = shift @$mempool) {
        my ($rate, $tx_size) = @$tx;
        my $fit = @rates + 1 < MAX_TX_IN_BLOCK && $size + $tx_size <= MAX_BLOCK_SIZE;
        if ($fit) {
            # The block may contain at most MAX_EMPTY_TX_IN_BLOCK transactions below min_fee,
            # and the chosen ones may fall below it as the block grows
            my $min_fee = min_fee($prev_block, $size + $tx_size);
            my $low_fee_tx = $rate < $min_fee ? 1 : 0;
            for (my $i = $#rates; $i >= 0 && $rates[$i] < $min_fee && $low_fee_tx <= MAX_EMPTY_TX_IN_BLOCK; $i--) {
                $low_fee_tx++;
            }
            $fit = $low_fee_tx <= MAX_EMPTY_TX_IN_BLOCK;
        }
        if ($fit) {
            push @rates, $rate;
            $size += $tx_size;
            $failures = 0;
        }
        else {
            push @rest, $tx;
            last if ++$failures >= QBitcoin::Mempool->MAX_PACKAGE_FAILURES;
        }
    }
    unshift @$mempool, @rest;
    my $min_fee = min_fee($prev_block, $size);
    if ($size > MAX_BLOCK_SIZE / 2) {
        # As in Block::Validate: min_fee of a huge block is the lowest rate of its paying transactions
        my ($min_block_fee) = grep { $_ >= $min_fee } reverse @rates;
        $min_fee = $min_block_fee // $min_fee;
    }
    return QBitcoin::Block->new(size => $size, min_fee => $min_fee);
}

# The stake transaction is a part of the block size, and its size in the next block
# depends on the validator: take the largest one of the recent blocks
sub stake_size {
    my ($height) = @_;
    my $stake_size = 0;
    for (my $h = $height; $h >= 0 && $h > $height - INCORE_LEVELS; $h--) {
        my $block = QBitcoin::Block->best_block($h)
            or last;
        my $stake = $block->transactions->[0]
            or next;
        $stake_size = $stake->size if $stake->is_stake && $stake_size < $stake->size;
    }
    return $stake_size;
}

1;
