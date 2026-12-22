package QBitcoin::ProtocolState;
use warnings;
use strict;

my $mempool_synced;
my $blockchain_synced;
my $btc_synced;
my $sync_peer;
my $skip_scripts;
my $last_qbt_data_time;
my $last_peer_block_time;

use Exporter qw(import);
our @EXPORT_OK = qw(mempool_synced blockchain_synced btc_synced sync_peer skip_scripts last_qbt_data_time last_peer_block_time);

sub mempool_synced {
    if (@_) {
        $mempool_synced = $_[0];
    }
    return $mempool_synced;
}

sub blockchain_synced {
    if (@_) {
        $blockchain_synced = $_[0];
    }
    return $blockchain_synced;
}

sub btc_synced {
    if (@_) {
        $btc_synced = $_[0];
    }
    return $btc_synced;
}

sub skip_scripts {
    if (@_) {
        $skip_scripts = $_[0];
    }
    return $skip_scripts;
}

sub sync_peer {
    if (@_) {
        $sync_peer = $_[0];
    }
    return $sync_peer;
}

sub last_qbt_data_time {
    if (@_) {
        $last_qbt_data_time = $_[0];
    }
    return $last_qbt_data_time;
}

# The moment the last block received from a peer got into our best branch; not earlier than the
# blockchain was synced and than the peers were asked for the blocks we could miss
sub last_peer_block_time {
    if (@_) {
        $last_peer_block_time = $_[0];
    }
    return $last_peer_block_time;
}

1;
