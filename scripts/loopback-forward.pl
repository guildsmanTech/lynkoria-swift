# Forwards 127.0.0.1:<port> inside a container to host.docker.internal:<port>, for each port argument.
# Docker Desktop cannot share the host loopback, and presigned storage URLs name 127.0.0.1, so the
# Linux integration run (scripts/native-integration.sh) uses this instead of --network host.
use strict; use IO::Socket::INET; use IO::Select;
for my $port (@ARGV) {
  next if fork();
  my $l = IO::Socket::INET->new(LocalAddr => "127.0.0.1", LocalPort => $port, Listen => 50, ReuseAddr => 1) or die "listen $port: $!";
  while (my $c = $l->accept) {
    next if fork();
    my $u = IO::Socket::INET->new(PeerAddr => "host.docker.internal", PeerPort => $port) or exit;
    my $s = IO::Select->new($c, $u);
    LOOP: while (1) { for my $h ($s->can_read) { my $n = sysread($h, my $buf, 65536); last LOOP unless $n; syswrite($h == $c ? $u : $c, $buf); } }
    exit;
  }
  exit;
}
