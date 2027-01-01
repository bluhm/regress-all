#!/usr/bin/perl

# Copyright (c) 2022 Moritz Buhl <mbuhl@genua.de>
# Copyright (c) 2018-2027 Alexander Bluhm <bluhm@genua.de>
#
# Permission to use, copy, modify, and distribute this software for any
# purpose with or without fee is hereby granted, provided that the above
# copyright notice and this permission notice appear in all copies.
#
# THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
# WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
# MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
# ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
# WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
# ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
# OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

use strict;
use warnings;
use Cwd;
use Errno qw(EAGAIN);
use File::Basename;
use File::Path qw(remove_tree);
use Getopt::Std;
use List::Util qw(min);
use POSIX;
use Time::HiRes;
use URI::Escape;

use lib dirname($0);
use Netstat;
use Kstat;
use Vmstat;

my $startdir = getcwd();
my @startcmd = ($0, @ARGV);

my @allifaces = qw(none
    bge bnxt dwqe em iavf ice igc ix ixl ixv mcx re vio vmx);
my @allmodifymodes = qw(none direct jumbo nolro nopf notso);
my @allpseudos = qw(none bridge carp gif gif6 gre trunk veb vlan
    vxlan vxlan-pointtopoint vxlan-learning wg
    bridge+vlan vlan+bridge veb+vlan veb+vtag vlan+veb);
my @alltestmodes = sort qw(all icmp tcp udp splice mcast mmsg iperf trex);

my %opts;
getopts('b:c:e:i:m:pst:v', \%opts) or do {
    print STDERR <<"EOF";
usage: netlink.pl [-sv] [-b btrace] [-c pseudo] [-e environment] [-i iface]
    [-m modify] [-t timeout] [test ...]
    -b btrace	btrace with kprofile and create kernel stack map
    -c pseudo	pseudo network device: @allpseudos
    -e environ	parse environment for tests from shell script
    -i iface	interface, may contain number: @allifaces
    -m modify	modify mode: @allmodifymodes
    -p		ping check and exit, do not configure
    -s		stress test, run tests longer, activate sysctl
    -t timeout	timeout for a single test, default 30 seconds
    -v		verbose
    test ...	test mode: @alltestmodes
		appending 4 or 6 to a test restricts the IP version.
EOF
    exit(2);
};
my $btrace = $opts{b};
$btrace && $btrace ne "kprofile"
    and die "Btrace -b '$btrace' not supported, use 'kprofile'";
my $timeout = $opts{t} || ($btrace ? 2*60 : 30);
environment($opts{e}) if $opts{e};
my $pseudo = $opts{c} || "none";
my $iface = $opts{i} || "none";
my $modify = $opts{m} || "none";
my $stress = $opts{s};
my $ping = $opts{p};

my $line = $ENV{NETLINK_LINE}
    or die "NETLINK_LINE is not in env";
my $management_if = $ENV{MANAGEMENT_IF}
    or die "MANAGEMENT_IF is not in env";
