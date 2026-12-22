package QBitcoin::HTTP;
use warnings;
use strict;

use Cpanel::JSON::XS;
use Time::HiRes;
use POSIX qw(:errno_h);
use Scalar::Util qw(weaken);
use HTTP::Request;
use QBitcoin::Const;
use QBitcoin::RPC::Const;
use QBitcoin::Log;
use QBitcoin::Accessors qw(mk_accessors);
use QBitcoin::Block;
use QBitcoin::Generate;
use QBitcoin::Fork;
use QBitcoin::ORM qw(db_alive db_failed);
use QBitcoin::Password::Throttle qw(throttle_key throttle_delay throttle_failure throttle_success);

use constant ATTR => qw(
    ip
    host
    port
    addr
    state
    update_time
    connection
    id
    in_worker
    overloaded
);

mk_accessors(ATTR);

my $JSON = Cpanel::JSON::XS->new;

# Do not unpack a compressed request into more than we accept uncompressed:
# decoded_content() returns undef for such a request
$HTTP::Message::MAXIMUM_BODY_SIZE = READ_BUFFER_SIZE;

sub direction() { DIR_IN }
sub startup()   {}
sub type        { PROTOCOL2NAME->{shift->type_id} }

sub new {
    my $class = shift;
    my $args = @_ == 1 ? $_[0] : { @_ };
    weaken($args->{connection}) if $args->{connection};
    $args->{update_time} //= time();
    $args->{id} = $args->{connection}->addr . pack("v", $args->{connection}->port);
    return bless $args, $class;
}

