package QBitcoin::Fork;
use warnings;
use strict;

# Process read-only RPC/REST requests in forked children so that a long request
# (large address history, post-quantum signing, ...) does not block the main loop.
# fork() gives the child a copy-on-write snapshot of the whole in-memory state
# (block pool, mempool, TXO cache), so the child sees a consistent point-in-time
# view without any locking. The rest of the state is in the database, and the child
# reads it in a snapshot transaction opened at the fork (see QBitcoin::ORM), so the
# master may go on writing there.
# fork() itself is not cheap: its price (page tables copy, then a page fault in the
# master for each page it writes to) grows with the size of the master and for a short
# request is many times the request. So a child is not forked per request: it is
# a snapshot worker which serves requests one by one for as long as its snapshot is
# the current state of the master, see state_signature(). The master keeps the client
# connection and relays the request to the worker and the response back over a socket
# pair. The master retires a worker by shutting down its end of the pair for writing:
# an idle worker gets EOF at once, a busy one after it has sent its response. Then the
# worker exits, which closes the other end, and this EOF is how the master learns of
# the exit: a socket in the select() set wakes up the main loop, a SIGCHLD does not.
# When all the workers are busy the requests wait in the master for a free one, see
# _enqueue(): the master does not process them itself.
# Requests that modify in-memory or database state are never relayed and are
# processed in the main process.

use POSIX qw(WNOHANG :errno_h);
use Socket qw(AF_UNIX SOCK_STREAM SHUT_WR);
use IO::Handle;
use Storable qw(freeze thaw);
use Scalar::Util qw(weaken);
use Time::HiRes;
use QBitcoin::Const;
use QBitcoin::Config;
use QBitcoin::Log;
use QBitcoin::ORM qw(db_pool_take db_pool_loaned db_pool_release db_pool_returned db_pool_maintain db_pool_close reset_dbh_after_fork disconnect_dbh db_snapshot_begin db_snapshot_end);
use QBitcoin::ConnectionList;
use QBitcoin::Password::Throttle qw(throttle_key throttle_failure);

use constant MAX_FORK_CHILDREN => 8;
use constant SNAPSHOT_MAX_AGE  => 1; # sec

# Flags of a worker's response
use constant {
    # The request failed the wallet-password check: the worker cannot update the master's
    # brute-force counters (its memory is a copy-on-write snapshot), the master records it
    RESPONSE_AUTH_FAILURE => 0x01,
    # The worker exits after this response (the request raised an exception, so the
    # state of the worker and of its database connection is not trusted anymore)
    RESPONSE_LAST         => 0x02,
};

use constant RESPONSE_HEADER_LEN => 5; # length, flags
use constant READ_CHUNK_SIZE      => 256*1024;
use constant SHUTDOWN_WAIT       => 1; # sec

my @LISTEN_SOCKETS;
# pid => worker: { pid, sock, fileno, signature, born, served, rbuf, wbuf } and, while it
# processes a request, { busy, client, key, ip }: the connection waiting for the response,
# the throttle key and printable address for recording a failed wallet-password check
my %WORKERS;
# pid => worker which was told to exit and has not closed its end of the socket pair yet
my %RETIRED;
# The requests waiting for a free worker: client key => [ { client, request }, ... ]
# and the keys in the order the clients are served, see _enqueue()
my %QUEUE;
my @QUEUE_ORDER;
my %WORKER_CALLBACKS; # pid => function to call when the child has exited, for any child of ours
my $IS_CHILD = 0;
my $AUTH_FAILURE = 0;
my $REQUEST_FAILED = 0;
my $STATE_SIGNATURE = sub { "" };
my $LOCAL_STATE = 0;

sub is_child { $IS_CHILD }

# Called (in the worker) when the request failed the wallet-password check,
# see QBitcoin::HTTP::register_auth_failure
sub auth_failure {
    $AUTH_FAILURE = 1;
    return;
}

# Called (in the worker) when the request processing raised an exception
sub request_failed {
    $REQUEST_FAILED = 1;
    return;
}

sub enabled {
    return $config->{fork_requests} // 1;
}

sub max_children {
    return $config->{max_fork_children} // MAX_FORK_CHILDREN;
}