my @linux_if = split(/,/, $ENV{LINUX_IF} // "")
    or die "LINUX_IF is not in env";
my @linux_direct_if = split(/,/, $ENV{LINUX_DIRECT_IF} // "");
if ($modify eq 'direct') {
    @linux_direct_if > 0
	or die "LINUX_DIRECT_IF needed in env for modifier direct";
    @linux_direct_if == @linux_if
	or die "LINUX_DIRECT_IF and LINUX_IF differ in cardinal";
}
my @linux_left_ssh = split(/,/, $ENV{LINUX_LEFT_SSH} // "")
    or die "LINUX_LEFT_SSH is not in env";
my @linux_right_ssh = split(/,/, $ENV{LINUX_RIGHT_SSH} // "")
    or die "LINUX_RIGHT_SSH is not in env";
@linux_if == @linux_left_ssh && @linux_if == @linux_right_ssh
    or die "LINUX_IF, LINUX_LEFT_SSH, LINUX_RIGHT_SSH differ in cardinal";
my $multi = @linux_if > 1;

my $trex = $ENV{TREX_LEFT_IF} || $ENV{TREX_RIGHT_IF} || $ENV{TREX_SSH} ? 1 : 0;
my ($trex_left_if, $trex_right_if, $trex_ssh);
if ($trex) {
    $trex_left_if = $ENV{TREX_LEFT_IF}
	or die "TREX_LEFT_IF is not in env";
    $trex_right_if = $ENV{TREX_RIGHT_IF}
	or die "TREX_RIGHT_IF is not in env";
    $trex_ssh = $ENV{TREX_SSH}
	or die "TREX_SSH is not in env";
}

# em or em0 or em+ix or em0+ix or or em+ix0 em0+ix1
my ($left_iftype, $left_ifnum, $right_iftype, $right_ifnum) =
    $iface =~ /^([a-z]+)([0-9]+)?(?:\+([a-z]+)([0-9]+)?)?$/
    or die "Bad interface format '$iface'";
grep { $_ eq $left_iftype } @allifaces
    or die "Unknown interface type '$left_iftype'";
if (defined $right_iftype) {
    grep { $_ eq $right_iftype } @allifaces
	or die "Unknown interface type '$right_iftype'";
} else {
    $right_iftype = $left_iftype;
}
if (defined($right_ifnum) && defined($left_ifnum)) {
    $left_ifnum = $left_ifnum + 0;
    $right_ifnum = $right_ifnum + 0;
} elsif (!defined($right_ifnum) && !defined($left_ifnum)) {
    $left_ifnum = 0;
    $right_ifnum = 1;
} elsif (defined($left_ifnum)) {
    $left_ifnum = $left_ifnum + 0;
    $right_ifnum = $left_ifnum + 1;
} elsif (defined($right_ifnum)) {
    $left_ifnum = $right_ifnum + 0;
    $right_ifnum = $right_ifnum + 0;
}
$left_iftype.$left_ifnum eq $management_if
    and die "Cannot use left inferface '$left_iftype$left_ifnum', ".
	"conflicts management '$management_if'";
$right_iftype.$right_ifnum eq $management_if
    and die "Cannot use right inferface '$right_iftype$right_ifnum', ".
	"conflicts management '$management_if'";

warn "left interface should be in the wrong network" if ($left_ifnum % 2);
warn "right interface should be in the wrong network" if (!$right_ifnum % 2);

grep { $_ eq $modify } @allmodifymodes
    or die "Unknnown modify mode '$modify'";
grep { $_ eq $pseudo } @allpseudos
    or die "Unknown pseudo network device '$pseudo'";

@alltestmodes = map { ($_, "${_}4", "${_}6") } @alltestmodes;
my %testmode;
foreach my $mode (@ARGV) {
    grep { $_ eq $mode } @alltestmodes
	or die "Unknown test mode '$mode'";
    $testmode{$mode} = 1;
}
$testmode{all4} = $testmode{all6} = 1 if ($testmode{all});
if ($testmode{all4}) {
    $testmode{$_} = 1 foreach map { "${_}4" } @alltestmodes;
}
if ($testmode{all6}) {
    $testmode{$_} = 1 foreach map { "${_}6" } @alltestmodes;
}
foreach (keys %testmode) {
    $testmode{"${_}4"} = $testmode{"${_}6"} = 1 if $_ !~ /[46]$/;
}

if ($stress) {
    my %sysctl = (
	'kern.pool_debug'	=> 1,
	'kern.splassert'	=> 3,
	'kern.witness.watch'	=> 3,
    );
    foreach my $k (sort keys %sysctl) {
	my $v = $sysctl{$k};
	my @cmd = ('sysctl', "$k=$v");
	system(@cmd)
	    and die "Sysctl '$k=$v' failed: $?";
    }
}

my $ip4prefix = '10.10.';
my $ip4mshort = '10.';
my $ip6prefix = 'fdd7:e83e:66bd:10';
my $pfxlen = 24;
my $pfxlen_flat = 21;
my $pfxlen6 = 64;
my $pfxlen6_flat = 60;

# OpenBSD Left

my $obsd_l_if = $left_iftype . $left_ifnum;
my $obsd_l_ipdev = $obsd_l_if;

my $obsd_l_mtu = 1500;
my $obsd_l_addr = "${ip4prefix}${line}1.2";
my $obsd_l_net = "${ip4prefix}${line}1.0/24";
my $obsd_l_net_flat = "${ip4prefix}${line}0.0/21";
my $obsd_l_addr6 = "${ip6prefix}${line}1::2";
my $obsd_l_net6 = "${ip6prefix}${line}1::/64";
my $obsd_l_net6_flat = "${ip6prefix}${line}0::/60";

my @obsd_l_addr_range = map { "$obsd_l_addr$_" } 0..9;
my @obsd_l_addr6_range = map { "$obsd_l_addr6$_" } 0..9;
my $obsd_l_tunnel_addr = "${ip4prefix}${line}3.2";
my $obsd_l_tunnel_net = "${ip4prefix}${line}3.0/24";
my $obsd_l_tunnel_addr6 = "${ip6prefix}${line}3::2";
my $obsd_l_tunnel_net6 = "${ip6prefix}${line}3::/64";
my $mcast_l_tunnel_addr = "234.${ip4mshort}${line}3.1";

# OpenBSD Right

my $obsd_r_if = $right_iftype . $right_ifnum;
my $obsd_r_ipdev = $obsd_r_if;

my $obsd_r_mtu = 1500;
my $obsd_r_addr = "${ip4prefix}${line}2.3";
my $obsd_r_net = "${ip4prefix}${line}2.0/24";
my $obsd_r_addr6 = "${ip6prefix}${line}2::3";
my $obsd_r_net6 = "${ip6prefix}${line}2::/64";

my $obsd_r_tunnel_addr = "${ip4prefix}${line}4.3";
my $obsd_r_tunnel_net = "${ip4prefix}${line}4.0/24";
my $obsd_r_tunnel_addr6 = "${ip6prefix}${line}4::3";
my $obsd_r_tunnel_net6 = "${ip6prefix}${line}3::/64";
my $mcast_r_tunnel_addr = "234.${ip4mshort}${line}4.1";

# Linux Interfaces

my @lnx_ifs = my $lnx_if = $linux_if[0];
my @lnx_pdevs = my $lnx_pdev = "$lnx_if.$line";
my $lnx_ipdev = $lnx_if;

my ($lnx_d_if, $lnx_d_pdev);
if (@linux_direct_if) {
    push @lnx_ifs, ($lnx_d_if = $linux_direct_if[0]);
    push @lnx_pdevs, ($lnx_d_pdev = "$lnx_d_if.$line");
}

# Linux Left

my $lnx_l_mtu = 1500;
my $lnx_l_addr = "${ip4prefix}${line}1.1";
my $lnx_l_net = "$lnx_l_addr/24";
my $lnx_l_net_flat = "$lnx_l_addr/21";
my $lnx_l_addr6 = "${ip6prefix}${line}1::1";
my $lnx_l_net6 = "$lnx_l_addr6/64";
my $lnx_l_net6_flat = "$lnx_l_addr6/60";
my $lnx_l_ssh = $linux_left_ssh[0];

my $lnx_l_tunnel_addr = "${ip4prefix}${line}3.1";
my $lnx_l_tunnel_net = "$lnx_l_tunnel_addr/24";
my $lnx_l_tunnel_addr6 = "${ip6prefix}${line}3::1";
my $lnx_l_tunnel_net6 = "$lnx_l_tunnel_addr6/64";

# Linux Right

my $lnx_r_mtu = 1500;
my $lnx_r_addr = "${ip4prefix}${line}2.4";
my $lnx_r_net = "$lnx_r_addr/24";
my $lnx_r_net_flat = "$lnx_r_addr/21";
my $lnx_r_addr6 = "${ip6prefix}${line}2::4";
my $lnx_r_net6 = "$lnx_r_addr6/64";
my $lnx_r_net6_flat = "$lnx_r_addr6/60";
my $lnx_r_ssh = $linux_right_ssh[0];

my @lnx_r_addr_range = map { "$lnx_r_addr$_" } 0..9;
my @lnx_r_net_range = map { "$_/24" } @lnx_r_addr_range;
my @lnx_r_net_range_flat = map { "$_/21" } @lnx_r_addr_range;
my @lnx_r_addr6_range = map { "$lnx_r_addr6$_" } 0..9;
my @lnx_r_net6_range = map { "$_/64" } @lnx_r_addr6_range;
my @lnx_r_net6_range_flat = map { "$_/60" } @lnx_r_addr6_range;
my $lnx_r_tunnel_addr = "${ip4prefix}${line}4.4";
my $lnx_r_tunnel_net = "$lnx_r_tunnel_addr/24";
my $lnx_r_tunnel_addr6 = "${ip6prefix}${line}4::4";
my $lnx_r_tunnel_net6 = "$lnx_r_tunnel_addr6/64";

my $mcast_l_addr = "234.${ip4mshort}${line}1.10";
my @igmp_l_net = map { "${ip4prefix}${_}1.0/24" } (1..9);
my $mcast_r_addr = "234.${ip4mshort}${line}2.10";
my $mcast_r_net = "234.${ip4mshort}${line}2.0/24";
my @igmp_r_net = map { "${ip4prefix}${_}2.0/24" } (1..9);
my $mcast_l_addr6 = "ff34:40:${ip6prefix}${line}1::10";
my @icmp6_l_net6 = map { "${ip6prefix}${_}1::/120" } (1..9);
my $mcast_r_addr6 = "ff34:40:${ip6prefix}${line}2::10";
my $mcast_r_net6 = "ff34:40:${ip6prefix}${line}2::/120";
my @icmp6_r_net6 = map { "${ip6prefix}${_}2::/120" } (1..9);

my $obsd_li_addr = "${ip4prefix}${line}1.6";
my $obsd_li_addr6 = "${ip6prefix}${line}1::6";
my $lnx_li_addr = "${ip4prefix}${line}1.5";
my $lnx_li_addr6 = "${ip6prefix}${line}1::5";
my $lnx_ri_addr = "${ip4prefix}${line}2.8";
my $lnx_ri_addr6 = "${ip6prefix}${line}2::8";

my (@obsd_l_dest_addr, @obsd_l_dest_addr6,
    @obsd_r_dest_addr, @obsd_r_dest_addr6);

# TRex

my $trex_l_net = "16.0.0.0/16";
my $trex_lnx_l_addr = "${ip4prefix}${line}7.1";
my $trex_obsd_l_addr = "${ip4prefix}${line}7.2";
my $trex_obsd_r_addr = "${ip4prefix}${line}8.3";
my $trex_lnx_r_addr = "${ip4prefix}${line}8.4";
my $trex_r_net = "48.0.0.0/16";
my $trexpath = "/home/user/github/trex-core/scripts";

if ($ping) {
    ping_check();
    exit(0);
}

my $dir = dirname($0);
chdir($dir)
    or die "Change directory to '$dir' failed: $!";
my $netlinkdir = getcwd();

# write summary of results into result file
rename("test.result", "test.result.old") if $stress;
open(my $tr, '>', "test.result")
    or die "Open 'test.result' for writing failed: $!";
$tr->autoflush();
$| = 1;

my $logdir = "$netlinkdir/logs";
remove_tree($logdir);
mkdir $logdir
    or die "Make directory '$logdir' failed: $!";
chdir($logdir)
    or die "Change directory to '$logdir' failed: $!";

sub bad {
    my ($test, $reason, $message, $log) = @_;
    print $log "\n$reason\t$test\t$message\n" if $log;
    print "\n$reason\t$test\t$message\n\n" if $opts{v};
    print $tr "$reason\t$test\t$message\n";

    statistics($test, "after");
    generate_diff_netstat($test);
    generate_diff_kstat($test, "${obsd_l_if}:::_${obsd_r_if}:::");
    generate_diff_vmstat($test);

    $log->sync() if $log;
    $tr->sync();
    no warnings 'exiting';
    alarm(0);
    # the local and eval around the signal handler behave unexpectedly
    next TEST;
}

sub good {
    my ($test, $diff, $log) = @_;
    my $reason = "PASS";
    my $duration = sprintf("%dm%02d.%02ds", $diff/60, $diff%60, 100*$diff%100);

    statistics($test, "after");

    generate_diff_netstat($test);
    my $netstat = "$test.stats-netstat-diff.txt";
    open(my $fh, '<', $netstat) or die("Could not open '$netstat'");
    while (<$fh>) {
	next unless /error/;
	$reason = "XPASS";
	last;
    }

    my $kstat = "$test.stats-kstat_${obsd_l_if}:::_${obsd_r_if}:::-after.txt";
    for (my $i = 5; $i > 0; $i--) {
	open($fh, '<', $kstat) or die("Could not open '$kstat'");
	my $line;
	while ($line = <$fh>) {
	    next unless $line =~ /oactive: true/;
	    if ($i > 1) {
		# may be transient error, try again one second later
		print "kstat waiting: $i\n" if $opts{v};
		sleep(1);
		statistics($test, "after");
	    } else {
		print "kstat oactive: $i\n" if $opts{v};
		$reason = "XPASS";
	    }
	    # oactive was found, stop searching
	    last;
	}
	# if no oactive was found, terminate
	last unless $line;
    }
    generate_diff_kstat($test, "${obsd_l_if}:::_${obsd_r_if}:::");
    generate_diff_vmstat($test);

    print $log "\n$reason\t$test\tDuration $duration\n" if $log;
    print "\n$reason\t$test\tDuration $duration\n\n" if $opts{v};
    print $tr "$reason\t$test\tDuration $duration\n";
    $log->sync() if $log;
    $tr->sync();
}

# unconfigure all interfaces used in testing
my @ifconfig = `ifconfig -a`
    or die "ifconfig -a failed: $?";
my @allinterfaces;
foreach (@ifconfig) {
    if (/^([a-z]+\d+):/) {
	push @allinterfaces, $1;
    }
}

foreach my $if (@allinterfaces) {
    unless ($if =~ m{^(lo|enc|pflog|${management_if})}) {
	printcmd('ifconfig', $if, '-inet', '-inet6', 'down');
    }
    my $pdevre = join '|', (@allpseudos, "vether", "vport");
    printcmd('ifconfig', $if, 'destroy') if ($if =~ m{^($pdevre)\d+});
}
foreach my $net ($obsd_l_net, $obsd_l_net6, $obsd_r_net, $obsd_r_net6,
    $trex_l_net, $trex_r_net) {
    printcmd('route', 'delete', $net);
}

# unconfigure Linux interfaces
printcmd('ssh', $lnx_l_ssh, qw(
    for if in), @lnx_ifs, @lnx_pdevs, qw(; do
	for net in),
	$lnx_l_net, $lnx_l_net6, $lnx_l_net_flat, $lnx_l_net6_flat,
	$lnx_l_tunnel_net, $lnx_l_tunnel_net6, qw(; do
	    ip address delete $net dev $if ;
	done ;
    done));
printcmd('ssh', $lnx_r_ssh, qw(
    for if in), @lnx_ifs, @lnx_pdevs, qw(; do
	for net in),
	$lnx_r_net, $lnx_r_net6, $lnx_r_net_flat, $lnx_r_net6_flat,
	@lnx_r_net_range, @lnx_r_net6_range,
	@lnx_r_net_range_flat, @lnx_r_net6_range_flat,
	$lnx_r_tunnel_net, $lnx_r_tunnel_net6, qw(; do
	    ip address delete $net dev $if ;
	done ;
    done));

foreach my $ssh (@linux_left_ssh, @linux_right_ssh) {
    printcmd('ssh', $ssh, qw(
	for net in),
	$obsd_l_net, $obsd_l_net6, $obsd_r_net, $obsd_r_net6, qw(; do
	    ip route delete $net ;
	done));
}

if ($multi) {
    for (my $i = 0; $i < @linux_if; $i++) {
	my @ifs = $linux_if[$i];
	push @ifs, $linux_direct_if[$i] if @linux_direct_if;
	printcmd('ssh', $linux_left_ssh[$i], qw(
	    for net in),
	    "${lnx_li_addr}${i}/${pfxlen}", "${lnx_li_addr6}${i}/${pfxlen6}",
	    "${lnx_li_addr}${i}/${pfxlen_flat}",
	    "${lnx_li_addr6}${i}/${pfxlen6_flat}",
	    qw(; do
		for if in), @ifs, qw(; do
		    ip address delete $net dev $if ;
		done ;
	    done));
	printcmd('ssh', $linux_right_ssh[$i], qw(
	    for net in),
	    "${lnx_ri_addr}${i}/${pfxlen}", "${lnx_ri_addr6}${i}/${pfxlen6}",
	    "${lnx_ri_addr}${i}/${pfxlen_flat}",
	    "${lnx_ri_addr6}${i}/${pfxlen6_flat}",
	    qw(; do
		for if in), @ifs, qw(; do
		    ip address delete $net dev $if ;
		done ;
	    done));
    }
}

# flush ARP and ND6 entries on OpenBSD and Linux
printcmd('arp', '-da');
printcmd('ndp', '-c');
foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
    printcmd('ssh', $ssh, qw(
	for if in), @lnx_ifs, @lnx_pdevs, qw(; do
	    for af in -4 -6 ; do
		ip $af neigh flush all dev $if ;
	    done ;
	done));
    printcmd('ssh', $ssh, qw(
	for if in), @lnx_pdevs, qw(; do
	    ip link delete dev $if ;
	done));
    printcmd('ssh', $ssh, qw(
	for if in), @lnx_ifs, qw(; do
	    ip link set dev $if up ;
	done));
}

printcmd('sysctl', 'net.inet.ip.forwarding=1');
printcmd('sysctl', 'net.inet6.ip6.forwarding=1');
printcmd('sysctl', 'net.inet.ip.mforwarding=1');
printcmd('sysctl', 'net.inet6.ip6.mforwarding=1');
printcmd('sysctl', 'net.inet.gre.allow=1');

my @lnx_sysctls = (
    # allow tcpbench to bind on ipv6 addresses without explicitly providing it
    'net.ipv6.bindv6only=1',

    # allow fragment reassembly to use up to 1GiB of memory
    'net.ipv4.ipfrag_high_thresh=1073741824',
    'net.ipv6.ip6frag_high_thresh=1073741824',
    'net.ipv4.ipfrag_time=2',
    'net.ipv6.ip6frag_time=2',

    # allow TCP with buffers up to 64MB
    'net.core.rmem_max=67108864',

    # increase Linux autotuning TCP buffer limit to 32MB
    'net.ipv4.tcp_rmem="4096 87380 33554432"',
    'net.ipv4.tcp_wmem="4096 65536 33554432"',

    # recommended for hosts with jumbo frames enabled
    'net.ipv4.tcp_mtu_probing=1',
);
foreach my $lnx_ssh ($lnx_l_ssh, $lnx_r_ssh) {
    # set CPUs into performance mode
    printcmd('ssh', $lnx_ssh, 'cpupower', 'frequency-set', '-g', 'performance');
    foreach my $sysctl (@lnx_sysctls) {
	printcmd('ssh', $lnx_ssh, 'sysctl', $sysctl);
    }
}

eval { tcpbench_service() };
eval { tcpbench_init() };
tcpbench_rc();

if ($modify eq 'nopf') {
    printcmd('pfctl', '-d');
} else {
    printcmd('pfctl', '-e', '-f', '/etc/pf.conf');
}
if ($modify eq 'notso') {
    printcmd('sysctl', 'net.inet.tcp.tso=0');
} else {
    printcmd('sysctl', 'net.inet.tcp.tso=1');
}

print "\nold config destroyed: modify $modify\n\n";

# only run generic setup code, basically destroys interface config
exit if $iface eq "none";

if ($modify eq 'direct') {
    @linux_if = @linux_direct_if;
    ($lnx_if, $lnx_pdev) = ($lnx_d_if, $lnx_d_pdev);
    $lnx_ipdev = $lnx_d_if;
    ($pfxlen, $pfxlen6) = ($pfxlen_flat, $pfxlen6_flat);

    # do not configure openbsd interfaces
    ($obsd_l_ipdev, $obsd_r_ipdev,
	@obsd_l_dest_addr, @obsd_l_dest_addr6,
	@obsd_r_dest_addr, @obsd_r_dest_addr6,
	$obsd_l_addr, $obsd_l_net, $obsd_r_addr6, $obsd_l_net6,
	$obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6) = ($lnx_r_net_flat, $lnx_r_net6_flat);
    (@lnx_r_net_range, @lnx_r_net6_range) =
	(@lnx_r_net_range_flat, @lnx_r_net6_range_flat);
}

my %hwfeatures;
foreach my $if ($obsd_l_if, $obsd_r_if) {
    my @cmd = ('ifconfig', $if, 'hwfeatures');
    open(my $fh, '-|', @cmd)
	or die "Open pipe from command '@cmd' failed: $!";
    my @hwf = grep { /^\thwfeatures=/ } <$fh>;
    close($fh) or die $! ?
	"Close pipe from command '@cmd' failed: $!" :
	"Command '@cmd' failed: $?";
    @hwf
	or next;
    @hwf == 1
	or die "Hardware features of '$if' not unique: @hwf";
    $hwfeatures{$if} = $hwf[0];
}
foreach my $if (sort keys %hwfeatures) {
    my $hwf = $hwfeatures{$if};
    my $hwlro = ($hwf =~ /\bLRO\b/);
    if ($hwlro) {
	if ($modify eq 'nolro') {
	    printcmd('ifconfig', $if, '-tcplro');
	} else {
	    printcmd('ifconfig', $if, 'tcplro');
	}
    }
    my ($hwhardmtu) = ($hwf =~ /\bhardmtu (\d+)\b/);
    my $mtu = 1500;
    if ($modify eq 'jumbo' && $hwhardmtu) {
	($mtu = $hwhardmtu) =~ s/...$/000/ if $hwhardmtu >= 2000;
	$mtu = 10000 if $mtu > 10000;
	$obsd_l_mtu = $lnx_l_mtu = $mtu if $if eq $obsd_l_if;
	$obsd_r_mtu = $lnx_r_mtu = $mtu if $if eq $obsd_r_if;
    }
    printcmd('ifconfig', $if, 'mtu', $mtu);
}

if ($pseudo eq 'aggr') {
    # XXX: does now work as switch is not configured
    # TODO: multiple interfaces in one aggr
    printcmd('ifconfig', 'aggr0', 'create');
    printcmd('ifconfig', 'aggr1', 'create');
    printcmd('ifconfig', 'aggr0', 'trunkport', $obsd_l_if);
    printcmd('ifconfig', 'aggr1', 'trunkport', $obsd_r_if);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "aggr0";
    $obsd_r_ipdev = "aggr1";
} elsif ($pseudo eq 'bridge') {
    printcmd('ifconfig', 'bridge0', 'create');
    printcmd('ifconfig', 'vether0', 'create');
    printcmd('ifconfig', 'bridge0', 'add', $obsd_l_if);
    printcmd('ifconfig', 'bridge0', 'add', $obsd_r_if);
    printcmd('ifconfig', 'bridge0', 'add', 'vether0');
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    printcmd('ifconfig', 'bridge0', 'up');

    # OpenBSD bridge port has only one vether interface
    $obsd_l_ipdev = "vether0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6) = ($lnx_r_net_flat, $lnx_r_net6_flat);
    (@lnx_r_net_range, @lnx_r_net6_range) =
	(@lnx_r_net_range_flat, @lnx_r_net6_range_flat);
} elsif ($pseudo eq 'carp') {
    my $carp_l_vhid = "1${line}1";
    my $carp_r_vhid = "1${line}2";

    # TODO: two carp as master and backup
    printcmd('ifconfig', 'carp0', 'create');
    printcmd('ifconfig', 'carp1', 'create');
    printcmd('ifconfig', 'carp0', 'carpdev', $obsd_l_if, 'vhid', $carp_l_vhid);
    printcmd('ifconfig', 'carp1', 'carpdev', $obsd_r_if, 'vhid', $carp_r_vhid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "carp0";
    $obsd_r_ipdev = "carp1";
} elsif ($pseudo eq 'gif') {
    # configure OpenBSD tunnel addresses
    printcmd('ifconfig', $obsd_l_if, 'inet', "$obsd_l_tunnel_addr/24");
    printcmd('ifconfig', $obsd_r_if, 'inet', "$obsd_r_tunnel_addr/24");
    printcmd('ifconfig', 'gif0', 'create');
    printcmd('ifconfig', 'gif1', 'create');
    printcmd('ifconfig', 'gif0', 'mtu', '1480',
	'tunnel', $obsd_l_tunnel_addr, $lnx_l_tunnel_addr);
    printcmd('ifconfig', 'gif1', 'mtu', '1480',
	'tunnel', $obsd_r_tunnel_addr, $lnx_r_tunnel_addr);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $pfxlen = 32;
    $pfxlen6 = 128;
    $obsd_l_ipdev = "gif0";
    $obsd_r_ipdev = "gif1";
    @obsd_l_dest_addr = $lnx_l_addr;
    @obsd_l_dest_addr6 = $lnx_l_addr6;
    @obsd_r_dest_addr = $lnx_r_addr;
    @obsd_r_dest_addr6 = $lnx_r_addr6;

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'sit');
    }
    # configure Linux tunnel addresses
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'sit', 'mode', 'any',
	'local', $lnx_l_tunnel_addr, 'remote', $obsd_l_tunnel_addr);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'sit', 'mode', 'any',
	'local', $lnx_r_tunnel_addr, 'remote', $obsd_r_tunnel_addr);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'gif6') {
    # configure OpenBSD tunnel addresses
    printcmd('ifconfig', $obsd_l_if, 'inet6', "$obsd_l_tunnel_addr6/64");
    printcmd('ifconfig', $obsd_r_if, 'inet6', "$obsd_r_tunnel_addr6/64");
    printcmd('ifconfig', 'gif0', 'create');
    printcmd('ifconfig', 'gif1', 'create');
    printcmd('ifconfig', 'gif0', 'mtu', '1460',
	'tunnel', $obsd_l_tunnel_addr6, $lnx_l_tunnel_addr6);
    printcmd('ifconfig', 'gif1', 'mtu', '1460',
	'tunnel', $obsd_r_tunnel_addr6, $lnx_r_tunnel_addr6);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $pfxlen = 32;
    $pfxlen6 = 128;
    $obsd_l_ipdev = "gif0";
    $obsd_r_ipdev = "gif1";
    @obsd_l_dest_addr = $lnx_l_addr;
    @obsd_l_dest_addr6 = $lnx_l_addr6;
    @obsd_r_dest_addr = $lnx_r_addr;
    @obsd_r_dest_addr6 = $lnx_r_addr6;

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'ip6_tunnel');
    }
    # configure Linux tunnel addresses
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net6,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net6,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'ip6tnl', 'mode', 'any', 'encaplimit', 'none',
	'local', $lnx_l_tunnel_addr6, 'remote', $obsd_l_tunnel_addr6);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'ip6tnl', 'mode', 'any', 'encaplimit', 'none',
	'local', $lnx_r_tunnel_addr6, 'remote', $obsd_r_tunnel_addr6);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'gre') {
    my $gre_l_key = "2${line}1";
    my $gre_r_key = "2${line}2";

    # configure OpenBSD tunnel addresses
    printcmd('ifconfig', $obsd_l_if, 'inet', "$obsd_l_tunnel_addr/24");
    printcmd('ifconfig', $obsd_r_if, 'inet', "$obsd_r_tunnel_addr/24");
    printcmd('ifconfig', 'gre0', 'create');
    printcmd('ifconfig', 'gre1', 'create');
    printcmd('ifconfig', 'gre0', 'vnetid', $gre_l_key,
	'tunnel', $obsd_l_tunnel_addr, $lnx_l_tunnel_addr);
    printcmd('ifconfig', 'gre1', 'vnetid', $gre_r_key,
	'tunnel', $obsd_r_tunnel_addr, $lnx_r_tunnel_addr);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $pfxlen = 32;
    $pfxlen6 = 128;
    $obsd_l_ipdev = "gre0";
    $obsd_r_ipdev = "gre1";
    @obsd_l_dest_addr = $lnx_l_addr;
    @obsd_l_dest_addr6 = $lnx_l_addr6;
    @obsd_r_dest_addr = $lnx_r_addr;
    @obsd_r_dest_addr6 = $lnx_r_addr6;

    # configure Linux tunnel addresses
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'ip_gre');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'gre', 'key', $gre_l_key,
	'local', $lnx_l_tunnel_addr, 'remote', $obsd_l_tunnel_addr);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'gre', 'key', $gre_r_key,
	'local', $lnx_r_tunnel_addr, 'remote', $obsd_r_tunnel_addr);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'trunk') {
    printcmd('ifconfig', 'trunk0', 'create');
    printcmd('ifconfig', 'trunk1', 'create');
    printcmd('ifconfig', 'trunk0', 'trunkport', $obsd_l_if);
    printcmd('ifconfig', 'trunk1', 'trunkport', $obsd_r_if);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "trunk0";
    $obsd_r_ipdev = "trunk1";
} elsif ($pseudo eq 'veb') {
    printcmd('ifconfig', 'veb0', 'create');
    printcmd('ifconfig', 'vport0', 'create');
    printcmd('ifconfig', 'veb0', 'add', $obsd_l_if);
    printcmd('ifconfig', 'veb0', 'add', $obsd_r_if);
    printcmd('ifconfig', 'veb0', 'add', 'vport0');
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    printcmd('ifconfig', 'veb0', 'up');

    # OpenBSD veb port has only one interface
    $obsd_l_ipdev = "vport0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6, @lnx_r_net_range, @lnx_r_net6_range) =
	($lnx_r_net_flat, $lnx_r_net6_flat,
	@lnx_r_net_range_flat, @lnx_r_net6_range_flat);
} elsif ($pseudo eq 'vlan') {
    my $vlan_l_vnetid = "2${line}1";
    my $vlan_r_vnetid = "2${line}2";

    printcmd('ifconfig', 'vlan0', 'create');
    printcmd('ifconfig', 'vlan1', 'create');
    printcmd('ifconfig', 'vlan0', 'parent', $obsd_l_if,
	'vnetid', $vlan_l_vnetid);
    printcmd('ifconfig', 'vlan1', 'parent', $obsd_r_if,
	'vnetid', $vlan_r_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "vlan0";
    $obsd_r_ipdev = "vlan1";

    if ($modify eq 'direct') {
	# both linux must be in same vlan
	$vlan_r_vnetid = $vlan_l_vnetid;
    }
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_l_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_r_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'vxlan-pointtopoint') {
    my $vxlan_l_vnetid = "3${line}1";
    my $vxlan_r_vnetid = "3${line}2";

    printcmd('ifconfig', $obsd_l_if, 'inet', "$obsd_l_tunnel_addr/24");
    printcmd('ifconfig', $obsd_r_if, 'inet', "$obsd_r_tunnel_addr/24");
    printcmd('ifconfig', $obsd_l_if, 'mtu', 1600);
    printcmd('ifconfig', $obsd_r_if, 'mtu', 1600);
    printcmd('ifconfig', 'vxlan0', 'create');
    printcmd('ifconfig', 'vxlan1', 'create');
    printcmd('ifconfig', 'vxlan0',
	'tunnel', $obsd_l_tunnel_addr, $lnx_l_tunnel_addr);
    printcmd('ifconfig', 'vxlan1',
	'tunnel', $obsd_r_tunnel_addr, $lnx_r_tunnel_addr);
    printcmd('ifconfig', 'vxlan0', 'vnetid', $vxlan_l_vnetid);
    printcmd('ifconfig', 'vxlan1', 'vnetid', $vxlan_r_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "vxlan0";
    $obsd_r_ipdev = "vxlan1";

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'vxlan');
    }
    # configure Linux tunnel addresses
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'vxlan', 'id', $vxlan_l_vnetid, 'dstport', 4789,
	'local', $lnx_l_tunnel_addr, 'remote', $obsd_l_tunnel_addr);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'vxlan', 'id', $vxlan_r_vnetid, 'dstport', 4789,
	'local', $lnx_r_tunnel_addr, 'remote', $obsd_r_tunnel_addr);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_l_mtu = $lnx_r_mtu = 1600;
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'vxlan-learning' || $pseudo eq 'vxlan') {
    my $vxlan_l_vnetid = "4${line}1";
    my $vxlan_r_vnetid = "4${line}2";

    printcmd('ifconfig', $obsd_l_if, 'inet', "$obsd_l_tunnel_addr/24");
    printcmd('ifconfig', $obsd_r_if, 'inet', "$obsd_r_tunnel_addr/24");
    printcmd('ifconfig', $obsd_l_if, 'mtu', 1600);
    printcmd('ifconfig', $obsd_r_if, 'mtu', 1600);
    printcmd('ifconfig', 'vxlan0', 'create');
    printcmd('ifconfig', 'vxlan1', 'create');
    printcmd('ifconfig', 'vxlan0',
	'parent', $obsd_l_if,
	'tunnel', $obsd_l_tunnel_addr, $mcast_l_tunnel_addr);
    printcmd('ifconfig', 'vxlan1',
	'parent', $obsd_r_if,
	'tunnel', $obsd_r_tunnel_addr, $mcast_r_tunnel_addr);
    printcmd('ifconfig', 'vxlan0', 'vnetid', $vxlan_l_vnetid);
    printcmd('ifconfig', 'vxlan1', 'vnetid', $vxlan_r_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "vxlan0";
    $obsd_r_ipdev = "vxlan1";

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'vxlan');
    }
    # configure Linux tunnel addresses
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'vxlan', 'id', $vxlan_l_vnetid, 'dstport', 4789,
	'dev', $lnx_if,
	'local', $lnx_l_tunnel_addr, 'group', $mcast_l_tunnel_addr);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'vxlan', 'id', $vxlan_r_vnetid, 'dstport', 4789,
	'dev', $lnx_if,
	'local', $lnx_r_tunnel_addr, 'group', $mcast_r_tunnel_addr);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_l_mtu = $lnx_r_mtu = 1600;
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'wg') {
    my @lnx_pub;
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', 'wireguard');
	printcmd('ssh', $ssh,
	    'wg genkey | tee wg-private.key | wg pubkey >wg-public.key');
    }
    chomp(my $lnx_l_pub = `ssh $lnx_l_ssh cat wg-public.key`);
    chomp(my $lnx_r_pub = `ssh $lnx_r_ssh cat wg-public.key`);

    my $lnx_l_port  = 0 + "71${line}1";
    my $obsd_l_port = 0 + "71${line}2";
    my $obsd_r_port = 0 + "71${line}3";
    my $lnx_r_port  = 0 + "71${line}4";

    # configure OpenBSD tunnel addresses
    printcmd('ifconfig', $obsd_l_if, 'inet', "$obsd_l_tunnel_addr/24");
    printcmd('ifconfig', $obsd_r_if, 'inet', "$obsd_r_tunnel_addr/24");
    printcmd('ifconfig', 'wg0', 'create');
    printcmd('ifconfig', 'wg1', 'create');
    chomp(my $obsd_l_key = `openssl rand -base64 32`);
    chomp(my $obsd_r_key = `openssl rand -base64 32`);
    printcmd('ifconfig', 'wg0', 'wgport', $obsd_l_port, 'wgkey', $obsd_l_key,
	'wgpeer', $lnx_l_pub, 'wgendpoint', $lnx_l_tunnel_addr, $lnx_l_port,
	'wgaip', $lnx_l_net, 'wgaip', $lnx_l_net6);
    printcmd('ifconfig', 'wg1', 'wgport', $obsd_r_port, 'wgkey', $obsd_r_key,
	'wgpeer', $lnx_r_pub, 'wgendpoint', $lnx_r_tunnel_addr, $lnx_r_port,
	'wgaip', $lnx_r_net, 'wgaip', $lnx_r_net6,);
    chomp(my $obsd_l_pub = `ifconfig wg0 | grep 'wgpubkey' | cut -d ' ' -f 2`);
    chomp(my $obsd_r_pub = `ifconfig wg1 | grep 'wgpubkey' | cut -d ' ' -f 2`);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "wg0";
    $obsd_r_ipdev = "wg1";

    # configure Linux tunnel addresses
    printcmd('ssh', $lnx_l_ssh, 'ip', 'address', 'add', $lnx_l_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'address', 'add', $lnx_r_tunnel_net,
	'dev', $lnx_if);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'wireguard');
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'name', $lnx_pdev,
	'type', 'wireguard');
    printcmd('ssh', $lnx_l_ssh, 'wg', 'set', $lnx_pdev,
	'listen-port', $lnx_l_port,
	'private-key', 'wg-private.key', 'peer', $obsd_l_pub,
	'allowed-ips', $obsd_l_net, 'allowed-ips', $obsd_l_net6,
	'allowed-ips', $obsd_r_net, 'allowed-ips', $obsd_r_net6,
	'endpoint', "$obsd_l_tunnel_addr:$obsd_l_port");
    printcmd('ssh', $lnx_r_ssh, 'wg', 'set', $lnx_pdev,
	'listen-port', $lnx_r_port,
	'private-key', 'wg-private.key', 'peer', $obsd_r_pub,
	'allowed-ips', $obsd_r_net, 'allowed-ips', $obsd_r_net6,
	'allowed-ips', $obsd_l_net, 'allowed-ips', $obsd_l_net6,
	'endpoint', "$obsd_r_tunnel_addr:$obsd_r_port");
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'bridge+vlan') {
    printcmd('ifconfig', 'bridge0', 'create');
    printcmd('ifconfig', 'vether0', 'create');
    printcmd('ifconfig', 'bridge0', 'add', $obsd_l_if);
    printcmd('ifconfig', 'bridge0', 'add', $obsd_r_if);
    printcmd('ifconfig', 'bridge0', 'add', 'vether0');
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    printcmd('ifconfig', 'bridge0', 'up');

    # OpenBSD bridge port has only one vether interface
    $obsd_l_ipdev = "vether0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6) = ($lnx_r_net_flat, $lnx_r_net6_flat);
    (@lnx_r_net_range, @lnx_r_net6_range) =
	(@lnx_r_net_range_flat, @lnx_r_net6_range_flat);

    # bridged vlans have a common id
    my $vlan_vnetid = "2${line}0";

    printcmd('ifconfig', 'vlan0', 'create');
    printcmd('ifconfig', 'vlan0', 'parent', $obsd_l_ipdev,
	'vnetid', $vlan_vnetid);
    printcmd('ifconfig', $obsd_l_ipdev, 'up');
    $obsd_l_ipdev = "vlan0";

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'vlan+bridge') {
    my $vlan_l_vnetid = "2${line}1";
    my $vlan_r_vnetid = "2${line}2";

    printcmd('ifconfig', 'vlan0', 'create');
    printcmd('ifconfig', 'vlan1', 'create');
    printcmd('ifconfig', 'vlan0', 'parent', $obsd_l_if,
	'vnetid', $vlan_l_vnetid);
    printcmd('ifconfig', 'vlan1', 'parent', $obsd_r_if,
	'vnetid', $vlan_r_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "vlan0";
    $obsd_r_ipdev = "vlan1";

    if ($modify eq 'direct') {
	# both linux must be in same vlan
	$vlan_r_vnetid = $vlan_l_vnetid;
    }
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_l_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_r_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;

    printcmd('ifconfig', 'bridge0', 'create');
    printcmd('ifconfig', 'vether0', 'create');
    printcmd('ifconfig', 'bridge0', 'add', $obsd_l_ipdev);
    printcmd('ifconfig', 'bridge0', 'add', $obsd_r_ipdev);
    printcmd('ifconfig', 'bridge0', 'add', 'vether0');
    printcmd('ifconfig', $obsd_l_ipdev, 'up');
    printcmd('ifconfig', $obsd_r_ipdev, 'up');
    printcmd('ifconfig', 'bridge0', 'up');

    # OpenBSD bridge port has only one vether interface
    $obsd_l_ipdev = "vether0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6) = ($lnx_r_net_flat, $lnx_r_net6_flat);
    (@lnx_r_net_range, @lnx_r_net6_range) =
	(@lnx_r_net_range_flat, @lnx_r_net6_range_flat);
} elsif ($pseudo eq 'veb+vlan') {
    printcmd('ifconfig', 'veb0', 'create');
    printcmd('ifconfig', 'vport0', 'create');
    printcmd('ifconfig', 'veb0', 'add', $obsd_l_if);
    printcmd('ifconfig', 'veb0', 'add', $obsd_r_if);
    printcmd('ifconfig', 'veb0', 'add', 'vport0');
    printcmd('ifconfig', 'veb0', 'tagged', $obsd_l_if, 'all');
    printcmd('ifconfig', 'veb0', 'tagged', $obsd_r_if, 'all');
    printcmd('ifconfig', 'veb0', 'tagged', 'vport0', 'all');
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    printcmd('ifconfig', 'veb0', 'up');

    # OpenBSD veb port has only one interface
    $obsd_l_ipdev = "vport0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6, @lnx_r_net_range, @lnx_r_net6_range) =
	($lnx_r_net_flat, $lnx_r_net6_flat,
	@lnx_r_net_range_flat, @lnx_r_net6_range_flat);

    # bridged vlans have a common id
    my $vlan_vnetid = "2${line}0";

    printcmd('ifconfig', 'vlan0', 'create');
    printcmd('ifconfig', 'vlan0', 'parent', $obsd_l_ipdev,
	'vnetid', $vlan_vnetid);
    printcmd('ifconfig', $obsd_l_ipdev, 'up');
    $obsd_l_ipdev = "vlan0";

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'veb+vtag') {
    # bridged vlans have a common id
    my $vlan_vnetid = "2${line}0";

    printcmd('ifconfig', 'veb0', 'create');
    printcmd('ifconfig', 'vport0', 'create');
    printcmd('ifconfig', 'veb0', 'add', $obsd_l_if);
    printcmd('ifconfig', 'veb0', 'add', $obsd_r_if);
    printcmd('ifconfig', 'veb0', 'add', 'vport0');
    printcmd('ifconfig', 'veb0', 'tagged', $obsd_l_if, $vlan_vnetid);
    printcmd('ifconfig', 'veb0', 'tagged', $obsd_r_if, $vlan_vnetid);
    printcmd('ifconfig', 'veb0', 'untagged', 'vport0', $vlan_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    printcmd('ifconfig', 'veb0', 'up');

    # OpenBSD veb port has only one interface
    $obsd_l_ipdev = "vport0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6, @lnx_r_net_range, @lnx_r_net6_range) =
	($lnx_r_net_flat, $lnx_r_net6_flat,
	@lnx_r_net_range_flat, @lnx_r_net6_range_flat);

    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;
} elsif ($pseudo eq 'vlan+veb') {
    my $vlan_l_vnetid = "2${line}1";
    my $vlan_r_vnetid = "2${line}2";

    printcmd('ifconfig', 'vlan0', 'create');
    printcmd('ifconfig', 'vlan1', 'create');
    printcmd('ifconfig', 'vlan0', 'parent', $obsd_l_if,
	'vnetid', $vlan_l_vnetid);
    printcmd('ifconfig', 'vlan1', 'parent', $obsd_r_if,
	'vnetid', $vlan_r_vnetid);
    printcmd('ifconfig', $obsd_l_if, 'up');
    printcmd('ifconfig', $obsd_r_if, 'up');
    $obsd_l_ipdev = "vlan0";
    $obsd_r_ipdev = "vlan1";

    if ($modify eq 'direct') {
	# both linux must be in same vlan
	$vlan_r_vnetid = $vlan_l_vnetid;
    }
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'modprobe', '8021q');
    }
    printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_l_vnetid);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'add', 'link', $lnx_if,
	'name', $lnx_pdev, 'type', 'vlan', 'id', $vlan_r_vnetid);
    foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_if, 'up');
    }
    $lnx_ipdev = $lnx_pdev;

    printcmd('ifconfig', 'veb0', 'create');
    printcmd('ifconfig', 'vport0', 'create');
    printcmd('ifconfig', 'veb0', 'add', $obsd_l_ipdev);
    printcmd('ifconfig', 'veb0', 'add', $obsd_r_ipdev);
    printcmd('ifconfig', 'veb0', 'add', 'vport0');
    printcmd('ifconfig', $obsd_l_ipdev, 'up');
    printcmd('ifconfig', $obsd_r_ipdev, 'up');
    printcmd('ifconfig', 'veb0', 'up');

    # OpenBSD veb port has only one interface
    $obsd_l_ipdev = "vport0";
    $obsd_r_ipdev = undef;
    ($obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();

    # left and right network is flat by reducing prefix length
    ($pfxlen, $pfxlen6, $obsd_l_net, $obsd_l_net6) =
	($pfxlen_flat, $pfxlen6_flat, $obsd_l_net_flat, $obsd_l_net6_flat);
    ($lnx_l_net, $lnx_l_net6) = ($lnx_l_net_flat, $lnx_l_net6_flat);
    ($lnx_r_net, $lnx_r_net6, @lnx_r_net_range, @lnx_r_net6_range) =
	($lnx_r_net_flat, $lnx_r_net6_flat,
	@lnx_r_net_range_flat, @lnx_r_net6_range_flat);
}
# XXX: tpmr, ipsec

