#! /usr/bin/env perl
use warnings;
use strict;

# Balance, received amount and statistics for a list of addresses by one request:
# QBitcoin::Utils addresses_balance(), addresses_received(), addresses_stats(),
# rest /api/addresses/<list>.
# The outputs of the addresses are in the database, in the blocks in memory and in the mempool.

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use HTTP::Request;
use HTTP::Response;
use Cpanel::JSON::XS;
use QBitcoin::Test::ORM;
use QBitcoin::Test::BlockSerialize;
use QBitcoin::Test::Send qw(send_block send_tx);
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::Block;
use QBitcoin::REST;
use QBitcoin::ProtocolState qw(blockchain_synced mempool_synced);
use QBitcoin::Script::OpCodes qw(:OPCODES);
use QBitcoin::Script qw(op_pushdata);
use QBitcoin::Crypto qw(hash160);
use QBitcoin::Address qw(address_by_hash);
use QBitcoin::Utils qw(address_balance address_received addresses_balance addresses_received addresses_stats);

$config->{regtest} = 1;

my $JSON = Cpanel::JSON::XS->new;

my $protocol_module = Test::MockModule->new('QBitcoin::Protocol');
$protocol_module->mock('send_message', sub { 1 });
my $transaction_module = Test::MockModule->new('QBitcoin::Transaction');
$transaction_module->mock('validate_coinbase', sub { 0 });
my $block_module = Test::MockModule->new('QBitcoin::Block');
$block_module->mock('static_reward', sub { 0 });

my $sent;
my $rest_module = Test::MockModule->new('QBitcoin::REST');
$rest_module->mock('send', sub { $sent = $_[1]; 0 });