# A worker is retired when its snapshot gets this old even if nothing we track has changed:
# it bounds the delay of everything that does not retire a snapshot (transactions received
# from peers, peers statistics). With 0 each worker serves a single request
sub snapshot_max_age {
    return $config->{snapshot_max_age} // SNAPSHOT_MAX_AGE;
}

# One pre-opened database connection per possible child, so that a forked handler
# never has to open its own; see the pool description in QBitcoin::ORM
sub db_pool_size {
    return $config->{db_pool_size} // max_children();
}

# The child must close its copies of the listening sockets, otherwise the port
# stays bound while the child is alive even if the parent exits
sub register_listen_socket {
    my $class = shift;
    push @LISTEN_SOCKETS, grep { defined } @_;
}

# The caller sets a function which returns a string describing the state of the node
# the read-only requests are answered from; a snapshot serves requests only while this
# string is the same as it was at the fork. It is a function and not a notification
# from the places which change the state, so this module does not depend on the modules
# keeping the state and a new place which changes it cannot be forgotten.
sub state_signature {
    my $class = shift;
    ($STATE_SIGNATURE) = @_;
}

# The master has processed a request itself or has changed its state in some other way
# which state_signature() does not show (the wallet, the brute-force counters). The idle
# workers are told to exit right now and not when the next request comes: each of them
# holds a snapshot of the database, and with SQLite such a reader keeps the replaced data
# in the WAL file, which the request being processed may need to purge (see
# QBitcoin::ORM::wal_checkpoint_truncate)
sub state_changed {
    return if $IS_CHILD;
    $LOCAL_STATE++;
    _retire_stale();
    return;
}

sub _signature {
    return $STATE_SIGNATURE->() . ":" . $LOCAL_STATE;
}

# Hand the request over to a snapshot worker. Returns true if a worker has taken it or
# will take it when one is free: the connection stays in the master and gets
# relayed_response(), relay_failed() or relay_unavailable() later.
# Returns undef if the request must be processed by the caller: in a worker itself,
# when fork is disabled or when there is no worker and no way to start one.
# The master does not process a read-only request just because all the workers are busy:
# its time belongs to the blockchain, and one more executor adds little to the workers.
sub dispatch {
    my $class = shift;
    my ($connection, $request) = @_;

    return undef if $IS_CHILD || !enabled() || max_children() <= 0;
    # Not ahead of those who wait already
    if (!@QUEUE_ORDER) {
        return 1 if _assign($connection, $request);
        %WORKERS
            or return undef;
    }
    _enqueue($connection, $request);
    return 1;
}

# Give the request to a worker right now. Returns false if there is no free worker
# and a new one cannot be started (the limit is reached or fork fails)
sub _assign {
    my ($connection, $request) = @_;

    my $data;
    while (1) {
        _retire_stale();
        my ($worker) = grep { !$_->{busy} } values %WORKERS;
        my $started = !$worker;
        $worker //= _start_worker($connection)
            or return 0;
        $data //= freeze([ $connection->relay_attrs, $request ]);
        $worker->{wbuf} = pack("N", length($data)) . $data;
        if (!_write($worker)) {
            # The worker has died while it was idle, take another one
            _forget($worker);
            return 0 if $started;
            next;
        }
        $worker->{busy} = 1;
        $worker->{served}++;
        $worker->{key} = throttle_key($connection->addr);
        $worker->{ip} = $connection->ip;
        weaken($worker->{client} = $connection);
        return 1;
    }
}

# The requests wait for a free worker in the order they came, but a client with many
# requests does not hold the others: the clients are served in turn, one request each.
# The queue has no limit of its own: each request in it holds a client connection,
# and the number of those is limited
sub _enqueue {
    my ($connection, $request) = @_;

    _queue_prune();
    my $key = throttle_key($connection->addr);
    push @QUEUE_ORDER, $key unless $QUEUE{$key};
    my $entry = { request => $request };
    weaken($entry->{client} = $connection);
    push @{$QUEUE{$key}}, $entry;
    Debugf("All the request handlers are busy, request from %s:%u waits (%u in the queue)",
        $connection->ip, $connection->port, queued());
    return;
}