if ($modify eq 'direct') {
    $lnx_ipdev = $lnx_d_pdev if $lnx_ipdev eq $lnx_pdev;

    # do not configure openbsd interfaces
    ($obsd_l_ipdev, $obsd_r_ipdev,
	@obsd_l_dest_addr, @obsd_l_dest_addr6,
	@obsd_r_dest_addr, @obsd_r_dest_addr6,
	$obsd_l_addr, $obsd_l_net, $obsd_r_addr6, $obsd_l_net6,
	$obsd_r_addr, $obsd_r_net, $obsd_r_addr6, $obsd_r_net6) = ();
}

# configure OpenBSD addresses

if ($obsd_l_ipdev) {
    printcmd('ifconfig', $obsd_l_ipdev,
	'inet', "$obsd_l_addr/$pfxlen", @obsd_l_dest_addr);
    printcmd('ifconfig', $obsd_l_ipdev,
	'inet6', "$obsd_l_addr6/$pfxlen6", @obsd_l_dest_addr6);
    foreach my $addr (@obsd_l_addr_range) {
	printcmd('ifconfig', $obsd_l_ipdev, 'inet', "$addr/32", 'alias');
    }
    foreach my $addr (@obsd_l_addr6_range) {
	printcmd('ifconfig', $obsd_l_ipdev, 'inet6', "$addr/128", 'alias');
    }
    printcmd('ifconfig', $obsd_l_ipdev, 'mtu', $obsd_l_mtu)
	if $obsd_l_ipdev ne $obsd_l_if && $obsd_l_mtu != 1500;
    printcmd('ifconfig', $obsd_l_ipdev, 'up');
}
if ($obsd_r_ipdev) {
    printcmd('ifconfig', $obsd_r_ipdev, 'inet',
	"$obsd_r_addr/$pfxlen", @obsd_r_dest_addr);
    printcmd('ifconfig', $obsd_r_ipdev, 'inet6',
	"$obsd_r_addr6/$pfxlen6", @obsd_r_dest_addr6);
    printcmd('ifconfig', $obsd_r_ipdev, 'mtu', $obsd_r_mtu)
	if $obsd_r_ipdev ne $obsd_r_if && $obsd_r_mtu != 1500;
    printcmd('ifconfig', $obsd_r_ipdev, 'up');
}
if (@obsd_l_dest_addr) {
    printcmd('route', 'add', $obsd_l_net, @obsd_l_dest_addr);
}
if (@obsd_l_dest_addr6) {
    printcmd('route', 'add', $obsd_l_net6, @obsd_l_dest_addr6);
}
if (@obsd_r_dest_addr) {
    printcmd('route', 'add', $obsd_r_net, @obsd_r_dest_addr);
}
if (@obsd_r_dest_addr6) {
    printcmd('route', 'add', $obsd_r_net6, @obsd_r_dest_addr6);
}

