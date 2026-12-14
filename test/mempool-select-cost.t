#! /usr/bin/env perl
use warnings;
use strict;

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use List::Util qw(sum0);
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Test::MakeTx;
use QBitcoin::Test::Send qw(send_block send_tx send_raw_tx $last_tx);
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::BlockchainParams;
use QBitcoin::Crypto qw(hash160);
use QBitcoin::Script qw(op_pushdata);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::ProtocolState qw(blockchain_synced);
use QBitcoin::Block;
use QBitcoin::Transaction;
use QBitcoin::TXO;
use QBitcoin::Mempool;

# The work of QBitcoin::Mempool->choose_for_block must grow as the mempool does, not as
# its square. The block is generated in the main loop, and while the transactions are
# being chosen the node does not serve the network: on 2026-12-11 the mempool had ~77
# transactions with 200 inputs each, a transaction joining the outputs of 40 of them and
# ~40 small transactions below it; choosing from them took 6-14 seconds, longer than
# the timeslot, and the blockchain split.
# The work is counted, not timed, so the test does not depend on the machine.

#$config->{debug} = 1;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
$config->{regtest} = 1;

my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
$transaction_module->mock('coins_created', sub { $_[0]->{coins_created} //= @{$_[0]->in} ? 0 : sum0(map { $_->value } @{$_[0]->out}) });
$transaction_module->mock('serialize_coinbase', sub { "\x00" });
$transaction_module->mock('deserialize_coinbase', sub { unpack("C", shift->get(1)) });

my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

blockchain_synced(1);

my $script_num = 0;
sub new_script {
    my $script = op_pushdata(pack("V", ++$script_num)) . OP_DROP . OP_1;
    my $scripthash = hash160($script);
    $SCRIPT{$scripthash} = $script;
    return $scripthash;
}

sub finish_tx {
    my ($tx) = @_;
    $tx->calculate_hash;
    my $num = 0;
    foreach my $out (@{$tx->out}) {
        $out->tx_in = $tx->hash;
        $out->num = $num++;
    }
    return send_raw_tx($tx) // die "transaction rejected\n";
}

sub coinbase {
    my ($value) = @_;
    return finish_tx(QBitcoin::Transaction->new(
        out           => [ QBitcoin::TXO->new_txo( value => $value, scripthash => new_script(), num => 0, data => "" ) ],
        in            => [],
        fee           => 0,
        tx_type       => TX_TYPE_COINBASE,
        coins_created => $value,
    ));
}

# A transaction spending the given txos into $outs equal outputs
sub make_tx_io {
    my ($txos, $outs, $fee) = @_;
    $_->{redeem_script} = ($SCRIPT{$_->scripthash} // die "Unknown redeem script\n") foreach @$txos;
    my $total = sum0(map { $_->value } @$txos);
    my $value = int(($total - $fee) / $outs);
    return finish_tx(QBitcoin::Transaction->new(
        out     => [ map { QBitcoin::TXO->new_txo( value => $value, scripthash => new_script(), num => $_, data => "" ) } 0 .. $outs - 1 ],
        in      => [ map +{ txo => $_, siglist => [] }, @$txos ],
        fee     => $total - $value * $outs,
        tx_type => TX_TYPE_STANDARD,
    ));
}

use constant {
    WIDE_TXS    => 70,  # the chain of transactions with many inputs: longer than a package (64)
    WIDE_INPUTS => 40,
    JOIN_TXS    => 40,  # transactions with many inputs joined by one transaction
    JOIN_DESC   => 30,  # the transactions spending the outputs of the joining one
    CHAIN_TXS   => 600, # the chain of small transactions
    FAN_TXS     => 600, # the children of one transaction
};

send_block(0, "a0", undef, 50, send_tx());
my @stake_base = map { $last_tx = undef; send_tx(0) } 1 .. 2;
my @base = map { coinbase(1_000_000_000) } 1 .. WIDE_TXS + 2 + JOIN_TXS;
send_block(1, "a1", "a0", 52, @stake_base, @base);
# Confirmed outputs for the inputs of the wide transactions
my @fan = map { make_tx_io([ $base[$_]->out->[0] ], WIDE_INPUTS, 100_000_000) } 0 .. WIDE_TXS - 1;
my @join_fan = map { make_tx_io([ $base[WIDE_TXS + 2 + $_]->out->[0] ], WIDE_INPUTS, 100_000_000) } 0 .. JOIN_TXS - 1;
my $block_time = GENESIS_TIME + 2 * BLOCK_INTERVAL * FORCE_BLOCKS;
my $reward = QBitcoin::Block->reward(QBitcoin::Block->best_block, sum0(map { $_->fee } @fan, @join_fan), $block_time);
send_block(2, "a2", "a1", 54, send_tx(-$reward, $stake_base[0]), @fan, @join_fan);
my $block = QBitcoin::Block->best_block();
is($block && $block->height, 2, "setup blocks accepted");

my $stake = make_tx($stake_base[1], -1);

my %count;
my $txo_module = Test::MockModule->new('QBitcoin::TXO');
my $mempool_module = Test::MockModule->new('QBitcoin::Mempool');
{
    my $orig_key = \&QBitcoin::TXO::key;
    $txo_module->mock('key', sub { $count{key}++; $orig_key->(@_) });
    foreach my $func (qw(_pkg_dfs _cmp_entry)) {
        my $orig = QBitcoin::Mempool->can($func);
        $mempool_module->mock($func, sub { $count{$func}++; $orig->(@_) });
    }
}

sub choose {
    %count = ( key => 0, _pkg_dfs => 0, _cmp_entry => 0 );
    return QBitcoin::Mempool->choose_for_block($stake->size, $block->time + BLOCK_INTERVAL, $block, 1);
}

sub mempool_inputs { sum0(map { scalar @{$_->in} } QBitcoin::Transaction->mempool_list) }

# --- the mempool of 2026-12-11: a service joins its coins by transactions with many
# confirmed inputs, then joins their outputs by one more transaction and pays from it,
# all without waiting for the confirmation. The fee is the floor one, below min_fee of
# a block of this size, so one transaction is included in a block and the others stay
# in the mempool for many blocks. The package of each transaction below the joining
# one has all the joined transactions in it
my @joined;
foreach my $i (0 .. JOIN_TXS - 1) {
    push @joined, make_tx_io($join_fan[$i]->out, 1, 5);
    $joined[-1]->received_time = 500 + $i;
}
my $joining = make_tx_io([ map { $_->out->[0] } @joined ], JOIN_DESC, 10);
$joining->received_time = 600;
my @join_desc;
foreach my $i (0 .. JOIN_DESC - 1) {
    push @join_desc, make_tx_io([ $joining->out->[$i] ], 1, 5);
    $join_desc[-1]->received_time = 601 + $i;
}
my $mempool_inputs = mempool_inputs();
my $mempool_txs = scalar(QBitcoin::Transaction->mempool_list);
my @chosen = choose();
is(scalar(@chosen), 1, "one transaction below min_fee is chosen from the joined ones");
ok(scalar(grep { $_->hash eq $chosen[0]->hash } @joined), "...one of the transactions with many inputs");
cmp_ok($count{key}, '<=', 2 * $mempool_inputs,
    "the inputs are examined once, not for each package the transaction gets into ($count{key} for $mempool_inputs inputs)");
cmp_ok($count{_pkg_dfs}, '<=', 200 * $mempool_txs,
    "the packages are built in $count{_pkg_dfs} steps for $mempool_txs transactions");

# --- the same without the joining transaction: each transaction spends the output of
# the previous one and many confirmed outputs
my @wide;
foreach my $i (0 .. WIDE_TXS - 1) {
    my @in = @{$fan[$i]->out};
    $in[0] = $wide[-1]->out->[0] if @wide;
    push @wide, make_tx_io(\@in, 1, 6);
    $wide[-1]->received_time = 1000 + $i;
}
$mempool_inputs = mempool_inputs();
$mempool_txs = scalar(QBitcoin::Transaction->mempool_list);
@chosen = choose();
is(scalar(@chosen), 1, "one transaction below min_fee is chosen from the chain of wide transactions");
is($chosen[0]->hash, $wide[0]->hash, "...the head of the chain");
cmp_ok($count{key}, '<=', 2 * $mempool_inputs,
    "the inputs are examined once ($count{key} for $mempool_inputs inputs)");
cmp_ok($count{_pkg_dfs}, '<=', 200 * $mempool_txs,
    "the packages are built in $count{_pkg_dfs} steps for $mempool_txs transactions");

# --- a long chain of small transactions which all fit into the block: the packages of
# the descendants are not built again after each inclusion
my @chain = (make_tx_io([ $base[WIDE_TXS]->out->[0] ], 1, 400_000));
foreach my $i (1 .. CHAIN_TXS - 1) {
    push @chain, make_tx_io([ $chain[-1]->out->[0] ], 1, 400_000);
    $chain[-1]->received_time = 2000 + $i;
}
$chain[0]->received_time = 2000;
@chosen = choose();
my %chosen = map { $_->hash => 1 } @chosen;
is(scalar(grep { $chosen{$_->hash} } @chain), CHAIN_TXS, "the whole chain of small transactions is chosen");
my @chain_pos = grep { $chosen[$_]->hash eq $chain[0]->hash } 0 .. $#chosen;
is_deeply([ map { $_->hash } @chosen[$chain_pos[0] .. $chain_pos[0] + CHAIN_TXS - 1] ], [ map { $_->hash } @chain ],
    "...in the order of the chain");
$mempool_txs += CHAIN_TXS;
cmp_ok($count{_pkg_dfs}, '<=', 200 * $mempool_txs,
    "the packages are built in $count{_pkg_dfs} steps for $mempool_txs transactions");
cmp_ok($count{_cmp_entry}, '<=', 100 * $mempool_txs,
    "the packages are compared $count{_cmp_entry} times for $mempool_txs transactions");

# --- many children of one transaction: when it is included all their packages change,
# and the best one is not looked for among all of them for each next transaction
my $parent = make_tx_io([ $base[WIDE_TXS + 1]->out->[0] ], FAN_TXS, 2_000_000);
$parent->received_time = 3000;
my @children;
foreach my $i (0 .. FAN_TXS - 1) {
    push @children, make_tx_io([ $parent->out->[$i] ], 1, 400_000 + $i);
    $children[-1]->received_time = 3001 + $i;
}
@chosen = choose();
%chosen = map { $_->hash => 1 } @chosen;
ok($chosen{$parent->hash}, "the parent of many transactions is chosen");
is(scalar(grep { $chosen{$_->hash} } @children), FAN_TXS, "...and all its children");
$mempool_txs += FAN_TXS + 1;
cmp_ok($count{_pkg_dfs}, '<=', 200 * $mempool_txs,
    "the packages are built in $count{_pkg_dfs} steps for $mempool_txs transactions");
cmp_ok($count{_cmp_entry}, '<=', 100 * $mempool_txs,
    "the packages are compared $count{_cmp_entry} times for $mempool_txs transactions");

done_testing();