# Forget the clients which have not waited for their turn
sub _queue_prune {
    foreach my $key (keys %QUEUE) {
        @{$QUEUE{$key}} = grep { $_->{client} && $_->{client}->protocol } @{$QUEUE{$key}};
        delete $QUEUE{$key} unless @{$QUEUE{$key}};
    }
    @QUEUE_ORDER = grep { $QUEUE{$_} } @QUEUE_ORDER;
    return;
}

# Called when a worker may have become free
sub _queue_run {
    @QUEUE_ORDER
        or return;
    _queue_prune();
    while (@QUEUE_ORDER) {
        my $key = $QUEUE_ORDER[0];
        my $entry = $QUEUE{$key}->[0];
        my $client = $entry->{client};
        my $assigned = _assign($client, $entry->{request});
        last if !$assigned && %WORKERS; # wait for one of them
        shift @QUEUE_ORDER;
        shift @{$QUEUE{$key}};
        if (@{$QUEUE{$key}}) {
            push @QUEUE_ORDER, $key; # the next request of this client is after the other clients
        }
        else {
            delete $QUEUE{$key};
        }
        if (!$assigned) {
            # No worker is left and a new one cannot be started
            $client->protocol->relay_unavailable($entry->{request});
            _queue_prune(); # the request was long, and it could close any connection
        }
    }
    return;
}

# Number of the requests waiting for a free worker
sub queued {
    my $count = 0;
    $count += @$_ foreach values %QUEUE;
    return $count;
}