# configure Linux addresses and routes

printcmd('ssh', $lnx_l_ssh, 'ip', 'link', 'set', 'mtu', $lnx_l_mtu,
    'dev', $lnx_if);
printcmd('ssh', $lnx_r_ssh, 'ip', 'link', 'set', 'mtu', $lnx_r_mtu,
    'dev', $lnx_if);
printcmd('ssh', $lnx_l_ssh, qw(
    for net in), $lnx_l_net, $lnx_l_net6, qw(; do
	ip address add $net dev), $lnx_ipdev, qw(;
    done));
printcmd('ssh', $lnx_r_ssh, qw(
    for net in),
    $lnx_r_net, $lnx_r_net6, @lnx_r_net_range, @lnx_r_net6_range, qw(; do
	ip address add $net dev), $lnx_ipdev, qw(;
    done));
foreach my $ssh ($lnx_l_ssh, $lnx_r_ssh) {
    printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $lnx_ipdev, 'up');
}
if ($obsd_r_ipdev) {
    printcmd('ssh', $lnx_l_ssh, 'ip', 'route', 'add', $obsd_r_net,
	'via', $obsd_l_addr, 'dev', $lnx_ipdev);
    printcmd('ssh', $lnx_l_ssh, 'ip', 'route', 'add', $obsd_r_net6,
	'via', $obsd_l_addr6, 'dev', $lnx_ipdev);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'route', 'add', $obsd_l_net,
	'via', $obsd_r_addr, 'dev', $lnx_ipdev);
    printcmd('ssh', $lnx_r_ssh, 'ip', 'route', 'add', $obsd_l_net6,
	'via', $obsd_r_addr6, 'dev', $lnx_ipdev);
}

# configure addresses and routes for multiple Linux hosts

