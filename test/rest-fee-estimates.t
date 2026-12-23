#! /usr/bin/env perl
use warnings;
use strict;

# rest /api/fee-estimates and /api/fee-estimates/<tx_size>: fee rates in satoshi per byte
# by the confirmation target, for a transaction of the default or of the given size

use FindBin '$Bin';
use lib ("$Bin/../lib", "$Bin/lib");

use Test::More;
use Test::MockModule;
use HTTP::Request;
use HTTP::Response;
use Cpanel::JSON::XS;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::REST;

$config->{regtest} = 1;

my $JSON = Cpanel::JSON::XS->new;

my $sent;
my @estimate_args;
my $estimate_error;
my $rest_module = Test::MockModule->new('QBitcoin::REST');
$rest_module->mock('send', sub { $sent = $_[1]; 0 });
# The estimate is in satoshi per 1024 bytes
$rest_module->mock('estimate_fee', sub {
    my ($tx_size, $economical, @targets) = @_;
    @estimate_args = ($tx_size, $economical);
    return (undef, $estimate_error) if $estimate_error;
    return ({ map { $_ => $_ == 1 ? 4096 : 512 } @targets }, undef);
});

sub rest {
    my ($path) = @_;
    $sent = undef;
    @estimate_args = ();
    my $rest = bless {}, 'QBitcoin::REST';
    $rest->process_request(HTTP::Request->new(GET => "http://localhost$path"));
    my $response = HTTP::Response->parse($sent);
    my $content = ($response->content_type // "") eq "application/json"
        ? $JSON->decode($response->content) : $response->content;
    return ($response->code, $content, $response->message);
}

my @targets = (1 .. 25, 144, 504, 1008);

{
    my ($code, $res) = rest("/api/fee-estimates");
    is($code, 200, "fee-estimates: ok");
    is_deeply([ sort { $a <=> $b } keys %$res ], \@targets, "fee-estimates: targets");
    is($res->{1}, 4, "fee-estimates: satoshi per byte for the next block");
    is($res->{1008}, 0.5, "fee-estimates: satoshi per byte for a far target");
    is($estimate_args[0], undef, "fee-estimates: default transaction size");
    ok(!$estimate_args[1], "fee-estimates: conservative estimate");
}

{
    my ($code, $res) = rest("/api/fee-estimates/2000");
    is($code, 200, "fee-estimates with the size: ok");
    is_deeply([ sort { $a <=> $b } keys %$res ], \@targets, "fee-estimates with the size: the same targets");
    is($res->{1}, 4, "fee-estimates with the size: satoshi per byte");
    is($estimate_args[0], 2000, "fee-estimates with the size: the size is passed to the estimate");
    ok(!$estimate_args[1], "fee-estimates with the size: conservative estimate");
}

{
    my ($code) = rest("/api/fee-estimates/" . MAX_TX_SIZE);
    is($code, 200, "fee-estimates: the largest transaction size");
    is($estimate_args[0], MAX_TX_SIZE, "fee-estimates: the largest size is passed to the estimate");
    ($code, undef, my $message) = rest("/api/fee-estimates/" . (MAX_TX_SIZE + 1));
    is($code, 400, "fee-estimates: too large transaction size");
    like($message, qr/too large/, "fee-estimates: error message for too large size");
    is(scalar(@estimate_args), 0, "fee-estimates: no estimate for too large size");
}

foreach my $bad ("0", "abc", "-1", "1.5", "0x10", "1e3", "2000/1", "99999999999999999999") {
    my ($code) = rest("/api/fee-estimates/$bad");
    is($code, 404, "fee-estimates: incorrect size $bad");
    is(scalar(@estimate_args), 0, "fee-estimates: no estimate for incorrect size $bad");
}

{
    $estimate_error = "Blockchain is not synced";
    my ($code, undef, $message) = rest("/api/fee-estimates/2000");
    is($code, 503, "fee-estimates: error of the estimate");
    like($message, qr/not synced/, "fee-estimates: error message of the estimate");
}

done_testing();
