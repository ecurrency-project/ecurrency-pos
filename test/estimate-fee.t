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
use QBitcoin::Test::Send qw(send_block send_tx send_raw_tx);
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::ProtocolState qw(blockchain_synced mempool_synced);
use QBitcoin::MinFee qw(min_fee MIN_FEE FEE_LINEAR_SIZE);
use QBitcoin::Block;
use QBitcoin::Transaction;
use QBitcoin::Mempool;
use QBitcoin::Utils qw(estimate_fee target_tx_size);

# A queue of large transactions paying the floor rate and a few small ones paying more,
# on top of a small block. A block with a large transaction needs much more than the floor
# rate from all its transactions, so the large ones wait for the only slot for a transaction
# below min_fee, and only in a block without other paid transactions.
# The transaction paid by the estimate must enter the next block as a paying one.
# The estimate for several blocks counts the transactions which leave the mempool before,
# and the economical one counts also the reduction of min_fee with each block.

use constant {
    STAKE_SIZE => 176,
    SMALL_SIZE => 207,
    LARGE_SIZE => 28700,
    QUEUE_LEN  => 20,
    AHEAD_LEN  => 3,
};

#$config->{debug} = 1;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
$config->{regtest} = 1;

my %size; # tx hash => size, for the transactions which are not small
my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
$transaction_module->mock('coins_created', sub { $_[0]->{coins_created} //= @{$_[0]->in} ? 0 : sum0(map { $_->value } @{$_[0]->out}) });
$transaction_module->mock('serialize_coinbase', sub { "\x00" });
$transaction_module->mock('deserialize_coinbase', sub { unpack("C", shift->get(1)) });
$transaction_module->mock('size', sub : lvalue {
    my $tx = $_[0];
    $tx->{size} = defined($tx->{hash}) && $size{$tx->{hash}} // (($tx->{fee} // 0) < 0 ? STAKE_SIZE : SMALL_SIZE);
    $tx->{size};
});

my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

blockchain_synced(1);
mempool_synced(1);

sub send_sized_tx {
    my ($size, $fee, $prev_tx) = @_;
    my $tx = make_tx($prev_tx, $fee);
    $size{$tx->hash} = $size;
    return send_raw_tx($tx);
}

sub fee_by_rate {
    my ($fee_per_kb, $size) = @_;
    return int(($fee_per_kb * $size + 1023) / 1024);
}

# The estimate for a transaction of $tx_size to be confirmed within $target blocks
sub estimate {
    my ($tx_size, $target, $economical) = @_;
    $target //= 1;
    my ($fee_per_kb, $error) = estimate_fee($tx_size, $economical, $target);
    return ($fee_per_kb && $fee_per_kb->{$target}, $error);
}

send_block(0, "a0", undef, 50, send_tx(0, undef));
# Confirmed coins for the transactions of the test; the output value grows with each
# transaction made, skip the ones which are not enough for the fee of a large transaction
make_tx(undef, 0) foreach 1 .. 30;
my @coins = map { send_tx(0, undef) } 1 .. QUEUE_LEN + 90;
send_block(1, "a1", "a0", 52, @coins);
is(QBitcoin::Block->blockchain_height, 1, "Block with coins accepted");
# The best block is a small one with min_fee on the floor
my $stake = send_tx(-1, shift @coins);
send_block(2, "a2", "a1", 54, $stake, send_tx(fee_by_rate(MIN_FEE, SMALL_SIZE), shift @coins));
my $best_block = QBitcoin::Block->best_block;
is($best_block->height, 2, "Small block accepted");
is($best_block->size, STAKE_SIZE + SMALL_SIZE, "Small block size");
is($best_block->min_fee, MIN_FEE, "Small block min_fee is on the floor");

my $queue_fee = fee_by_rate(MIN_FEE, LARGE_SIZE);
my $queue_rate = int($queue_fee * 1024 / LARGE_SIZE);
my @queue = map { send_sized_tx(LARGE_SIZE, $queue_fee, shift @coins) } 1 .. QUEUE_LEN;
my $small_fee = fee_by_rate(MIN_FEE, SMALL_SIZE);
my $small_rate = int($small_fee * 1024 / SMALL_SIZE);
my @small = map { send_tx($small_fee, shift @coins) } 1 .. 3;
is(scalar(QBitcoin::Transaction->mempool_list), @queue + @small, "All transactions are in the mempool");
cmp_ok($small_rate, '>', $queue_rate, "Small transactions pay more than the queue");

my $block_time = $best_block->time + BLOCK_INTERVAL * FORCE_BLOCKS;

sub next_block_txs {
    return QBitcoin::Mempool->choose_for_block(STAKE_SIZE, $block_time, $best_block, 1);
}

sub next_block_min_fee {
    return min_fee($best_block, STAKE_SIZE + sum0(map { $_->size } @_));
}

# The shape of the problem: a queued transaction does not pay min_fee of the block it is in
{
    my @chosen = next_block_txs();
    my $min_fee = next_block_min_fee(@chosen);
    my @paying = grep { int($_->fee * 1024 / $_->size) >= $min_fee } @chosen;
    my %queued = map { $_->hash => 1 } @queue;
    is(scalar(grep { $queued{$_->hash} } @paying), 0, "No queued transaction enters the next block as a paying one");
    cmp_ok(min_fee($best_block, STAKE_SIZE + LARGE_SIZE), '>', $queue_rate, "Block with a large transaction needs more than the queue pays");
}

# Without the transaction size the estimate is for the size which depends on the target:
# for a large transaction in the next block and for smaller ones in the blocks after it.
# The queue holds the mempool for many blocks, and the best block is small, so the rate
# depends on the size much
{
    my @targets = (1 .. 6, 25, 1008);
    my @tx_size = (FEE_LINEAR_SIZE, 8192, 2048, 512);
    is_deeply([ map { target_tx_size($_) } @targets ], [ @tx_size, (512) x 4 ], "Transaction size by the target");
    foreach my $economical (0, 1) {
        my $mode = $economical ? "economical" : "conservative";
        my ($estimate) = estimate_fee(undef, $economical, @targets);
        my %by_size = map { $_ => (estimate_fee(target_tx_size($_), $economical, $_))[0]->{$_} } @targets;
        is_deeply($estimate, \%by_size, "$mode: the estimate without the size is the estimate for the size of the target");
        is(scalar(grep { $estimate->{$targets[$_]} > $estimate->{$targets[$_ - 1]} } 1 .. $#targets), 0,
            "$mode: the estimate without the size does not grow with the target");
        cmp_ok($estimate->{1}, '>', $estimate->{2}, "$mode: the next block is estimated for a larger transaction than the second one");
        cmp_ok($estimate->{2}, '>', $estimate->{4}, "$mode: the second block is estimated for a larger transaction than the fourth one");
        is($estimate->{6}, $estimate->{4}, "$mode: the same transaction size for the targets from the fourth one");
        is($estimate->{1008}, MIN_FEE, "$mode: the floor rate for a small transaction after the queue");
        my ($sized) = estimate_fee(FEE_LINEAR_SIZE, $economical, @targets);
        is($sized->{1}, $estimate->{1}, "$mode: the estimate for the next block is for the largest of these sizes");
        cmp_ok($sized->{4}, '>', $estimate->{4}, "$mode: the estimate with the size does not depend on the target this way");
        note("$mode estimate without the size: " . join(", ", map { "$_: $estimate->{$_}" } @targets));
    }
}

# Pay for a transaction of $tx_size by the estimate for $estimate_size and check that
# it is chosen for the next block and pays not less than min_fee of this block
sub check_estimate {
    my ($name, $estimate_size, $tx_size) = @_;
    my ($fee_per_kb, $error) = estimate($estimate_size);
    is($error, undef, "$name: no error");
    my $fee = fee_by_rate($fee_per_kb, $tx_size);
    my $tx = send_sized_tx($tx_size, $fee, shift @coins);
    my @chosen = next_block_txs();
    ok(scalar(grep { $_->hash eq $tx->hash } @chosen), "$name: chosen for the next block with fee rate $fee_per_kb");
    cmp_ok(int($fee * 1024 / $tx_size), '>=', next_block_min_fee(@chosen), "$name: pays min_fee of the next block");
    QBitcoin::Transaction->get($tx->hash)->drop;
    return $fee_per_kb;
}

my $small_estimate = check_estimate("small transaction", SMALL_SIZE, SMALL_SIZE);
my $large_estimate = check_estimate("large transaction", LARGE_SIZE, LARGE_SIZE);
cmp_ok($small_estimate, '<', $large_estimate, "Large transaction needs higher fee rate than the small one");
cmp_ok($large_estimate, '>', $queue_rate, "The estimate is not the rate of the queue");
my ($default_estimate) = estimate();
cmp_ok($default_estimate, '>=', $large_estimate, "The estimate without the size is not less than for a large transaction");
cmp_ok(FEE_LINEAR_SIZE, '>=', LARGE_SIZE, "The large transaction is within the default size");
check_estimate("large transaction by the default estimate", undef, LARGE_SIZE);
check_estimate("small transaction by the default estimate", undef, SMALL_SIZE);
check_estimate("two large transactions size", 2 * LARGE_SIZE, 2 * LARGE_SIZE);

# The block with the transaction paid by the estimate is valid, and the estimate
# follows the new best block
{
    my ($fee_per_kb) = estimate(LARGE_SIZE);
    my $fee = fee_by_rate($fee_per_kb, LARGE_SIZE);
    my $tx = send_sized_tx(LARGE_SIZE, $fee, shift @coins);
    my @chosen = next_block_txs();
    my $reward = QBitcoin::Block->reward($best_block, sum0(map { $_->fee } @chosen), $block_time);
    my $stake = send_tx(-$reward, shift @coins);
    send_block(3, "a3", "a2", 56, $stake, @chosen);
    $best_block = QBitcoin::Block->best_block;
    is($best_block->height, 3, "Block with the transaction paid by the estimate accepted");
    ok(defined(QBitcoin::Transaction->get($tx->hash)->block_height), "The transaction is confirmed");
    cmp_ok(int($fee * 1024 / LARGE_SIZE), '>=', $best_block->min_fee, "The transaction pays min_fee of its block");
    $block_time = $best_block->time + BLOCK_INTERVAL * FORCE_BLOCKS;
    check_estimate("large transaction after a large block", LARGE_SIZE, LARGE_SIZE);
    check_estimate("small transaction after a large block", SMALL_SIZE, SMALL_SIZE);
}

# Generate the next block of the mempool transactions
sub generate_block {
    my @chosen = next_block_txs();
    my $reward = QBitcoin::Block->reward($best_block, sum0(map { $_->fee } @chosen), $block_time);
    my $stake = send_tx(-$reward, shift @coins);
    my $height = $best_block->height + 1;
    send_block($height, "a$height", "a" . ($height - 1), 50 + 2 * $height, $stake, @chosen);
    $best_block = QBitcoin::Block->best_block;
    is($best_block->height, $height, "Block $height generated");
    $block_time = $best_block->time + BLOCK_INTERVAL * FORCE_BLOCKS;
}

# Pay for a large transaction by the estimate for $target blocks and generate the blocks:
# the transaction must be confirmed within $target blocks as a paying one
sub check_target {
    my ($name, $target, $economical) = @_;
    my ($fee_per_kb, $error) = estimate(LARGE_SIZE, $target, $economical);
    is($error, undef, "$name: no error");
    my $fee = fee_by_rate($fee_per_kb, LARGE_SIZE);
    my $tx = send_sized_tx(LARGE_SIZE, $fee, shift @coins);
    my $blocks = 0;
    while ($blocks < $target) {
        generate_block();
        $blocks++;
        last if defined(QBitcoin::Transaction->get($tx->hash)->block_height);
    }
    ok(defined(QBitcoin::Transaction->get($tx->hash)->block_height),
        "$name: confirmed in $blocks blocks of $target with fee rate $fee_per_kb");
    cmp_ok(int($fee * 1024 / LARGE_SIZE), '>=', $best_block->min_fee, "$name: pays min_fee of its block");
    return $blocks;
}

# Large transactions which pay for a block with one of them are before us: they leave the
# mempool one per block, and min_fee for a block with a large transaction reduces meanwhile
foreach my $economical (0, 1) {
    my $mode = $economical ? "economical" : "conservative";
    my $block_fee = min_fee($best_block, STAKE_SIZE + LARGE_SIZE);
    my $ahead_rate = $block_fee + 2;
    cmp_ok(min_fee($best_block, STAKE_SIZE + 2 * LARGE_SIZE), '>', $ahead_rate, "$mode: two large transactions do not fit a block");
    send_sized_tx(LARGE_SIZE, fee_by_rate($ahead_rate, LARGE_SIZE), shift @coins) foreach 1 .. AHEAD_LEN;
    my @conservative = map { (estimate(LARGE_SIZE, $_, 0))[0] } 1 .. AHEAD_LEN + 2;
    my @economical   = map { (estimate(LARGE_SIZE, $_, 1))[0] } 1 .. AHEAD_LEN + 2;
    is($economical[0], $conservative[0], "$mode: the estimate for the next block does not depend on the mode");
    cmp_ok($conservative[0], '>', $ahead_rate, "$mode: the next block needs more than the transactions before us pay");
    is($conservative[AHEAD_LEN - 1], $conservative[0], "$mode: the same while they are in the mempool");
    is($conservative[AHEAD_LEN], $block_fee, "$mode: conservative estimate after them is min_fee by the best block");
    cmp_ok($economical[AHEAD_LEN], '<', $conservative[AHEAD_LEN], "$mode: economical estimate counts min_fee reduction");
    foreach my $n (1 .. AHEAD_LEN + 1) {
        cmp_ok($conservative[$n], '<=', $conservative[$n - 1], "$mode: conservative estimate does not grow with the target " . ($n + 1));
        cmp_ok($economical[$n], '<=', $economical[$n - 1], "$mode: economical estimate does not grow with the target " . ($n + 1));
        cmp_ok($economical[$n], '<=', $conservative[$n], "$mode: economical estimate is not above the conservative one for the target " . ($n + 1));
    }
    is(check_target("$mode estimate after the transactions before us", AHEAD_LEN + 1, $economical), AHEAD_LEN + 1,
        "$mode: confirmed after the transactions which pay more");
}

# The rate of a paying transaction of $tx_size in a block after an empty one with min_fee on the floor
sub quiet_rate {
    my ($tx_size) = @_;
    my $empty_block = QBitcoin::Block->new(size => STAKE_SIZE, min_fee => MIN_FEE);
    my $rate = min_fee($empty_block, STAKE_SIZE + $tx_size);
    return $rate > MIN_FEE ? $rate : MIN_FEE;
}

# Generate blocks until the mempool is empty, $blocks at most
sub generate_mempool {
    my ($blocks) = @_;
    generate_block() while QBitcoin::Transaction->mempool_list && $blocks-- > 0;
    is(scalar(QBitcoin::Transaction->mempool_list), 0, "The mempool is empty");
}

my $quiet_rate = quiet_rate(LARGE_SIZE);
cmp_ok($quiet_rate, '>', MIN_FEE, "Large transaction after an empty block needs more than the floor rate");
is(quiet_rate(SMALL_SIZE), MIN_FEE, "Small transaction after an empty block is paid by the floor rate");

# The queued transactions leave the mempool one per block. No transaction is before us after
# the last of them, and the estimate is not above the rate which fits after an empty block
{
    my $mempool_size = QBitcoin::Transaction->mempool_list;
    cmp_ok($mempool_size, '>', 1, "Transactions of the queue are in the mempool");
    my @targets = 1 .. $mempool_size + 10;
    foreach my $economical (0, 1) {
        my $mode = $economical ? "economical" : "conservative";
        my ($estimate) = estimate_fee(LARGE_SIZE, $economical, @targets);
        is(scalar(grep { $estimate->{$_} > $estimate->{$_ - 1} } @targets[1 .. $#targets]), 0,
            "$mode: the estimate does not grow with the target");
        cmp_ok($estimate->{$mempool_size + 1}, '<=', $quiet_rate, "$mode: the estimate after the queue is not above the rate after an empty block");
        cmp_ok($estimate->{$mempool_size + 1}, '>=', MIN_FEE, "$mode: the estimate after the queue is not below the floor rate");
        is($estimate->{$targets[-1]}, $estimate->{$mempool_size + 1}, "$mode: the same for the next targets");
    }
    generate_mempool($mempool_size);
}

# Transactions which pay much fill the next block: more than the rate after an empty block is
# needed to be in it, and this rate is the estimate for the blocks after them
{
    my $paying_fee = fee_by_rate(10 * $quiet_rate, LARGE_SIZE);
    my $paying = 0;
    while ((estimate(LARGE_SIZE))[0] <= $quiet_rate && $paying++ < 8) {
        send_sized_tx(LARGE_SIZE, $paying_fee, shift @coins);
    }
    foreach my $economical (0, 1) {
        my $mode = $economical ? "economical" : "conservative";
        my ($estimate) = estimate_fee(LARGE_SIZE, $economical, 1, 2, 3, 1008);
        cmp_ok($estimate->{1}, '>', $quiet_rate, "$mode: the block with $paying paying transactions needs more than the rate after an empty block");
        is($estimate->{2}, $quiet_rate, "$mode: the rate after an empty block for the block after them");
        is($estimate->{3}, $quiet_rate, "$mode: the same for the third block");
        is($estimate->{1008}, $quiet_rate, "$mode: the same for a far target");
        my ($small) = estimate_fee(SMALL_SIZE, $economical, 2);
        is($small->{2}, MIN_FEE, "$mode: the floor rate for a small transaction after them");
    }
    my $tx = send_sized_tx(LARGE_SIZE, fee_by_rate($quiet_rate, LARGE_SIZE), shift @coins);
    generate_mempool(2);
    ok(defined(QBitcoin::Transaction->get($tx->hash)->block_height), "The transaction paid by the estimate for two blocks is confirmed in two blocks");
}

# The rate after an empty block is enough to pay min_fee after any block: check it after
# the smallest one, of a single small transaction
{
    send_tx($small_fee, shift @coins);
    generate_mempool(1);
    is($best_block->size, STAKE_SIZE + SMALL_SIZE, "Block of a small transaction");
    my ($estimate) = estimate_fee(LARGE_SIZE, 0, 1, 2, 1008);
    cmp_ok($estimate->{1}, '<=', $quiet_rate, "Empty mempool: the estimate for the next block is not above the rate after an empty block");
    cmp_ok($estimate->{1}, '>', MIN_FEE, "Empty mempool: the estimate for the next block is above the floor rate");
    is($estimate->{2}, $estimate->{1}, "Empty mempool: the same estimate for the second block");
    is($estimate->{1008}, $estimate->{1}, "Empty mempool: the same estimate for a far target");
    my $fee = fee_by_rate($quiet_rate, LARGE_SIZE);
    my $tx = send_sized_tx(LARGE_SIZE, $fee, shift @coins);
    generate_mempool(1);
    ok(defined(QBitcoin::Transaction->get($tx->hash)->block_height), "Empty mempool: the transaction paid by the rate after an empty block is confirmed");
    cmp_ok($best_block->min_fee, '>', MIN_FEE, "Empty mempool: min_fee of its block is above the floor");
    cmp_ok(int($fee * 1024 / LARGE_SIZE), '>=', $best_block->min_fee, "Empty mempool: it pays min_fee of its block");
}

done_testing();