if ($pseudo eq 'none' && $multi) {
    for (my $i = 0; $i < @linux_if; $i++) {
	if ($obsd_l_ipdev) {
	    printcmd('ifconfig', $obsd_l_ipdev,
		'inet', "$obsd_li_addr$i/32", 'alias');
	    printcmd('ifconfig', $obsd_l_ipdev,
		'inet6', "$obsd_li_addr6$i/128", 'alias');
	}
	printcmd('ssh', $linux_left_ssh[$i], qw(
	    for net in),
	    "${lnx_li_addr}${i}/${pfxlen}", "${lnx_li_addr6}${i}/${pfxlen6}",
	     qw(; do
		ip address add $net dev), $linux_if[$i], qw(;
	    done));
	printcmd('ssh', $linux_right_ssh[$i], qw(
	    for net in),
	    "${lnx_ri_addr}${i}/${pfxlen}", "${lnx_ri_addr6}${i}/${pfxlen6}",
	    qw(; do
		ip address add $net dev), $linux_if[$i], qw(;
	    done));
    }
}
for (my $i = 0; $i < @linux_if; $i++) {
    foreach my $ssh ($linux_left_ssh[$i], $linux_right_ssh[$i]) {
	printcmd('ssh', $ssh, 'ip', 'link', 'set', 'dev', $linux_if[$i], 'up');
    }
}
for (my $i = 1; $modify ne 'direct' && $pseudo eq 'none' && $i < @linux_if;
    $i++) {
    printcmd('ssh', $linux_left_ssh[$i], 'ip', 'route', 'add', $obsd_r_net,
	'via', $obsd_l_addr, 'dev', $linux_if[$i]);
    printcmd('ssh', $linux_left_ssh[$i], 'ip', 'route', 'add', $obsd_r_net6,
	'via', $obsd_l_addr6, 'dev', $linux_if[$i]);
    printcmd('ssh', $linux_right_ssh[$i], 'ip', 'route', 'add', $obsd_l_net,
	'via', $obsd_r_addr, 'dev', $linux_if[$i]);
    printcmd('ssh', $linux_right_ssh[$i], 'ip', 'route', 'add', $obsd_l_net6,
	'via', $obsd_r_addr6, 'dev', $linux_if[$i]);
}

# configure addresses and routes for trex setup on linux and openbsd

if ($modify ne 'direct' && $pseudo eq 'none' && $trex) {
    printcmd('ssh', $trex_ssh,
	'cd', $trexpath, '&&', './dpdk_setup_ports.py',
	'--no-prompt',
	'--create', $trex_left_if, $trex_right_if,
	'--ips', $trex_lnx_l_addr, $trex_lnx_r_addr,
	'--def-gws', $trex_obsd_l_addr, $trex_obsd_r_addr,
	'-o', '/etc/trex_cfg.yaml');
    printcmd('ifconfig', $obsd_l_ipdev, 'inet', "$trex_obsd_l_addr/24",
	'alias');
    printcmd('ifconfig', $obsd_r_ipdev, 'inet', "$trex_obsd_r_addr/24",
	'alias');
    printcmd('route', 'add', $trex_l_net, $trex_lnx_l_addr);
    printcmd('route', 'add', $trex_r_net, $trex_lnx_r_addr);
}

print "waiting for interface link\n" if $opts{v};
sleep(3);
sleep(5) if $pseudo eq 'carp';
if ($modify ne 'direct') {
    ping_check();
}

# link speed is known after interfaces are up, slower side limits UDP bitrate
my $bitrate = get_bitrate();

my $bits = "$bitrate bit";
$bits =~ s/^0 bit$/unlimited/;
$bits =~ s/000 bit$/ Kbit/;
$bits =~ s/000 Kbit$/ Mbit/;
$bits =~ s/000 Mbit$/ Gbit/;
$bits =~ s/000 Gbit$/ Tbit/;
print "\nnew config created: modify $modify, iface $iface, pseudo $pseudo, ",
    "rate $bits\n\n";

# only run interface creation, and network setup
exit unless %testmode;

# tcpbench tests

my @tcpbench_subvalues;
sub tcpbench_parser {
    my ($line, $log) = @_;
    if ($line =~ m{ ([kmgt]?)bps: +([\d.]+) }i) {
	my $value = $2;
	my $unit = lc($1);
	if ($unit eq '') {
	} elsif ($unit eq 'k') {
	    $value *= 1000;
	} elsif ($unit eq 'm') {
	    $value *= 1000*1000;
	} elsif ($unit eq 'g') {
	    $value *= 1000*1000*1000;
	} elsif ($unit eq 't') {
	    $value *= 1000*1000*1000*1000;
	} else {
	    print $log "FAILED unknown unit $1\n" if $log;
	    print "FAILED unknown unit $1\n" if $opts{v};
	    return;
	}
	push @tcpbench_subvalues, $value;
    }
    return 1;
}

sub tcpbench_finalize {
    my ($log) = @_;
    unless (@tcpbench_subvalues) {
	print $log "FAILED no sub values\n" if $log;
	print "FAILED no sub values\n" if $opts{v};
	return;
    }
    if (@tcpbench_subvalues >= 5) {
	# first and last value have higher variance, take middle values
	shift @tcpbench_subvalues;
	pop @tcpbench_subvalues;
    }
    my $value = 0;
    $value += $_ foreach @tcpbench_subvalues;
    $value /= @tcpbench_subvalues;
    undef @tcpbench_subvalues;
    # too much precision is useless and produces ugly output
    $value =~ s/\..*//;
    print $tr "VALUE $value bits/sec sender\n";
    return 1;
}

# udpbench tests

sub udpbench_parser {
    my ($line, $log) = @_;
    if ($line =~ m{^(send|recv): .*, bit/s ([\d.e+]+)\b}) {
	my $direction = $1;
	my $value = 0 + $2;
	print $tr "VALUE $value bits/sec $direction\n";
    }
    return 1;
}

# netbench tests

my $netbench = "$netlinkdir/netbench.pl";

sub netbench_parser {
    my ($line, $log) = @_;
    if ($line =~ m{^(send|recv)all:.* bit/s ([\d.e+]+)\b}) {
	my $direction = $1;
	my $value = 0 + $2;
	print $tr "VALUE $value bits/sec $direction\n";
    }
    return 1;
}

# iperf3 tests

my %iperf3_ids;
sub iperf3_initialize {
    undef %iperf3_ids;
    return 1;
}

sub iperf3_parser {
    my ($line, $log) = @_;
    my $id;
    if ($line =~ m{^\[ *(\w+)\] }) {
	$id = $1;
	$iperf3_ids{$id}++ if $id =~ /^\d+$/;
    }
    if ($line =~ m{ ([\d.]+) +([kmgt]?)bits/sec(?:.* (sender|receiver))?}i) {
	my $value = $1;
	my $unit = lc($2);
	if ($unit eq '') {
	} elsif ($unit eq 'k') {
	    $value *= 1000;
	} elsif ($unit eq 'm') {
	    $value *= 1000*1000;
	} elsif ($unit eq 'g') {
	    $value *= 1000*1000*1000;
	} elsif ($unit eq 't') {
	    $value *= 1000*1000*1000*1000;
	} else {
	    print $log "FAILED unknown unit $2\n" if $log;
	    print "FAILED unknown unit $2\n" if $opts{v};
	    return;
	}
	if ($3) {
	    # with -P parallel connections parse only summary
	    if (keys %iperf3_ids <= 1 || $id eq "SUM") {
		print $tr "VALUE $value bits/sec $3\n";
		undef %iperf3_ids;
	    }
	}
    }
    return 1;
}

# trex tests

my %trex_ids;
sub trex_initialize {
    undef %trex_ids;
    return 1;
}

sub trex_parser {
    my ($line, $log) = @_;
    my $byte = qr/(\d+) bytes?/;
    if ($line =~ m{ Total-(tx|rx)-bytes *: $byte}) {
	$trex_ids{$1} = $2;
    }
    my $sec = qr/([\d.]+)  sec/;
    if ($line =~ m{ m_traffic_duration [| ]+ $sec [| ]+ $sec [| ]+}) {
	my $value = int($trex_ids{tx} * 8 / $1);
	print $tr "VALUE $value bits/sec tx\n";
	$value = int($trex_ids{rx} * 8 / $2);
	print $tr "VALUE $value bits/sec rx\n";
    }
    return 1;
}

# ping tests

my $pingflood_loss;
sub pingflood_parser {
    my ($line, $log) = @_;
    my ($min, $avg, $max, $stddev);
    if ($line =~ m{^(\d+) packets transmitted, (\d+) received,.* ([\.\d]+)% packet loss, time ([\.\d]+)ms$}) {
	$pingflood_loss = 0 + $3;
	print $tr "SUBVALUE $1 packet transmit\n";
	print $tr "SUBVALUE $2 packet receive\n";
	print $tr "SUBVALUE $pingflood_loss percent loss\n";
    }
    if ($line =~ m{^(\d+) packets transmitted, (\d+) packets received, ([\.\d]+)% packet loss$}) {
	$pingflood_loss = 0 + $3;
	print $tr "SUBVALUE $1 packet transmit\n";
	print $tr "SUBVALUE $2 packet receive\n";
	print $tr "SUBVALUE $pingflood_loss percent loss\n";
    }
    if ($line =~ m{^rtt min/avg/max/mdev = ([\.\d]+)/([\.\d]+)/([\.\d]+)/([\.\d]+) ms, (:?pipe \d+, )?ipg/ewma ([\.\d]+)/([\.\d]+) ms$}) {
	print $tr "SUBVALUE $1 ms min\n";
	print $tr "VALUE $2 ms avg\n";
	print $tr "VALUE $3 ms max\n";
	print $tr "SUBVALUE $4 ms stddev\n";
    }
    if ($line =~ m{^round-trip min/avg/max/std-dev = ([\.\d]+)/([\.\d]+)/([\.\d]+)/([\.\d]+) ms$}) {
	print $tr "SUBVALUE $1 ms min\n";
	print $tr "VALUE $2 ms avg\n";
	print $tr "VALUE $3 ms max\n";
	print $tr "SUBVALUE $4 ms stddev\n";
    }
    return 1;
}

sub pingflood_finalize {
    my ($log) = @_;
    unless (defined $pingflood_loss) {
	print $log "FAILED no packet loss value\n" if $log;
	print "FAILED no packet loss value\n" if $opts{v};
	return;
    }
    unless ($pingflood_loss == 0) {
	print $log "FAILED $pingflood_loss\% packet loss\n" if $log;
	print "FAILED $pingflood_loss\% packet loss\n" if $opts{v};
	return;
    }
    undef $pingflood_loss;
    return 1;
}

