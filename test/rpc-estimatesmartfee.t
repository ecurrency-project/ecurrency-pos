#! /usr/bin/env perl
use warnings;
use strict;

# RPC command estimatesmartfee: estimate_fee gives satoshi per kilobyte,
# the command answers in coins per kilobyte

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use QBitcoin::Test::ORM;
use QBitcoin::Const;
use QBitcoin::RPC::Const;
use QBitcoin::Config;

$config->{regtest} = 1;

# Minimal RPC handler for testing cmd_* without the HTTP layer (see wallet-password.t)
{
    package TestRPC;
    use warnings;
    use strict;
    use QBitcoin::Accessors qw(mk_accessors);
    use Role::Tiny::With;
    with 'QBitcoin::RPC::Validate';
    with 'QBitcoin::RPC::Commands';
    mk_accessors(qw(cmd args _rpc_result _rpc_error _rpc_error_code));
    sub new { bless {}, shift }
    sub response_ok    { $_[0]->_rpc_result($_[1] // "ok"); 0 }
    sub response_error { $_[0]->_rpc_error($_[1]); $_[0]->_rpc_error_code($_[2]); -1 }
}

sub rpc {
    my ($cmd, @args) = @_;
    my $rpc = TestRPC->new;
    $rpc->cmd($cmd);
    $rpc->args(\@args);
    my $func = "cmd_$cmd";
    $rpc->$func;
    return $rpc;
}

my @asked;
my $commands_module = Test::MockModule->new('QBitcoin::RPC::Commands');
$commands_module->mock('estimate_fee', sub {
    my ($tx_size, $economical, @targets) = @_;
    push @asked, [ $tx_size, $economical ? 1 : 0, @targets ];
    return ({ map { $_ => 40 } @targets }, undef);
});

my $result = rpc('estimatesmartfee', 6)->_rpc_result;
is($result->{feerate} * DENOMINATOR, 40, "the fee rate is in coins per kilobyte");
$result = rpc('estimatesmartfee', 2, "economical", 30000)->_rpc_result;
is($result->{feerate} * DENOMINATOR, 40, "the same with the mode and the transaction size");
is_deeply(\@asked, [ [ undef, 0, 6 ], [ 30000, 1, 2 ] ], "the size, the mode and the target are passed to the estimate");

my $rpc = rpc('estimatesmartfee', 6, "economical", MAX_TX_SIZE + 1);
is($rpc->_rpc_error_code, ERR_INVALID_REQUEST, "transaction size above the limit is refused");

done_testing();