sub _start_worker {
    my ($connection) = @_;

    if (keys %WORKERS >= max_children()) {
        return undef;
    }
    my ($sock, $child_sock);
    if (!socketpair($sock, $child_sock, AF_UNIX, SOCK_STREAM, 0)) {
        Warningf("Cannot create socket pair for request handler: %s", $!);
        return undef;
    }
    my $signature = _signature();
    # Reserve the connection before fork(): the master must know which one belongs to the child.
    # The connection comes with the database snapshot of the child already opened on it
    my $db_entry = db_pool_take();
    my $pid = fork();
    if (!defined $pid) {
        Warningf("Cannot fork request handler: %s", $!);
        db_pool_release($db_entry) if $db_entry;
        return undef;
    }
    if ($pid) {
        close($child_sock);
        if ($db_entry) {
            db_pool_loaned($db_entry, $pid);
        }
        elsif (!_wait_ready($sock)) {
            # Nothing was lent to the child, and it has exited: no callback is needed
            Warningf("Request handler %u failed to open its database snapshot", $pid);
            close($sock);
            my $res;
            do { $res = waitpid($pid, 0) } while $res == -1 && $! == EINTR;
            return undef;
        }
        # From now on the master never waits for the worker, see QBitcoin::Connection::socket_set_blocking
        $sock->blocking(0);
        __PACKAGE__->register_worker($pid, \&db_pool_returned);
        return $WORKERS{$pid} = {
            pid       => $pid,
            sock      => $sock,
            fileno    => fileno($sock),
            signature => $signature,
            born      => Time::HiRes::time(),
            served    => 0,
            rbuf      => "",
            wbuf      => "",
        };
    }
    $IS_CHILD = 1;
    $SIG{TERM} = $SIG{INT} = 'DEFAULT';
    close($sock);
    _close_inherited();
    # The API clients of the master are not ours; each request brings its own client
    # (see QBitcoin::Connection::process_relayed). Not disconnect(): shutdown() would
    # act on the file description shared with the master
    QBitcoin::ConnectionList->del($_) foreach grep { !$_->peer } QBitcoin::ConnectionList->list;
    # The inherited database handle belongs to the parent; drop it without disconnect
    # and use the connection lent to us from the master's pool (if there was a free one,
    # otherwise the first query in the child opens a fresh connection)
    reset_dbh_after_fork($db_entry);
    if (!$db_entry) {
        # No connection from the pool (it is empty, or the database is not a server):
        # open the snapshot on our own one. The master waits for it and writes nothing
        # to the database meanwhile, so this is the snapshot of the moment of the fork
        if (!eval { db_snapshot_begin(); 1 }) {
            Errf("Request handler cannot open database snapshot: %s", ($@ // "") =~ s/\s+$//r);
            POSIX::_exit(1);
        }
        _write_all($child_sock, "\x01")
            or POSIX::_exit(1);
    }
    _worker_loop($child_sock, ref($connection)); # never returns
}

# In the master, the socket is still blocking: wait until the new worker has opened its
# database snapshot. This is the only place where the master waits for a worker, and the
# wait is a start of the child and a few database statements, the same kind of delay as
# a statement of the master itself. Returns false if the worker has exited instead
sub _wait_ready {
    my ($sock) = @_;
    my $n;
    do { $n = sysread($sock, my $ready, 1) } while !defined($n) && $! == EINTR;
    return $n ? 1 : 0;
}

# In a child: plain close of our copies of the descriptors; shutdown() would act on the
# shared file descriptions and break the parent's connections
sub _close_inherited {
    close($_) foreach @LISTEN_SOCKETS;
    close($_->socket) foreach grep { $_->socket } QBitcoin::ConnectionList->list;
    # The master's ends of the other workers' socket pairs
    close($_->{sock}) foreach values(%WORKERS), values(%RETIRED);
    %WORKERS = %RETIRED = %QUEUE = ();
    @QUEUE_ORDER = ();
    return;
}

sub _worker_loop {
    my ($sock, $connection_class) = @_;

    my $status = 0;
    while (defined(my $data = _read_frame($sock))) {
        $AUTH_FAILURE = $REQUEST_FAILED = 0;
        my $response = eval {
            my ($attr, $request) = @{thaw($data)};
            $connection_class->process_relayed($attr, $request);
        };
        if (!defined $response) {
            Errf("Request handler exception: %s", ($@ // "") =~ s/\s+$//r);
            $status = 1;
            last;
        }
        my $flags = ($AUTH_FAILURE ? RESPONSE_AUTH_FAILURE : 0) | ($REQUEST_FAILED ? RESPONSE_LAST : 0);
        _write_all($sock, pack("NC", length($response), $flags) . $response)
            or last; # the master has gone
        if ($REQUEST_FAILED) {
            $status = 1;
            last;
        }
    }
    # _exit() skips destructors, so a database connection opened by this child must be
    # closed explicitly; otherwise the server logs an aborted connection. A connection
    # lent from the master's pool is marked InactiveDestroy and is left open: the master
    # keeps its own descriptor of the same socket, so closing ours on exit is invisible
    # to the server, and the master lends the connection to the next child. With non-zero
    # exit status the master drops the lent connection instead. The connection returns
    # without the snapshot transaction, and one which failed to close it does not return
    $status = 1 if !$status && !eval { db_snapshot_end(); 1 };
    disconnect_dbh();
    POSIX::_exit($status);
}

# In a worker, the socket is blocking. Returns undef on EOF (the worker is retired) or error
sub _read_frame {
    my ($sock) = @_;
    my $header = _read_all($sock, 4) // return undef;
    return _read_all($sock, unpack("N", $header));
}

sub _read_all {
    my ($sock, $len) = @_;
    my $data = "";
    while (length($data) < $len) {
        my $n = sysread($sock, $data, $len - length($data), length($data));
        if (!defined $n) {
            next if $! == EINTR;
            Warningf("Error read from master: %s", $!);
            return undef;
        }
        return undef if $n == 0;
    }
    return $data;
}

sub _write_all {
    my ($sock, $data) = @_;
    my $written = 0;
    while ($written < length($data)) {
        my $n = syswrite($sock, $data, length($data) - $written, $written);
        if (!defined $n) {
            next if $! == EINTR;
            Warningf("Error write to master: %s", $!);
            return 0;
        }
        $written += $n;
    }
    return 1;
}

# In the master: send to the worker as much of the request as its socket takes now,
# the rest is sent from the main loop. Returns false if the worker is lost
sub _write {
    my ($worker) = @_;
    my $n = syswrite($worker->{sock}, $worker->{wbuf});
    if (!defined $n) {
        return 1 if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
        Warningf("Error write to request handler %u: %s", $worker->{pid}, $!);
        return 0;
    }
    substr($worker->{wbuf}, 0, $n, "");
    return 1;
}

sub _read {
    my ($worker) = @_;
    my $n = sysread($worker->{sock}, $worker->{rbuf}, READ_CHUNK_SIZE, length($worker->{rbuf}));
    if (!defined $n) {
        return if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
        Warningf("Error read from request handler %u: %s", $worker->{pid}, $!);
        return _worker_failed($worker);
    }
    if ($n == 0 || !$worker->{busy}) {
        # An idle worker has nothing to say; if it has exited, reap() tells the reason
        Warningf("Request handler %u exited before it replied", $worker->{pid}) if $worker->{busy};
        return _worker_failed($worker);
    }
    length($worker->{rbuf}) >= RESPONSE_HEADER_LEN
        or return;
    my ($len, $flags) = unpack("NC", $worker->{rbuf});
    length($worker->{rbuf}) >= RESPONSE_HEADER_LEN + $len
        or return;
    my $response = substr($worker->{rbuf}, RESPONSE_HEADER_LEN, $len);
    $worker->{rbuf} = "";
    $worker->{busy} = 0;
    my $client = delete $worker->{client};
    if ($flags & RESPONSE_AUTH_FAILURE) {
        # Recorded even if the client has not waited for the response; the counters
        # are a part of the state the workers answer from
        throttle_failure($worker->{key}, $worker->{ip});
        # Not state_changed(): the caller is in a loop over the workers, the stale ones
        # are retired after it
        $LOCAL_STATE++;
    }
    _forget($worker) if $flags & RESPONSE_LAST;
    $client->protocol->relayed_response($response) if $client && $client->protocol;
    return;
}

sub _worker_failed {
    my ($worker) = @_;
    my $client = $worker->{busy} ? $worker->{client} : undef;
    _forget($worker);
    $client->protocol->relay_failed() if $client && $client->protocol;
    return;
}

# Retire the worker: it gets EOF instead of the next request and exits. Our end of the
# socket pair stays open for reading until the worker closes its one, see _read_retired().
# shutdown() fails only if the worker is gone already, then EOF is there as well
sub _forget {
    my ($worker) = @_;
    shutdown($worker->{sock}, SHUT_WR);
    delete $WORKERS{$worker->{pid}};
    delete $worker->{client};
    $worker->{wbuf} = "";
    $RETIRED{$worker->{pid}} = $worker;
    return;
}

# Whatever a retired worker still sends is a response nobody waits for. EOF means it has
# exited: reap it right now, so its database connection is back in the pool before the
# next worker needs one
sub _read_retired {
    my ($worker) = @_;
    my $n = sysread($worker->{sock}, my $unused, READ_CHUNK_SIZE);
    if (!defined $n) {
        return if $! == EAGAIN || $! == EWOULDBLOCK || $! == EINTR;
        Warningf("Error read from retired request handler %u: %s", $worker->{pid}, $!);
    }
    return if $n;
    close($worker->{sock});
    delete $RETIRED{$worker->{pid}};
    # After an error the state of the worker is unknown, leave it to reap()
    _wait_exited($worker->{pid}) if defined $n;
    return;
}

# The child has closed its end of the socket pair, and it does that only by exit.
# The kernel closes the descriptors of a process a moment before the process can be
# reaped, so waitpid() must wait here: WNOHANG often finds nothing yet
sub _wait_exited {
    my ($pid) = @_;
    $WORKER_CALLBACKS{$pid}
        or return; # reap() was faster
    my $res;
    do { $res = waitpid($pid, 0) } while $res == -1 && $! == EINTR;
    _exited($pid, $?) if $res == $pid;
    return;
}

sub _exited {
    my ($pid, $status) = @_;
    if (my $callback = delete $WORKER_CALLBACKS{$pid}) {
        $callback->($pid, $status);
    }
    return;
}

# Retire idle workers whose snapshot is not the current state anymore. A busy one is
# checked when it is idle again. Returns the time until the next idle worker gets too
# old, undef if there are none
sub _retire_stale {
    %WORKERS
        or return undef;
    my $signature = _signature();
    my $time = Time::HiRes::time();
    my $max_age = snapshot_max_age();
    my $timeout;
    foreach my $worker (values %WORKERS) {
        next if $worker->{busy};
        my $left = $worker->{born} + $max_age - $time;
        if ($left <= 0 || $worker->{signature} ne $signature) {
            Debugf("Retire request handler %u: %s, %u requests served", $worker->{pid},
                $left <= 0 ? "snapshot is too old" : "state changed", $worker->{served});
            _forget($worker);
            next;
        }
        $timeout = $left if !defined($timeout) || $timeout > $left;
    }
    return $timeout;
}

# Called from the main loop before select(): add the workers' sockets to the descriptor
# sets. Returns the time after which select() must return for an idle worker to be
# retired in time, undef if there is no such limit
sub prepare_select {
    my $class = shift;
    my ($rin, $win) = @_; # references

    my $timeout = _retire_stale();
    foreach my $worker (values %WORKERS) {
        vec($$rin, $worker->{fileno}, 1) = 1;
        vec($$win, $worker->{fileno}, 1) = 1 if length($worker->{wbuf});
    }
    vec($$rin, $_->{fileno}, 1) = 1 foreach values %RETIRED;
    return $timeout;
}

# Called from the main loop after select(), before any new request is dispatched,
# so the set of the workers is the same as it was in prepare_select()
sub process_io {
    my $class = shift;
    my ($rin, $win) = @_;

    foreach my $worker (values %WORKERS) {
        if (length($worker->{wbuf}) && vec($win, $worker->{fileno}, 1) == 1 && !_write($worker)) {
            _worker_failed($worker);
            next;
        }
        _read($worker) if vec($rin, $worker->{fileno}, 1) == 1;
    }
    # After the live ones: a worker found dead above is reaped in the same pass
    foreach my $worker (values %RETIRED) {
        _read_retired($worker) if vec($rin, $worker->{fileno}, 1) == 1;
    }
    _queue_run();
    return;
}

# Pids of the live snapshot workers
sub workers {
    return keys %WORKERS;
}

# Called on shutdown: the clients waiting for a response do not get it
sub close_workers {
    my $class = shift;
    %QUEUE = ();
    @QUEUE_ORDER = ();
    my %busy = map { $_->{pid} => 1 } grep { $_->{busy} } values %WORKERS;
    _forget($_) foreach values %WORKERS;
    # An idle worker exits at once. Wait for it: then its database connection is back
    # in the pool and is closed there properly, otherwise the server logs an aborted
    # connection on each restart of the node. A busy worker is not waited for
    my $deadline = Time::HiRes::time() + SHUTDOWN_WAIT;
    while (my @idle = grep { !$busy{$_->{pid}} } values %RETIRED) {
        my $left = $deadline - Time::HiRes::time();
        last if $left <= 0;
        my $rin = "";
        vec($rin, $_->{fileno}, 1) = 1 foreach @idle;
        my $nfound = select($rin, undef, undef, $left);
        next if $nfound == -1 && $!{EINTR};
        last if $nfound <= 0;
        _read_retired($_) foreach grep { vec($rin, $_->{fileno}, 1) == 1 } @idle;
    }
    # Those which are left get an error on write of the response and exit then
    close($_->{sock}) foreach values %RETIRED;
    %RETIRED = ();
    return;
}

sub register_worker {
    my $class = shift;
    my ($pid, $callback) = @_;
    $WORKER_CALLBACKS{$pid} = $callback;
}

sub worker_child_init {
    $IS_CHILD = 1;
    $SIG{TERM} = $SIG{INT} = 'DEFAULT';
    _close_inherited();
    reset_dbh_after_fork();
}

# Called periodically from the main loop; no global SIGCHLD handler to avoid
# surprising EINTR and waitpid interference elsewhere. A retired request handler
# does not wait for this call, see _read_retired()
sub reap {
    my $class = shift;
    while ((my $pid = waitpid(-1, WNOHANG)) > 0) {
        _exited($pid, $?);
    }
}

# Called from the main loop, never during the request processing: pre-open the database
# connections for the next requests, keep the open ones alive and release the extra ones
sub maintain_db_pool {
    my $class = shift;
    db_pool_maintain(enabled() ? db_pool_size() : 0);
}

# Called on shutdown, while the pooled connections still may be in use by children
sub close_db_pool {
    my $class = shift;
    db_pool_close();
}

1;