my @tests;
push @tests, (
    {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'ping', '-qfc10000', $lnx_r_addr],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    }, $modify eq 'direct' ? () : ({
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'ping', '-qfc10000', $obsd_l_addr],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    }, {
	# send
	testcmd => ['ping', '-qfc10000', $lnx_r_addr],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    })
) if ($testmode{icmp4});
push @tests, (
    {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'ping6', '-qfc10000', $lnx_r_addr6],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    }, $modify eq 'direct' ? () : ({
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'ping6', '-qfc10000', $obsd_l_addr6],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    }, {
	# send
	testcmd => ['ping6', '-qfc10000', $lnx_r_addr6],
	parser => \&pingflood_parser,
	finalize => \&pingflood_finalize,
    })
) if ($testmode{icmp6});
push @tests, {
    testcmd => \&tcpbench_server_startup,
} if ($testmode{tcp4} || $testmode{tcp6});
push @tests, (
    {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    $lnx_r_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    '-n100', $lnx_r_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, $modify eq 'direct' ? () : ({
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    $obsd_l_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10', '-n100',
	    $obsd_l_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# send
	testcmd => ['tcpbench', '-S1000000', '-t10', $lnx_r_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# send
	testcmd => ['tcpbench', '-S1000000', '-t10', '-n100', $lnx_r_addr],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    })
) if ($testmode{tcp4});
push @tests, (
    {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    $lnx_r_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# forward
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    '-n100', $lnx_r_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, $modify eq 'direct' ? () : ({
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    $obsd_l_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# receive
	testcmd => ['ssh', $lnx_l_ssh, 'tcpbench', '-S1000000', '-t10',
	    '-n100', $obsd_l_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# send
	testcmd => ['tcpbench', '-S1000000', '-t10', $lnx_r_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    }, {
	# send
	testcmd => ['tcpbench', '-S1000000', '-t10', '-n100', $lnx_r_addr6],
	parser => \&tcpbench_parser,
	finalize => \&tcpbench_finalize,
    })
) if ($testmode{tcp6});
push @tests, {
    testcmd => \&tcpbench_server_shutdown,
} if ($testmode{tcp4} || $testmode{tcp6} ||
    $testmode{splice4} || $testmode{splice6});
foreach my $mode ($modify eq 'direct' ? () : qw(tcpsplice tcpcopy)) {
    push @tests, (
	{
	    testcmd => [$netbench,
		'-v',
		'-b1000000',
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-A$obsd_l_addr_range[0]",
		"-a$lnx_r_addr_range[0]",
		'-t10',
		$mode],
	    parser => \&netbench_parser,
	}, {
	    testcmd => [$netbench,
		'-v',
		'-b1000000',
		'-N10',
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-A$obsd_l_addr_range[0]",
		"-a$lnx_r_addr_range[0]",
		'-t10',
		$mode],
	    parser => \&netbench_parser,
	}
    ) if $testmode{splice4};
    push @tests, (
	{
	    testcmd => [$netbench,
		'-v',
		'-b1000000',
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-A$obsd_l_addr6_range[0]",
		"-a$lnx_r_addr6_range[0]",
		'-t10',
		$mode],
	    parser => \&netbench_parser,
	}, {
	    testcmd => [$netbench,
		'-v',
		'-b1000000',
		'-N10',
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-A$obsd_l_addr6_range[0]",
		"-a$lnx_r_addr6_range[0]",
		'-t10',
		$mode],
	    parser => \&netbench_parser,
	}
    ) if $testmode{splice6};
}
# If Linux sends faster than the receiving link, queues on the path overflow.
# Then most fragments lose their counterpart and nearly no datagram is complete.
# Limit the bitrate of single stream fragments to the speed of the interface.
foreach my $parallel (0, 10) {
    foreach my $frame (0, 1, 2) {
	push @tests, (
	    {
		# forward
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) :
			$frame > 1 ? ("-B$bitrate") : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-c$lnx_l_ssh",
		    "-s$lnx_r_ssh",
		    "-a$lnx_r_addr_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    }, $modify eq 'direct' ? () : ({
		# receive
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) :
			$frame > 1 ? ("-B$bitrate") : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-c$lnx_l_ssh",
		    "-a$obsd_l_addr_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    }, {
		# send
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-s$lnx_r_ssh",
		    "-a$lnx_r_addr_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    })
	) if $testmode{udp4};
	push @tests, (
	    {
		# forward
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) :
			$frame > 1 ? ("-B$bitrate") : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-c$lnx_l_ssh",
		    "-s$lnx_r_ssh",
		    "-a$lnx_r_addr6_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    }, $modify eq 'direct' ? () : ({
		# receive
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) :
			$frame > 1 ? ("-B$bitrate") : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-c$lnx_l_ssh",
		    "-a$obsd_l_addr6_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    }, {
		# send
		testcmd => [$netbench,
		    '-v',
		    ($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		    '-b1000000',
		    ($parallel ? ('-d1') : ()),
		    "-f$frame",
		    ($parallel ? ('-i0') : ()),
		    ($parallel ? ("-N$parallel") : ()),
		    "-s$lnx_r_ssh",
		    "-a$lnx_r_addr6_range[0]",
		    '-t10',
		    'udpbench'],
		parser => \&netbench_parser,
	    })
	) if $testmode{udp6};
    }
}
foreach my $frame ($modify eq 'direct' ? () : (0, 1)) {
    push @tests, {
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    "-f$frame",
	    '-i0',
	    '-N10',
	    "-c$lnx_l_ssh",
	    "-s$lnx_r_ssh",
	    "-A$obsd_l_addr_range[0]",
	    "-a$lnx_r_addr_range[0]",
	    '-t10',
	    'udpsplice'],
	parser => \&netbench_parser,
    } if $testmode{splice4};
    push @tests, {
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    "-f$frame",
	    '-i0',
	    '-N10',
	    "-c$lnx_l_ssh",
	    "-s$lnx_r_ssh",
	    "-A$obsd_l_addr6_range[0]",
	    "-a$lnx_r_addr6_range[0]",
	    '-t10',
	    'udpsplice'],
	parser => \&netbench_parser,
    } if $testmode{splice6};
}
{
    my $parallel = 10;
    my $frame = 0;
    push @tests, (
	{
	    # forward
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-a$lnx_r_addr_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	}, $modify eq 'direct' ? () : ({
	    # receive
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-c$lnx_l_ssh",
		"-a$obsd_l_addr_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	}, {
	    # send
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-s$lnx_r_ssh",
		"-a$lnx_r_addr_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	})
    ) if $testmode{mmsg4};
    push @tests, (
	{
	    # forward
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-c$lnx_l_ssh",
		"-s$lnx_r_ssh",
		"-a$lnx_r_addr6_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	}, $modify eq 'direct' ? () : ({
	    # receive
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-c$lnx_l_ssh",
		"-a$obsd_l_addr6_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	}, {
	    # send
	    testcmd => [$netbench,
		'-v',
		($parallel ? ('-B'.($bitrate / $parallel)) : ()),
		'-b1000000',
		($parallel ? ('-d1') : ()),
		"-f$frame",
		($parallel ? ('-i0') : ()),
		'-m1000',
		($parallel ? ("-N$parallel") : ()),
		"-s$lnx_r_ssh",
		"-a$lnx_r_addr6_range[0]",
		'-t10',
		'udpbench'],
	    parser => \&netbench_parser,
	})
    ) if $testmode{mmsg6};
}

push @tests, (
    {
	# forward
	initialize => -f "/usr/local/sbin/smcrouted" ? sub {
	    all4routed_conf();
	    smcrouted_startup();
	} : -f "/usr/local/sbin/igmpproxy" ? sub {
	    all4routed_conf();
	    igmpproxy_startup(); sleep 3; 1;
	} : sub {
	    all4routed_conf();
	    mrouted_startup(); sleep 3; 1;
	},
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$lnx_r_addr",
	    "-S$lnx_l_addr",
	    "-c$lnx_l_ssh",
	    "-s$lnx_r_ssh",
	    "-a$mcast_r_addr",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
	finalize => sub {
	    eval { mrouted_shutdown() };
	    eval { igmpproxy_shutdown() };
	    eval { smcrouted_shutdown() }; 1
	},
    }, $modify eq 'direct' ? () : ({
	# receive
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$obsd_l_addr",
	    "-S$lnx_l_addr",
	    "-c$lnx_l_ssh",
	    "-a$mcast_l_addr",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
    }, {
	# send
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$lnx_r_addr",
	    '-S'.($obsd_r_addr // $obsd_l_addr),  # undef for bridge and veb
	    "-s$lnx_r_ssh",
	    "-a$mcast_r_addr",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
    })
) if $testmode{mcast4};
push @tests, (
    ! -f "/usr/local/sbin/smcrouted" ? () : ({
	# forward
	initialize => sub {
	    smcrouted_conf(
		[$obsd_l_ipdev, $obsd_l_addr6], [$obsd_r_ipdev, $obsd_r_addr6],
		\@icmp6_l_net6, \@icmp6_r_net6, $mcast_r_net6,
		[$management_if]
	    );
	    smcrouted_startup();
	},
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$lnx_ipdev",
	    "-S$lnx_ipdev",
	    "-c$lnx_l_ssh",
	    "-s$lnx_r_ssh",
	    "-a$mcast_r_addr6",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
	finalize => sub { eval { smcrouted_shutdown() }; 1 },
    }), $modify eq 'direct' ? () : ({
	# receive
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$obsd_l_ipdev",
	    "-S$lnx_ipdev",
	    "-c$lnx_l_ssh",
	    "-a$mcast_l_addr6",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
    }, {
	# send
	testcmd => [$netbench,
	    '-v',
	    '-B'.($bitrate / 10),
	    '-b1000000',
	    '-d1',
	    '-f1',
	    '-i0',
	    '-N10',
	    "-R$lnx_ipdev",
	    '-S'.($obsd_r_ipdev // $obsd_l_ipdev),  # undef for bridge and veb
	    "-s$lnx_r_ssh",
	    "-a$mcast_r_addr6",
	    '-t10',
	    'udpbench'],
	parser => \&netbench_parser,
    })
) if $testmode{mcast6};

push @tests, {
    testcmd => \&iperf3_server_startup,
} if ($testmode{iperf4} || $testmode{iperf6});
push @tests, (
    {
	# forward
	initialize => \&iperf3_initialize,
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', "-c${lnx_r_addr}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, $modify eq 'direct' ? () : ({
	# splice
	initialize => \&iperf3_initialize,
	initcmd => ['splicebench', '-I', '-b204800', '-n15', '-t10',
	    $obsd_l_addr, $lnx_r_addr],
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', "-c${obsd_l_addr}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# copy
	initialize => \&iperf3_initialize,
	initcmd => ['splicebench', '-c', '-I', '-b204800', '-n15', '-t10',
	    $obsd_l_addr, $lnx_r_addr],
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', '-i1', "-c${obsd_l_addr}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# receive
	initialize => \&iperf3_initialize,
	testcmd => ['iperf3', "-c${lnx_l_addr}",
	    '-w200k', '-P15', '-t10', '-R'],
	parser => \&iperf3_parser,
    }, {
	# send
	initialize => \&iperf3_initialize,
	testcmd => ['iperf3', "-c${lnx_r_addr}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    })
) if $testmode{iperf4};
push @tests, (
    {
	# forward
	initialize => \&iperf3_initialize,
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', '-6', "-c${lnx_r_addr6}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, $modify eq 'direct' ? () : ({
	# splice
	initialize => \&iperf3_initialize,
	initcmd => ['splicebench', '-I', '-b204800', '-n15', '-t10',
	    "[${obsd_l_addr6}]", "[${lnx_r_addr6}]"],
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', '-6', "-c${obsd_l_addr6}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# copy
	initialize => \&iperf3_initialize,
	initcmd => ['splicebench', '-c', '-I', '-b204800', '-n15', '-t10',
	    "[${obsd_l_addr6}]", "[${lnx_r_addr6}]"],
	testcmd => ['ssh', $lnx_l_ssh,
	    'iperf3', '-i1', '-6', "-c${obsd_l_addr6}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# receive
	initialize => \&iperf3_initialize,
	testcmd => ['iperf3', '-6', "-c${lnx_l_addr6}",
	    '-w200k', '-P15', '-t10', '-R'],
	parser => \&iperf3_parser,
    }, {
	# send
	initialize => \&iperf3_initialize,
	testcmd => ['iperf3', '-6', "-c${lnx_r_addr6}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    })
) if $testmode{iperf6};

push @tests, (
    {
	# forward
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['ssh', "{multileft}",
	    'iperf3', "-c${lnx_ri_addr}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, $modify eq 'direct' ? () : ({
	# splice
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	initcmd => ['splicebench', '-I', '-b204800', '-n15', '-t10',
	    '-N'. scalar @linux_if,
	    "${obsd_li_addr}0", "${lnx_ri_addr}0"],
	testcmd => ['ssh', "{multileft}",
	    'iperf3', "-c${obsd_li_addr}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# copy
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	initcmd => ['splicebench', '-c', '-I', '-b204800', '-n15', '-t10',
	    '-N'. scalar @linux_if,
	    "${obsd_li_addr}0", "${lnx_ri_addr}0"],
	testcmd => ['ssh', "{multileft}",
	    'iperf3', '-i1', "-c${obsd_li_addr}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# receive
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['iperf3', "-c${lnx_li_addr}{multiple}",
	    '-w200k', '-P15', '-t10', '-R'],
	parser => \&iperf3_parser,
    }, {
	# send
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['iperf3', "-c${lnx_ri_addr}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    })
) if $testmode{iperf4} && $pseudo eq 'none' && $multi;
push @tests, (
    {
	# forward
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['ssh', "{multileft}",
	    'iperf3', '-6', "-c${lnx_ri_addr6}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, $modify eq 'direct' ? () : ({
	# splice
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	initcmd => ['splicebench', '-I', '-b204800', '-n15', '-t10',
	    '-N'. scalar @linux_if,
	    "[${obsd_li_addr6}0]", "[${lnx_ri_addr6}0]"],
	testcmd => ['ssh', "{multileft}",
	    'iperf3', '-6', "-c${obsd_li_addr6}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# copy
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	initcmd => ['splicebench', '-c', '-I', '-b204800', '-n15', '-t10',
	    '-N'. scalar @linux_if,
	    "[${obsd_li_addr6}0]", "[${lnx_ri_addr6}0]"],
	testcmd => ['ssh', "{multileft}",
	    'iperf3', '-i1', '-6', "-c${obsd_li_addr6}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    }, {
	# receive
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['iperf3', '-6', "-c${lnx_li_addr6}{multiple}",
	    '-w200k', '-P15', '-t10', '-R'],
	parser => \&iperf3_parser,
    }, {
	# send
	initialize => \&iperf3_initialize,
	multiple => scalar @linux_if,
	testcmd => ['iperf3', '-6', "-c${lnx_ri_addr6}{multiple}",
	    '-w200k', '-P15', '-t10'],
	parser => \&iperf3_parser,
    })
) if $testmode{iperf6} && $pseudo eq 'none' && $multi;

push @tests, $modify eq 'direct' ? () : (
    {
	# splice
	initialize => sub { relayd_conf(); relayd_startup();
	    trex_initialize() },
	testcmd => ['ssh', $trex_ssh,
	    'cd', $trexpath, '&&', './t-rex-64',
	    qw(--astf -f astf/http_simple.py -m 1000 -d 10)],
	parser => \&trex_parser,
	finalize => sub { relayd_shutdown(); 1 },
    }
) if $testmode{trex4} && $trex && $pseudo eq 'none';

my @stats = (
    { statcmd => [ netstat => '-s' ] },
    { statcmd => [ netstat => '-m' ] },
    { statcmd => [ netstat => '-inv' ] },
    { statcmd => [ netstat => '-binv' ] },
    { statcmd => [ netstat => '-nr' ] },
    { statcmd => [ vmstat => '-mv' ] },
    { statcmd => [ vmstat => '-s' ] },
    { statcmd => [ vmstat => '-iz' ] },
    { statcmd => [ kstat => "${obsd_l_if}:::", "${obsd_r_if}:::" ] },
);

local $SIG{ALRM} = 'IGNORE';
my $i = 0;
TEST:
foreach my $t (@tests) {
    printf("test %d/%d", ++$i, scalar @tests);
    if (ref $t->{testcmd} eq 'CODE') {
	print "\n";
	$t->{testcmd}->();
	next;
    }

    my @initcmd = @{$t->{initcmd} || []};
    my @runcmd = @{$t->{testcmd}};
    my $test = "@runcmd";
    # do not care about path of tools
    $test =~ s, cd $trexpath && \./, ,;
    $test =~ s,^$netbench,netbench.pl,;
    # trex test contains slashes, use big hammer, keep space, escape underscore
    $test = uri_escape($test, "^A-Za-z0-9\-\.\@: ");
    # keep readability, escape space with underscore
    $test =~ s/ /_/g;
    print " $test\n";
    if ($pseudo && $runcmd[0] eq $netbench) {
	splice(@runcmd, 1, 0, "-C$pseudo");
    }

    # reap zombies, might happen if there were some btrace errors
    1 while waitpid(-1, WNOHANG) > 0;

    my $sampletime;
    if ($btrace) {
	# run the test for 80 seconds to measure btrace during 1 minute
	if (grep { /^-t10$/ } @runcmd) {
	    s/^-t10$/-t80/ foreach @runcmd;
	    s/^-t10$/-t80/ foreach @initcmd;
	    $sampletime = 60;
	} elsif (grep { /^make$/ } @runcmd) {
	    # kernel build usually takes longer than 5 minutes
	    $sampletime = 300;
	} elsif ($test =~ /_-d_10$/) {
	    # trex uses -d for runtime and needs space before option string
	    my $isd;
	    foreach (@runcmd) {
		if (/^-d$/) {
		    $isd = 1;
		    next;
		}
		if ($isd) {
		    s/^10$/80/;
		    $isd = 0;
		}
	    }
	    $sampletime = 60;
	} else {
	    next;
	}
    } elsif ($stress) {
	if (grep { /^-t10$/ } @runcmd) {
	    s/^-t10$/-t60/ foreach @runcmd;
	}
    }

    my $begin = Time::HiRes::time();
    my $date = strftime("%FT%TZ", gmtime($begin));
    print "\nSTART\t$test\t$date\n\n" if $opts{v};

    # write test output into log file
    my $logfile = "$test.log";
    open(my $log, '>', $logfile)
	or bad $test, 'NOLOG', "Open log '$logfile' for writing failed: $!";
    $log->autoflush();

    # I have seen startup failures, this may help
    sleep 1;

    print $log "START\t$test\t$date\n\n";
    $log->sync();

    eval { $t->{startup}($log) if $t->{startup}; };
    if ($@) {
	bad $test, 'NOEXIST', "Could not startup", $log;
    }

    statistics($test, "before");

    my $initpid;
    if (@initcmd) {
	defined($initpid = fork())
	    or bad $test, 'NORUN', "Fork init command failed: $!", $log;
	if ($initpid == 0) {
	    # child process
	    open(STDIN, '<', "/dev/null")
		or warn "Redirect stdin to /dev/null failed: $!";
	    open(STDOUT, '>&', $log)
		or warn "Redirect stderr to log failed: $!";
	    open(STDERR, '>&', $log)
		or warn "Redirect stderr to log failed: $!";
	    setsid()
		or warn "Setsid $$ failed: $!";
	    print $log "@initcmd\n";
	    print "@initcmd\n" if $opts{v};
	    exec(@initcmd);
	    warn "Exec '@initcmd' failed: $!";
	    _exit(126);
	}
    }

    my (@pids, @outs);
    my $multiple = $t->{multiple} || 1;
    for (my $i = $multiple - 1; $i >= 0; $i--) {
	defined(my $pid = open(my $out, '-|'))
	    or bad $test, 'NORUN', "Open pipe from '@runcmd' failed: $!", $log;
	if ($pid == 0) {
	    # child process
	    close($out);
	    open(STDIN, '<', "/dev/null")
		or warn "Redirect stdin to /dev/null failed: $!";
	    open(STDERR, '>&', \*STDOUT)
		or warn "Redirect stderr to stdout failed: $!";
	    setsid()
		or warn "Setsid $$ failed: $!";
	    if ($multiple > 1) {
		foreach (@runcmd) {
		    s/{multiple}/$i/;
		    s/{multileft}/$linux_left_ssh[$i]/
		}
	    }
	    print $log "@runcmd\n";
	    print "@runcmd\n" if $opts{v};
	    exec(@runcmd);
	    warn "Exec '@runcmd' failed: $!";
	    _exit(126);
	}
	push @pids, $pid;
	push @outs, $out;
    }

    my $btpid;
    if ($btrace) {
	my @btcmd = ('btrace', "/usr/share/btrace/$btrace.bt");
	my $btfile = "$test-$btrace.btrace";
	open(my $bt, '>', $btfile)
	    or bad $test, 'NOLOG',
	    "Open btrace '$btfile' for writing failed: $!";
	$SIG{USR1} = 'IGNORE';
	defined($btpid = fork())
	    or bad $test, 'XPASS', "Fork btrace failed: $!", $log;
	if ($btpid == 0) {
	    # child process

	    # allow test to spin up
	    sleep 10;

	    defined(my $btracepid = fork())
		or warn "Fork btrace command failed: $!";
	    if ($btracepid == 0) {
		# child process
		open(STDOUT, '>&', $bt)
		    or warn "Redirect stdout to btrace failed: $!";
		exec(@btcmd);
		warn "Exec '@btcmd' failed: $!";
		_exit(126);
	    }
	    my $tracetime = Time::HiRes::time();
	    print $log "Btrace '@btcmd' started for $sampletime seconds\n";
	    print "Btrace '@btcmd' started for $sampletime seconds\n"
		if $opts{v};

	    # gather samples during 1 minute or 5 minutes
	    $SIG{USR1} = sub { print "Btrace aborted\n" if $opts{v} };
	    sleep $sampletime;
	    $SIG{USR1} = 'IGNORE';
	    kill 'INT', $btracepid
		or warn "Interrupt btrace failed: $!";

	    $tracetime = sprintf("%d", Time::HiRes::time() - $tracetime);
	    print $log "Btrace '@btcmd' stopped after $tracetime seconds\n";
	    print "Btrace '@btcmd' stopped after $tracetime seconds\n"
		if $opts{v};
	    undef $!;
	    waitpid($btracepid, 0) == $btracepid && $? == 0
		and _exit(0);
	    warn $! ?
		"Wait for btrace command failed: $!" :
		"Btrace command '@btcmd' failed: $?";
	    _exit(126);
	}
	close($bt);
    }

    eval {
	local $SIG{ALRM} = sub { die "Test running too long, aborted.\n" };
	alarm($timeout);
	$t->{initialize}($log)
	    or bad $test, 'FAIL', "Could not initialize test", $log
	    if $t->{initialize};
	if (@outs > 1) {
	    $_->blocking(0) foreach @outs;
	}
	my @reading = @outs;
	my @blocking;
	while (@reading || @blocking) {
	    unless (@reading) {
		@reading = splice @blocking;
		sleep(1);
	    }
	    my $out = shift @reading;
	    local $_ = $out->getline();
	    unless (defined) {
		push @blocking, $out if $!{EAGAIN};
		next;
	    }
	    push @reading, $out;
	    print $log $_;
	    if ($t->{parser}) {
		local $_ = $_;
		$t->{parser}($_, $log)
		    or bad $test, 'FAIL', "Could not parse value", $log;
	    }
	    s/[^\s[:print:]]/_/g;
	    print if $opts{v};
	}
	$t->{finalize}($log)
	    or bad $test, 'FAIL', "Could not finalize test", $log
	    if $t->{finalize};
	alarm(0);
    };
    kill '-KILL', @pids;
    if ($@) {
	chomp($@);
	bad $test, 'NOTERM', $@, $log;
    }

    if ($btpid) {
	kill 'USR1', $btpid
	    or bad $test, 'XPASS', "Kill btrace failed: $!", $log;
	print "Btrace killed\n" if $opts{v};
	waitpid($btpid, 0) == $btpid
	    or bad $test, 'XPASS', "Wait for btrace failed: $!", $log;
	$? == 0
	    or bad $test, 'XFAIL', "Btrace failed: $?", $log;
    }

    foreach my $out (@outs) {
	close($out)
	    or bad $test, 'NOEXIT', $! ?
	    "Close pipe from '@runcmd' failed: $!" :
	    "Command '@runcmd' failed: $?", $log;
    }
    if (@initcmd) {
	waitpid($initpid, 0) == $initpid
	    or bad $test, 'NOEXIT', "Wait for init command failed: $!";
	$? == 0
	    or bad $test, 'NOEXIT', "Init command '@initcmd' failed: $?";
    }

    eval { $t->{shutdown}($log) if $t->{shutdown}; };
    if ($@) {
	bad $test, 'NOCLEAN', "Could not shutdown", $log;
    }

    my $end = Time::HiRes::time();
    good $test, $end - $begin, $log;

    close($log)
	or die "Close log '$logfile' after writing failed: $!";
}

chdir($netlinkdir)
    or die "Change directory to '$netlinkdir' failed: $!";

my @testmodes = sort keys %testmode;
print "\ntests finished: @testmodes\n\n";

# create a tgz file with all log files
my @paxcmd = ('pax', '-x', 'cpio', '-wzf', "$netlinkdir/test.log.tgz");
push @paxcmd, '-v' if $opts{v};
push @paxcmd, ("-s,^$logdir/,,", "-s,^$logdir,,", $logdir);
printcmd(@paxcmd)
    and die "Command '@paxcmd' failed: $?";

close($tr)
    or die "Close 'test.result' after writing failed: $!";

if ($stress) {
    chdir($startdir)
	or die "Change directory to '$startdir' failed: $!";
    exec $! @startcmd;
    die "Exec '@startcmd' failed: $!";
}

exit;

# parse shell script that is setting environment for some tests
# FOO=bar
# FOO="bar"
# export FOO=bar
# export FOO BAR
sub environment {
    my $file = shift;

    open(my $fh, '<', $file)
	or die "Open '$file' for reading failed: $!";
    while (<$fh>) {
	chomp;
	s/#.*$//;
	s/\s+$//;
	s/^export\s+(?=\w+=)//;
	s/^export\s+\w+.*//;
	next if /^$/;
	if (/^(\w+)=(\S+)$/ or /^(\w+)="([^"]*)"/ or /^(\w+)='([^']*)'/) {
	    $ENV{$1}=$2;
	} else {
	    die "Unknown environment line in '$file': $_";
	}
    }
}

sub get_bitrate {
    my %rate;
    foreach my $if ($obsd_l_if, $obsd_r_if) {
	my @cmd = ('ifconfig', $if);
	open(my $fh, '-|', @cmd)
	    or die "Open pipe from command '@cmd' failed: $!";
	while (<$fh>) {
	    if (/^\s+media:.*\D(\d+)base/) {
		$rate{$if} = $1 * 1_000_000;
	    } elsif (/^\s+media:.*\D(\d+)Gbase/) {
		$rate{$if} = $1 * 1_000_000_000;
	    }
	}
	close($fh) or die $! ?
	    "Close pipe from command '@cmd' failed: $!" :
	    "Command '@cmd' failed: $?";
	# virtual interfaces have no speed, direct does not use OpenBSD links
	warn "Interface '$if' has no link speed"
	    unless $rate{$if} || $if =~ /^(vio|vmx)\d/ || $modify eq 'direct';
    }
    my ($l_rate, $r_rate) = @rate{$obsd_l_if, $obsd_r_if};
    warn "Link speed differs: '$obsd_l_if' $l_rate, '$obsd_r_if' $r_rate"
	if $l_rate && $r_rate && $l_rate != $r_rate;
    # without known link speed do not limit, udpbench -B0 is unlimited
    return min(grep { $_ } $l_rate, $r_rate) || 0;
}

sub ping_check {
    my (%addr, %ping);
    $addr{IPv4}{left} = $lnx_l_addr;
    $addr{IPv4}{right} = $lnx_r_addr;
    $addr{IPv6}{left} = $lnx_l_addr6;
    $addr{IPv6}{right} = $lnx_r_addr6;
    $ping{IPv4}{left} = printcmd('ping', '-n', '-c1', '-w5', $lnx_l_addr);
    $ping{IPv4}{right} = printcmd('ping', '-n', '-c1', '-w5', $lnx_r_addr);
    $ping{IPv6}{left} = printcmd('ping6', '-n', '-c1', '-w5', $lnx_l_addr6);
    $ping{IPv6}{right} = printcmd('ping6', '-n', '-c1', '-w5', $lnx_r_addr6);
    if ($pseudo eq 'none' && $multi) {
	for (my $i = 0; $i < @linux_if; $i++) {
	    $addr{IPv4}{"left$i"} = "$lnx_li_addr$i";
	    $addr{IPv4}{"right$i"} = "$lnx_ri_addr$i";
	    $addr{IPv6}{"left$i"} = "$lnx_li_addr6$i";
	    $addr{IPv6}{"right$i"} = "$lnx_ri_addr6$i";
	    $ping{IPv4}{"left$i"} = printcmd('ping', '-n', '-c1', '-w5',
		"$lnx_li_addr$i");
	    $ping{IPv4}{"right$i"} = printcmd('ping', '-n', '-c1', '-w5',
		"$lnx_ri_addr$i");
	    $ping{IPv6}{"left$i"} = printcmd('ping6', '-n', '-c1', '-w5',
		"$lnx_li_addr6$i");
	    $ping{IPv6}{"right$i"} = printcmd('ping6', '-n', '-c1', '-w5',
		"$lnx_ri_addr6$i");
	}
    }
    print "\n";
    foreach my $family (sort keys %ping) {
	foreach my $side (sort keys %{$ping{$family}}) {
	    print "ping link check $family $side:\t",
		$ping{$family}{$side} ? "FAIL" : "PASS", "\t",
		$addr{$family}{$side}, "\n";
	}
    }
}

sub statistics {
    my ($test, $when) = @_;
    foreach my $s (@stats) {
	my @statcmd = @{$s->{statcmd}};
	my $name = "$test.stats-". join("_", @statcmd). "-$when.txt";
	open(my $fh, '>', $name)
	    or die "Open '$name' for writing failed: $!";
	defined(my $pid = fork())
	    or die "Fork stat command failed: $!";
	unless ($pid) {
	    # child process
	    open(STDOUT, ">&", $fh)
		or die "Redirect stdout to '$name' failed: $!";
	    open(STDERR, ">&", $fh)
		or die "Redirect stderr to '$name' failed: $!";
	    exec(@statcmd);
	    warn "Exec '@statcmd' failed: $!";
	    _exit(126);
	}
	waitpid($pid, 0) == $pid
	    or die "Wait for stat command failed: $!";
	$? == 0
	    or die "Stat command '@statcmd' failed: $?";
    }
}

sub netstat_binv_parser {
    my ($l, $log) = @_;
    if ($l =~ m{([a-z]+\d+\*?)\s+(\d+)\s+<Link>[0-9a-f:\s]+\s+(\d+)\s+(\d+)}) {
	my $ifn = $1;
	my $mtu = $2;
	my $Ibytes = $3;
	my $Obytes = $4;
	print "$ifn ($mtu) >$Ibytes <$Obytes\n";
    }
    #} elsif ($l =~ m{(\d+) mbufs allocated to data}) {
}

sub netstat_inv_parser {
    my ($l, $log) = @_;
    my $mac = m{(?:(?:[0-9a-f]{2}:){5}[0-9a-f]{2})};
    if ($l =~ m{([a-z]+\d+\*?)\s+(\d+)\s+<Link>\s+(?:(?:[0-9a-f]{2}:){5}[0-9a-f]{2})?\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)}) {
	my $ifn = $1;
	my $mtu = $2;
	my $Ipkts = $3;
	my $Ifail = $4;
	my $Opkts = $5;
	my $Ofail = $6;
	my $colls = $7;
	print "$ifn ($mtu)\t>$Ipkts -$Ifail <$Opkts -$Ofail c$colls\n";
    }
}

sub vmstat_iz_parser {
    my ($l, $log) = @_;
    if ($l =~ m{irq\d+/(\w+)\s+(\d+)\s+(\d+)}) {
	my $dev = $1;
	my $total = $2;
	my $rate = $3;

	print "$dev has $total at $rate\n";
    }
}

sub vmstat_m_tail_1_parser {
    my ($l, $log) = @_;
    if ($l =~ m{In use (\d+)K, total allocated (\d+)K; utilization ([0-9.]+)%}) {
	my $used = $1;
	my $allocated = $2;
	my $utilization = $3;

	print "Memory: $used/$allocated = $utilization\n";
    }
}

sub printcmd {
    my @cmd = @_;
    print "@cmd\n";
    system(@cmd);
}

sub tcpbench_service {
    defined(my $pid = open(my $fh, '|-'))
	or die "Open pipe for writing tcpbench service failed: $!";
    if ($pid == 0) {
	my @sshcmd = ('ssh', $lnx_r_ssh, 'cat', '-', '>',
	    '/etc/systemd/system/tcpbench.service');
	print "@sshcmd\n";
	exec(@sshcmd);
	warn "Exec '@sshcmd' failed: $!";
	_exit(126);
    }

    print $fh <<'EOF';
[Unit]
Description=OpenBSD tcpbench server
After=network.target auditd.service

[Service]
ExecStart=/usr/bin/tcpbench -s
ExecReload=/bin/kill -HUP $MAINPID
KillMode=process
Restart=on-failure
RestartPreventExitStatus=255
Type=simple

[Install]
WantedBy=multi-user.target
Alias=tcpbench.service
EOF

    close($fh) or die $! ?
	"Close pipe after writing tcpbench service failed: $!" :
	"Command failed: $?";
}

sub tcpbench_init {
    defined(my $pid = open(my $fh, '|-'))
	or die "Open pipe for writing tcpbench init failed: $!";
    if ($pid == 0) {
	my @sshcmd = ('ssh', $lnx_r_ssh, 'cat', '-', '>',
	    '/etc/init.d/tcpbench');
	print "@sshcmd\n";
	exec(@sshcmd);
	warn "Exec '@sshcmd' failed: $!";
	_exit(126);
    }

    print $fh <<'EOF';
#!/sbin/openrc-run

supervisor=supervise-daemon

command="/usr/local/bin/tcpbench"
command_args="-s $command_args"
description="A tool for performing tcp throughput measurements"

depend() {
	need net
	after firewall
}
EOF

    close($fh) or die $! ?
	"Close pipe after writing tcpbench init failed: $!" :
	"Command failed: $?";
    my @sshcmd = ('ssh', $lnx_r_ssh, 'chmod', '0555', '/etc/init.d/tcpbench');
    printcmd("@sshcmd")
	and die "Command '@sshcmd' failed: $?";
}

sub tcpbench_rc {
    open(my $fh, '>', "/etc/rc.d/tcpbench")
	or die "Open '/etc/rc.d/tcpbench' for writing failed: $!";

    print $fh <<'EOF';
#!/bin/ksh

daemon="/usr/bin/tcpbench"
daemon_flags="-s"
daemon_user=user

. /etc/rc.d/rc.subr

rc_reload=NO
rc_bg=YES

rc_cmd $1
EOF

    close($fh)
	or die "Close '/etc/rc.d/tcpbench' after writing failed: $!";
    chmod 0555, "/etc/rc.d/tcpbench"
	or die "Chmod 0555 '/etc/rc.d/tcpbench' files: $!";
}

sub tcpbench_server_startup {
    # requires echo 1 > /proc/sys/net/ipv6/bindv6only
    my @sshcmd = ('ssh', '-f', $lnx_r_ssh, 'service', 'tcpbench', 'start');
    printcmd(@sshcmd)
	and warn "Start linux tcpbench server with '@sshcmd' failed: $?";

    # rc.subr terminates the rc_bg=YES start wrapper with SIGALRM,
    # an ignored signal would be inherited and rcctl hangs
    local $SIG{ALRM} = 'DEFAULT';
    my @cmd = ('rcctl', '-f', 'start', 'tcpbench');
    printcmd(@cmd)
	and die "Start local tcpbench server with '@cmd' failed: $?";
}

sub tcpbench_server_shutdown {
    my @sshcmd = ('ssh', '-f', $lnx_r_ssh, 'service', 'tcpbench', 'stop');
    printcmd(@sshcmd)
	and die "Stop linux tcpbench server with '@sshcmd' failed: $?";

    my @cmd = ('rcctl', '-f', 'stop', 'tcpbench');
    printcmd(@cmd)
	and die "Stop local tcpbench server with '@cmd' failed: $?";
}

sub iperf3_server_startup {
    foreach my $lnx_ssh ($lnx_l_ssh, $lnx_r_ssh) {
	my @sshcmd = ('ssh', '-f', $lnx_ssh, 'service', 'iperf3', 'start');
	printcmd(@sshcmd)
	    and warn "Start linux iperf3 server with '@sshcmd' failed: $?";
    }
}

sub iperf3_server_shutdown {
    foreach my $lnx_ssh ($lnx_l_ssh, $lnx_r_ssh) {
	my @sshcmd = ('ssh', '-f', $lnx_ssh, 'service', 'iperf3', 'stop');
	printcmd(@sshcmd)
	    and warn "Stop linux iperf3 server with '@sshcmd' failed: $?";
    }
}

sub relayd_conf {
    open(my $fh, '>', "/etc/relayd.conf")
	or die "Open '/etc/relayd.conf' for writing failed: $!";

    print $fh <<'EOF';
protocol "tcp" {
	tcp socket buffer 1000000
	tcp splice
}
relay "tcp" {
	listen on 127.0.0.1 port 1234
	protocol "tcp"

	forward to destination
}
EOF

    close($fh)
	or die "Close '/etc/relayd.conf' after writing failed: $!";
}

sub relayd_startup {
    my @cmd = qw(rcctl -f restart relayd);
    printcmd(@cmd)
	and die "Start relayd with '@cmd' failed: $?";

    @cmd = qw(pfctl -aregress -f-);
    print "@cmd\n";
    open(my $fh, '|-', @cmd)
	or die "Open pipe to command '@cmd' failed: $?";

    print $fh <<'EOF';
pass in proto tcp from 16.0.0.0/16 to 48.0.0.0/16 divert-to 127.0.0.1 port 1234
EOF

    close($fh) or die $! ?
	"Close pipe to command '@cmd' failed: $?" :
	"Divert pf anchor from trex to relayd with '@cmd' failed: $?";
}

sub relayd_shutdown {
    my @cmd = qw(rcctl -f stop relayd);
    printcmd(@cmd)
	and die "Stop relayd with '@cmd' failed: $?";

    @cmd = qw(pfctl -aregress -Fr);
    printcmd(@cmd)
	and die "Flush pf anchor with '@cmd' failed: $?";
}

sub igmpproxy_conf {
    my ($upif, $downif, $srcigmp, $dstigmp, $groupnet, $badigmp) = @_;
    my ($upaddr, $downaddr);
    ($upif, $upaddr) = @$upif if ref $upif;
    ($downif, $downaddr) = @$downif if ref $downif;

    open(my $fh, '>', "/etc/igmpproxy.conf")
	or die "Open '/etc/igmpproxy.conf' for writing failed: $!";

    my $srcnet = join("\n\t", map { "altnet $_" } @$srcigmp);
    my $dstnet = join("\n\t", map { "altnet $_" } @$dstigmp);
    my $disable = join("\n", map { "phyint $_ disabled" } @$badigmp);
    print $fh <<"EOF";
chroot /var/empty
user _igmpproxy
phyint $upif upstream  ratelimit 0  threshold 1
	$srcnet
	whitelist $groupnet
phyint $downif downstream  ratelimit 0  threshold 1
	$dstnet
	whitelist $groupnet
$disable
EOF

    close($fh)
	or die "Close '/etc/igmpproxy.conf' after writing failed: $!";
}

sub igmpproxy_startup {
    my @cmd = qw(rcctl -f restart igmpproxy);
    printcmd(@cmd)
	and die "Start igmpproxy with '@cmd' failed: $?";
}

sub igmpproxy_shutdown {
    my @cmd = qw(rcctl -f stop igmpproxy);
    printcmd(@cmd)
	and die "Stop igmpproxy with '@cmd' failed: $?";
}

sub mrouted_conf {
    my ($upif, $downif, $srcigmp, $dstigmp, $groupnet, $badigmp) = @_;
    my ($upaddr, $downaddr);
    ($upif, $upaddr) = @$upif if ref $upif;
    ($downif, $downaddr) = @$downif if ref $downif;

    open(my $fh, '>', "/etc/mrouted.conf")
	or die "Open '/etc/mrouted.conf' for writing failed: $!";

    my $srcnet = join("\n\t", map { "altnet $_" } @$srcigmp);
    my $dstnet = join("\n\t", map { "altnet $_" } @$dstigmp);
    my $disable = join("\n", map { "phyint $_ disable" } @$badigmp);
    print $fh <<"EOF";
phyint $upif
	$srcnet
phyint $downif
	$dstnet
$disable
EOF

    close($fh)
	or die "Close '/etc/mrouted.conf' after writing failed: $!";
}

sub mrouted_startup {
    my @cmd = qw(rcctl -f restart mrouted);
    printcmd(@cmd)
	and die "Start mrouted with '@cmd' failed: $?";
}

sub mrouted_shutdown {
    my @cmd = qw(rcctl -f stop mrouted);
    printcmd(@cmd)
	and die "Stop mrouted with '@cmd' failed: $?";
}

sub smcrouted_conf {
    my ($upif, $downif, $srcigmp, $dstigmp, $groupnet, $badigmp) = @_;
    my ($upaddr, $downaddr);
    ($upif, $upaddr) = @$upif if ref $upif;
    ($downif, $downaddr) = @$downif if ref $downif;

    open(my $fh, '>', "/etc/smcroute.conf")
	or die "Open '/etc/smcroute.conf' for writing failed: $!";

    my $mroute = join("\n", map {
	"mroute from $upif source $_ group $groupnet to $downif" } @$srcigmp);
    my $disable = join("\n", map { "phyint $_ disable" } @$badigmp);
    print $fh <<"EOF";
phyint $upif enable
phyint $downif enable

mgroup from $upif source $upaddr group $groupnet

$mroute

$disable
EOF

    close($fh)
	or die "Close '/etc/mrouted.conf' after writing failed: $!";
}

sub smcrouted_startup {
    unlink("/var/run/smcroute.sock");
    my @cmd = qw(rcctl -f restart smcrouted);
    printcmd(@cmd)
	and die "Start smcrouted with '@cmd' failed: $?";
    # daemon opens its IPC socket after registering multicast routing
    for (my $i = 0; $i < 30; $i++) {
	return 1 if -S "/var/run/smcroute.sock";
	sleep(1);
    }
    warn "smcrouted did not create IPC socket within 30 seconds";
    return 0;
}

sub smcrouted_shutdown {
    my @cmd = qw(rcctl -f stop smcrouted);
    printcmd(@cmd)
	and die "Stop smcrouted with '@cmd' failed: $?";
}

sub all4routed_conf {
    my @args = (
	[$obsd_l_ipdev, $obsd_l_addr], [$obsd_r_ipdev, $obsd_r_addr],
	\@igmp_l_net, \@igmp_r_net, $mcast_r_net,
	[$management_if,
	$trex ? ($trex_obsd_l_addr, $trex_obsd_r_addr) : ()]
    );
    smcrouted_conf(@args);
    igmpproxy_conf(@args);
    mrouted_conf(@args);
}