sub rest {
    my ($path) = @_;
    $sent = undef;
    my $rest = bless {}, 'QBitcoin::REST';
    $rest->process_request(HTTP::Request->new(GET => "http://localhost$path"));
    my $response = HTTP::Response->parse($sent);
    my $content = ($response->content_type // "") eq "application/json"
        ? $JSON->decode($response->content) : $response->content;
    return ($response->code, $content);
}

# D never has transactions, E is not known at all
my %script = map { $_ => op_pushdata("address $_") . OP_DROP . OP_1 } qw(A B C D E);
my %address = map { $_ => address_by_hash(hash160($script{$_})) } keys %script;
my @addresses = map { $address{$_} } sort keys %address;

# Amounts by the name of the address for the list of minconf
sub amounts {
    my ($func, @minconf) = @_;
    my %amounts;
    foreach my $minconf (@minconf) {
        my $result = $func->(\@addresses, $minconf);
        push @{$amounts{$_}}, $result->{$address{$_}} foreach keys %address;
    }
    return \%amounts;
}

sub stats {
    my $stats = addresses_stats(\@addresses);
    my %sums;
    foreach my $name (keys %address) {
        my $address_stats = $stats->{$address{$name}};
        $sums{$name} = [ map { @$_{qw(funded_txo_sum funded_txo_count spent_txo_sum spent_txo_count tx_count)} } @$address_stats{qw(chain_stats mempool_stats)} ];
    }
    return \%sums;
}

# The same for each address requested alone
sub check_alone {
    my ($state) = @_;
    my $ok = 1;
    foreach my $minconf (0 .. 12) {
        my $balance  = addresses_balance(\@addresses, $minconf);
        my $received = addresses_received(\@addresses, $minconf);
        foreach my $address (@addresses) {
            $ok &&= $balance->{$address}  == address_balance($address, $minconf);
            $ok &&= $received->{$address} == address_received($address, $minconf);
        }
    }
    my $stats = addresses_stats(\@addresses);
    $ok &&= $JSON->canonical->encode($stats->{$_}) eq $JSON->canonical->encode(addresses_stats([ $_ ])->{$_}) foreach @addresses;
    ok($ok, "$state: an address in the list has the same amounts as it has alone");
}

# Each block pays 100*N by its Nth new output
my (%paid, $weight);
sub pay_block {
    my ($height, $to, @tx) = @_;
    push @tx, map { $paid{$_}->[$height] = send_tx(0, undef, $script{$_}) } @$to;
    return send_block($height, "a$height", $height ? "a" . ($height - 1) : undef, $weight += 10, @tx);
}

pay_block(0, [qw(A)]);                                             # A 100
pay_block(1, [qw(A B)]);                                           # A 200, B 300
pay_block(2, [qw(A B)]);                                           # A 400, B 500
pay_block(3, [qw(A)], send_tx(0, $paid{A}->[1], $script{B}));      # A 700, A 200 -> B
pay_block($_, [qw(A B)]) foreach 4 .. 6;                           # A 800, B 900, A 1000, B 1100, A 1200, B 1300
pay_block(7, [qw(A B)], send_tx(0, $paid{A}->[6], $script{A}));    # A 1500, B 1600, A 1200 -> A
pay_block(8, [qw(A)], send_tx(0, $paid{B}->[2], $script{C}));      # A 1800, B 500 -> C
pay_block(9, [qw(A B)]);                                           # A 1900, B 2000
pay_block(10, [qw(A)], send_tx(0, $paid{B}->[9], $script{C}));     # A 2200, B 2000 -> C
blockchain_synced(1);
mempool_synced(1);
is(QBitcoin::Block->blockchain_height, 10, "the blocks are received");

my %chain_balance = (
    A => [ 11600, 11600, 9400, 5700, 2000, 0 ],
    B => [ 5400, 5400, 5400, 5400, 1400, 0 ],
    C => [ 2500, 2500, 500, 0, 0, 0 ],
    D => [ 0, 0, 0, 0, 0, 0 ],
    E => [ 0, 0, 0, 0, 0, 0 ],
);
my %chain_received = (
    A => [ 13000, 13000, 10800, 7100, 2200, 0 ],
    B => [ 7900, 7900, 7900, 5900, 1900, 0 ],
    C => [ 2500, 2500, 500, 0, 0, 0 ],
    D => [ 0, 0, 0, 0, 0, 0 ],
    E => [ 0, 0, 0, 0, 0, 0 ],
);
my %chain_stats = (
    A => [ 13000, 12, 1400, 2, 13 ],
    B => [ 7900, 8, 2500, 2, 10 ],
    C => [ 2500, 2, 0, 0, 2 ],
    D => [ 0, 0, 0, 0, 0 ],
    E => [ 0, 0, 0, 0, 0 ],
);
my @minconf = (0, 1, 2, 4, 7, 12);
my $no_mempool = { map { $_ => [ @{$chain_stats{$_}}, 0, 0, 0, 0, 0 ] } keys %chain_stats };

is_deeply(amounts(\&addresses_balance, @minconf), \%chain_balance, "balance, the blocks are in memory");
is_deeply(amounts(\&addresses_received, @minconf), \%chain_received, "received, the blocks are in memory");
is_deeply(stats(), $no_mempool, "stats, the blocks are in memory");
check_alone("the blocks are in memory");

QBitcoin::Block->best_block($_)->store() foreach 0 .. 5;
is(QBitcoin::Block->max_db_height, 5, "a part of the blocks is stored");
QBitcoin::RedeemScript->store(hash160($script{D}));
is_deeply(amounts(\&addresses_balance, @minconf), \%chain_balance, "balance, a part of the blocks is stored");
is_deeply(amounts(\&addresses_received, @minconf), \%chain_received, "received, a part of the blocks is stored");
is_deeply(stats(), $no_mempool, "stats, a part of the blocks is stored");
check_alone("a part of the blocks is stored");

my $mempool_tx = send_tx(0, $paid{A}->[4], $script{C});            # A 800 -> C
ok($mempool_tx && send_tx(0, $mempool_tx, $script{A}), "mempool: C 800 -> A");
ok(send_tx(0, $paid{A}->[10], $script{B}), "mempool: A 2200 -> B");
ok(send_tx(0, $paid{B}->[1], $script{B}), "mempool: B 300 -> B");

# The mempool spends the confirmed outputs for any minconf
my %balance = (
    A => [ 9400, 8600, 8600, 4900, 1200, 0 ],
    B => [ 7600, 5100, 5100, 5100, 1100, 0 ],
    C => [ 2500, 2500, 500, 0, 0, 0 ],
    D => [ 0, 0, 0, 0, 0, 0 ],
    E => [ 0, 0, 0, 0, 0, 0 ],
);
my %received = map { $_ => [ @{$chain_received{$_}} ] } keys %chain_received;
($received{A}->[0], $received{B}->[0], $received{C}->[0]) = (13800, 10400, 3300);
my %stats = (
    A => [ @{$chain_stats{A}}, 800, 1, 3000, 2, 3 ],
    B => [ @{$chain_stats{B}}, 2500, 2, 300, 1, 2 ],
    C => [ @{$chain_stats{C}}, 800, 1, 800, 1, 2 ],
    D => [ @{$chain_stats{D}}, 0, 0, 0, 0, 0 ],
    E => [ @{$chain_stats{E}}, 0, 0, 0, 0, 0 ],
);
is_deeply(amounts(\&addresses_balance, @minconf), \%balance, "balance with the mempool");
is_deeply(amounts(\&addresses_received, @minconf), \%received, "received with the mempool");
is_deeply(stats(), \%stats, "stats with the mempool");
check_alone("with the mempool");

QBitcoin::Block->best_block($_)->store() foreach 6 .. 10;
is(QBitcoin::Block->max_db_height, 10, "all the blocks are stored");
is_deeply(amounts(\&addresses_balance, @minconf), \%balance, "balance, the blocks are stored");
is_deeply(amounts(\&addresses_received, @minconf), \%received, "received, the blocks are stored");
is_deeply(stats(), \%stats, "stats, the blocks are stored");
check_alone("the blocks are stored");

# More addresses than one sql query takes
my @many = map { address_by_hash(hash160("unused address $_")) } 1 .. 2 * QBitcoin::Utils::SQL_IN_LIMIT();
QBitcoin::RedeemScript->store(hash160("unused address $_")) foreach 1 .. 2 * QBitcoin::Utils::SQL_IN_LIMIT();
my $many_balance = addresses_balance([ @many, @addresses ], 1);
is(scalar(keys %$many_balance), @many + @addresses, "a long list of addresses");
is_deeply([ @$many_balance{@address{qw(A B C)}} ], [ 8600, 5100, 2500 ], "balance in a long list of addresses");
my $many_stats = addresses_stats([ @addresses, @many ]);
is($many_stats->{$address{A}}->{chain_stats}->{tx_count}, 13, "stats in a long list of addresses");

# An address with an incorrect checksum
my $incorrect = $address{A};
substr($incorrect, -1, 1) = substr($incorrect, -1, 1) eq "1" ? "2" : "1";
is_deeply(addresses_balance([ $address{A}, $incorrect, $address{A} ], 0), { $address{A} => 9400 }, "an incorrect address is skipped");

# --- REST ---

my ($code, $list) = rest("/api/addresses/" . join(",", @addresses));
is($code, 200, "rest: stats for a list of addresses");
is_deeply([ sort keys %$list ], [ sort @addresses ], "rest: all the addresses are in the response");
foreach my $name (sort keys %address) {
    my ($address_code, $alone) = rest("/api/address/$address{$name}");
    is($address_code, 200, "rest: stats for the address $name");
    is_deeply($list->{$address{$name}}, $alone, "rest: the address $name in the list is the same");
}
is_deeply($list->{$address{B}}, {
    chain_stats   => { funded_txo_sum => 7900, funded_txo_count => 8, spent_txo_sum => 2500, spent_txo_count => 2, tx_count => 10 },
    mempool_stats => { funded_txo_sum => 2500, funded_txo_count => 2, spent_txo_sum => 300, spent_txo_count => 1, tx_count => 2 },
    tokens        => {},
}, "rest: stats of an address");
is((rest("/api/addresses/$address{A},$incorrect"))[0], 404, "rest: an address with an incorrect checksum");
is((rest("/api/addresses/$address{A},abc"))[0], 404, "rest: not an address in the list");
is((rest("/api/addresses/$address{A}/utxo"))[0], 404, "rest: no requests under the list");
is((rest("/api/addresses"))[0], 404, "rest: no list");
is((rest("/api/addresses/" . join(",", ($address{A}) x (MAX_ADDRESSES_PER_REQUEST + 1))))[0], 400, "rest: too many addresses");
is((rest("/api/addresses/" . join(",", @many[0 .. MAX_ADDRESSES_PER_REQUEST - 1])))[0], 200, "rest: the maximum number of addresses");

done_testing();
