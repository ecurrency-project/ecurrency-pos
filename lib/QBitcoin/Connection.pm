package QBitcoin::Connection;
use warnings;
use strict;

use POSIX qw(:errno_h);
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Exporter qw(import);
use QBitcoin::IP qw(ip_str);

our @EXPORT_OK = qw(socket_set_blocking);
use QBitcoin::Const;
use QBitcoin::Log;
use QBitcoin::Accessors qw(mk_accessors);
use QBitcoin::ProtocolState qw(blockchain_synced sync_peer);
use QBitcoin::Protocol;
use QBitcoin::RPC;
use QBitcoin::ConnectionList;
use Bitcoin::Protocol;

mk_accessors(qw(peer ip socket id state_time state port my_ip my_port my_addr direction probe));
mk_accessors(qw(protocol type_id sendbuf recvbuf socket_fileno bytes_sent bytes_recv obj_sent obj_recv));

use constant MODULE_BY_TYPE => {
    &PROTOCOL_QBITCOIN => "QBitcoin::Protocol",
    &PROTOCOL_BITCOIN  => "Bitcoin::Protocol",
    &PROTOCOL_RPC      => "QBitcoin::RPC",
    &PROTOCOL_REST     => "QBitcoin::REST",
};

sub new {
    my $class = shift;
    my $attr = @_ == 1 ? $_[0] : { @_ };
    my $self = bless $attr, $class;
    $attr->{type_id} //= $attr->{peer}->type_id if $attr->{peer};
    $attr->{ip} //= ip_str($attr->{peer}->ip) if $attr->{peer} && $attr->{peer}->ip;
    my $protocol_module = MODULE_BY_TYPE->{$attr->{type_id}}
        or die "Unknown connection type [$attr->{type_id}]";
    $self->protocol = $protocol_module->new(connection => $self);
    $self->sendbuf = "";
    $self->recvbuf = "";
    $self->socket_fileno = fileno($self->socket) if $self->socket;
    $self->id = $self->protocol->id;
    QBitcoin::ConnectionList->add($self);
    return $self;
}

# Switch the socket between blocking and non-blocking mode.
# All sockets of the main loop must be non-blocking: a blocking write(2) on a TCP socket
# returns only after the whole buffer was copied to the kernel, even if select() reported
# the socket writable (that only guarantees room for a part of it), so a peer which
# stopped reading would stall the single-threaded main loop until it reads again or the
# connection dies. A blocking accept() may also hang if the pending connection was
# reset between select() and accept(). Note that on Linux an accepted socket does not
# inherit O_NONBLOCK from the listening one, so it must be set explicitly.
sub socket_set_blocking {
    my ($socket, $blocking) = @_;
    my $flags = fcntl($socket, F_GETFL, 0)
        or die "socket get fcntl error: $!\n";
    fcntl($socket, F_SETFL, $blocking ? $flags & ~O_NONBLOCK : $flags | O_NONBLOCK)
        or die "socket set fcntl error: $!\n";
    return;
}

sub host { $_[0]->peer->host }
sub addr { $_[0]->{addr} // $_[0]->peer->ip } # binary packed ipv6
sub type { PROTOCOL2NAME->{$_[0]->type_id} }

sub disconnect {
    my $self = shift;
    if ($self->socket) {
        shutdown($self->socket, 2);
        close($self->socket);
        $self->socket = undef;
        $self->socket_fileno = undef;
    }
    if ($self->state == STATE_CONNECTED) {
        if ($self->peer) {
            Infof("Disconnected from %s peer %s", $self->type, $self->ip);
            if (!blockchain_synced() && sync_peer() && sync_peer() == $self->protocol) {
                sync_peer(undef);
            }
            if ($self->protocol->can('drop_pending')) {
                $self->protocol->drop_pending();
            }
            $self->protocol->syncing(0); # allow to free non-best blocks and branches received in this connection
            # TODO: update peer data
        }
        else {
            # Debugf("Disconnected from %s API client %s:%u", $self->type, $self->ip, $self->port);
        }
    }
    $self->state = STATE_DISCONNECTED;
    $self->sendbuf = "";
    $self->recvbuf = "";
    $self->protocol = undef;
    QBitcoin::ConnectionList->del($self);
    return 0;
}

# What a snapshot worker (see QBitcoin::Fork) needs to know about this API client
# to process its request
sub relay_attrs {
    my $self = shift;
    return { map { $_ => $self->{$_} } qw(type_id host ip addr port my_ip my_port my_addr) };
}

# Called in a snapshot worker: process the request the master has relayed for the client
# described by relay_attrs(). The connection which stands for the client has no socket,
# so the response is collected in its sendbuf; returns the response
sub process_relayed {
    my $class = shift;
    my ($attr, $request) = @_;
    my $self = $class->new(%$attr, state => STATE_CONNECTED, state_time => time(), direction => DIR_IN);
    $self->recvbuf = $request;
    $self->protocol->receive();
    my $response = $self->sendbuf;
    $self->disconnect();
    return $response;
}

sub failed {
    my $self = shift;

    if ($self->peer && !$self->protocol->greeted && $self->direction == DIR_OUT) {
        $self->peer->failed_connect();
    }
    $self->disconnect();
}

sub send {
    my $self = shift;
    my ($data) = @_;

    if ($self->state != STATE_CONNECTED) {
        Errf("Attempt to send to %s peer %s with state %s", $self->type, $self->ip // "unknown", $self->state);
        return -1;
    }
    if ($self->sendbuf eq '' && $self->socket) {
        # The socket is non-blocking: this writes what fits into the kernel buffer at once,
        # the rest is kept in sendbuf and sent from the main loop when select() allows
        my $n = syswrite($self->socket, $data);
        if (!defined($n)) {
            if ($! == EAGAIN || $! == EWOULDBLOCK) {
                Debugf("Error write to socket: %s", $!);
            }
            else {
                Warningf("Error write to socket: %s", $!);
            }
            # May be EAGAIN (Resource temporarily unavailable), save data in sendbuf and try to send it later
        }
        elsif ($n > 0) {
            return 0 if $n == length($data);
            substr($data, 0, $n, "");
        }
        $self->sendbuf = $data;
    }
    else {
        $self->sendbuf .= $data;
    }
    return 0;
}

1;