sub receive {
    my $self = shift;
    if ($self->in_worker) {
        # The request is being processed, there is nothing more for the client to say
        $self->connection->recvbuf = "";
        return 0;
    }
    $self->update_time = time();
    $self->connection->recvbuf =~ /\n\r?\n/s
        or return 0;
    # URI->new() dies on some malformed uri, such as "geo:x" for URI before 5.40
    my $http_request = eval { HTTP::Request->parse($self->connection->recvbuf) };
    if (!$http_request) {
        Warningf("Can't parse http request from %s: %s", $self->connection->ip, $@ =~ s/\s+\z//r);
        $self->connection->recvbuf = "";
        return $self->response_error("Invalid request", ERR_INVALID_REQUEST);
    }
    my $length = $http_request->headers->content_length;
    return 0 if defined($length) && length($http_request->content) < $length;
    my $request = $self->connection->recvbuf;
    $self->connection->recvbuf = "";
    if ($self->overloaded) {
        # The connection is over the limit and was accepted only for this answer, see
        # QBitcoin::Network::api_connection_slot(). It is given after the request is read:
        # closing a socket with unread data may destroy the response on its way to the client
        return $self->response_overloaded;
    }
    # Broken compressed content, or it exceeds the limit
    defined($http_request->decoded_content)
        or return $self->response_error("Invalid request body", ERR_INVALID_REQUEST);
    if ($self->request_is_read_only($http_request)) {
        if (QBitcoin::Fork->dispatch($self->connection, $request)) {
            # A snapshot worker processes the request, now or when one is free,
            # see relayed_response()
            $self->in_worker = 1;
            return 0;
        }
        # We are the worker, or there is no worker for the request (fork is disabled
        # or unavailable): process the request here
    }
    else {
        # Whatever the request changes, the snapshots of the workers do not have it
        QBitcoin::Fork->state_changed;
    }
    return $self->process_here($http_request);
}

sub process_here {
    my $self = shift;
    my ($http_request) = @_;
    my $res = eval { $self->process_request($http_request) };
    if ($@) {
        my $error = "$@";
        $error =~ s/\s+$//s;
        if (!QBitcoin::Fork->is_child && !db_alive()) {
            Critf("Database connection is lost, exiting: %s", $error);
            die "$error\n";
        }
        Errf("process_http exception: %s", $error);
        # A worker does not serve the next request after an exception, the cause
        # may be its database connection
        QBitcoin::Fork->request_failed if QBitcoin::Fork->is_child;
        $self->response_error("Internal error", ERR_INTERNAL_ERROR);
        $res = -1;
    }
    elsif (!QBitcoin::Fork->is_child && defined(my $db_error = db_failed())) {
        Critf("Database connection is broken, exiting: %s", $db_error);
        die "$db_error\n";
    }
    return $res;
}

# Requests which do not modify in-memory or database state may be processed
# by a forked snapshot worker in parallel with the main loop; see QBitcoin::Fork.
# Overridden in QBitcoin::REST and QBitcoin::RPC.
sub request_is_read_only { 0 }

# The response of the snapshot worker to the request of this client
sub relayed_response {
    my $self = shift;
    my ($response) = @_;
    $self->in_worker = 0;
    $self->update_time = time(); # the time to take the response is counted from now
    length($response)
        or return $self->connection->disconnect();
    return $self->send($response);
}

# The snapshot worker has died while it was processing the request of this client
sub relay_failed {
    my $self = shift;
    $self->in_worker = 0;
    $self->update_time = time();
    return $self->response_error("Internal error", ERR_INTERNAL_ERROR);
}

# The request waited for a snapshot worker, but none is left and none can be started
sub relay_unavailable {
    my $self = shift;
    my ($request) = @_;
    $self->in_worker = 0;
    $self->update_time = time();
    my $connection = $self->connection;
    $self->process_here(HTTP::Request->parse($request)) == 0
        or $connection->failed(); # as the main loop does after receive()
    return;
}

# Brute-force limit for the wallet password, keyed by the remote address:
# seconds until the next attempt from this client is allowed, 0 if not locked
# out. Works in a snapshot worker too, on the state inherited from the master:
# a failure makes the snapshots stale, see QBitcoin::Fork
sub auth_throttle_delay {
    my $self = shift;
    return throttle_delay(throttle_key($self->connection->addr));
}

# Record a failed wallet-password attempt. A snapshot worker cannot update the
# master's counters directly, so it flags the failure to be reported with the
# response and recorded by the master, see QBitcoin::Fork
sub register_auth_failure {
    my $self = shift;
    if (QBitcoin::Fork->is_child) {
        QBitcoin::Fork->auth_failure;
    }
    else {
        throttle_failure(throttle_key($self->connection->addr), $self->connection->ip);
    }
}

# Reset the failure history after a successful password check. No-op in a
# snapshot worker (the master would never see the change); a stale counter is
# harmless and expires by itself
sub register_auth_success {
    my $self = shift;
    throttle_success(throttle_key($self->connection->addr)) unless QBitcoin::Fork->is_child;
}

sub send {
    my $self = shift;
    my ($data) = @_;

    if ($self->connection->sendbuf eq '' && $self->connection->socket) {
        # Non-blocking socket in the main process: the part which does not fit into the
        # kernel buffer at once is kept in sendbuf and sent from the main loop.
        # In a snapshot worker there is no socket, the response is collected in sendbuf
        my $n = syswrite($self->connection->socket, $data);
        if (!defined($n)) {
            if ($! != EAGAIN && $! != EWOULDBLOCK) {
                Warningf("Error write to socket: %s", $!);
                return -1;
            }
        }
        elsif ($n > 0) {
            if ($n < length($data)) {
                substr($data, 0, $n, "");
            }
            else {
                $self->connection->disconnect();
                return 0;
            }
        }
        $self->connection->sendbuf = $data;
    }
    else {
        $self->connection->sendbuf .= $data;
    }
    return 0;
}

# Called from $tx->process_pending() for transactions received by "sendrawtransaction"
sub process_tx {
    my $self = shift;
    my ($tx) = @_;

    my $rc = $tx->receive();
    return $rc if !defined($rc) || $rc != 0; # propagate undef (mempool full) or error
    if (defined(my $block = QBitcoin::Block->recv_pending_tx($tx))) {
        return -1 if !ref($block);
    }
    if ($tx->fee >= 0) {
        # announce to other peers
        $tx->announce();
        # A locally-submitted paid transaction must give this node the same chance to
        # (re)stake the current slot as the announce just gave every peer
        QBitcoin::Generate->restake_for_tx($tx);
    }
    elsif (!$tx->in_blocks && !$tx->block_height) {
        Debugf("Ignore stake transactions %s not related to any known block", $tx->hash_str);
        $tx->drop();
    }
    return 0;
}

sub get_block_by_hash {
    my $self = shift;
    my ($hash) = @_;

    my $block = QBitcoin::Block->block_pool($hash) // QBitcoin::Block->find(hash => $hash);
    return $block;
}

1;
