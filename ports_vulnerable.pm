#!/usr/local/bin/perl -w
#
# $Id: ports_vulnerable.pm,v 1.3 2012-03-31 20:38:04 dan Exp $
#
# Copyright (c) 2001-2026 Dan Langille
#

package FreshPorts::PortsVulnerable;

use strict;
use FreshPorts::utilities;

sub new {
	my $this     = {};
	my $class    = shift;

	$this->{dbh} = shift;

	bless $this;

	$this->_initialize();

	return $this
}

sub _initialize {
}

#
# Recount the vulnerabilities of one port, and store them in ports_vulnerable:
# current is the number which affect the version the port is at now, past is
# the number which affected only older versions.
#
# If the counts change, the cached pages for the port are cleared.
#
sub AdjustVulnerabilityCountForPort($) {
	my $this    = shift;
	my $port_id = shift;

	my $dbh = $this->{dbh}; # just a short cut...
	my $sth;
	my $sql;
	my $row;

	my $count = undef;

	my $before = $this->_Counts($port_id);

	$sql = "select PortsVulnerabilityCountAdjust($port_id) as count";

	print "\$sql='$sql'\n";

	$sth = $dbh->prepare($sql);
	if (!$sth->execute) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql", 1);
	}

	$row = $sth->fetchrow_hashref();

	$sth->finish();

	# return the number of vulnerabilities found
	if ($row) {
		$count = $row->{count};
	}

	$this->_CountVersionWithoutCommit($port_id);

	if ($this->_Counts($port_id) ne $before) {
		$this->_ClearCacheForPort($port_id);
	}

	return $count;
}

#
# The stored counts for a port, as text, so two of them can be compared.
#
sub _Counts($) {
	my $this    = shift;
	my $port_id = shift;

	my ($current, $past) = $this->{dbh}->selectrow_array('
SELECT current, past
  FROM ports_vulnerable
 WHERE port_id = ?', undef, $port_id);

	return defined($current) ? "current=$current past=$past" : 'none';
}

#
# PortsVulnerabilityCountAdjust() finds the current vulnerabilities through
# the commit which gave the port its current version.  There may be no such
# commit: a slave port takes its version from its master, and the commit was
# to the master.  The function then says the port has no current
# vulnerabilities, whatever version it is at.
#
# For such a port, compare the current version with the ranges in vuxml.
#
# See https://github.com/dlangille/freshports/issues/14
#
sub _CountVersionWithoutCommit($) {
	my $this    = shift;
	my $port_id = shift;

	my $dbh = $this->{dbh};

	# Loaded here, not at the top: vuxml_mark_commits.pm uses this module.
	require FreshPorts::vuxml_mark_commits;
	my $Marker = FreshPorts::vuxml_mark_commits->new(DBHandle => $dbh);

	my ($port) = $Marker->PortsWithoutCommitForVersion('P.id', $port_id);
	return if (!defined($port));

	my %Current = map { $_ => 1 } $Marker->VulnsForVersion($port->{package_name}, $port->{version}, $port->{revision}, $port->{portepoch});

	# nothing to correct: the function has already stored current = 0
	return if (!%Current);

	# past is every vuln marked on a commit to this port, less the current ones
	my $Marked = $dbh->selectcol_arrayref('
SELECT DISTINCT vuxml_id
  FROM commit_log_ports_vuxml
 WHERE port_id = ?', undef, $port_id);

	my $current = scalar(keys %Current);
	my $past    = scalar(grep { !$Current{$_} } @{$Marked});

	print "port_id $port_id has no commit for its current version: current=$current past=$past\n";

	my $sql = '
INSERT INTO ports_vulnerable (port_id, current, past)
VALUES (?, ?, ?)
ON CONFLICT (port_id) DO UPDATE
   SET current = EXCLUDED.current,
       past    = EXCLUDED.past';

	if (!$dbh->do($sql, undef, $port_id, $current, $past)) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql", 1);
	}
}

#
# Clear the cached pages for a port, under each of its categories.  This is
# what the trigger ports_vulnerable_delete_clear_cache does; there is no
# trigger for an insert into, or an update of, ports_vulnerable.
#
sub _ClearCacheForPort($) {
	my $this    = shift;
	my $port_id = shift;

	my $sql = '
INSERT INTO cache_clearing_ports (port_id, category, port)
SELECT PA.id, C.name, PA.name
  FROM ports_all        PA,
       ports_categories PC,
       categories       C
 WHERE PA.id = ?
   AND PA.id = PC.port_id
   AND C.id  = PC.category_id
ON CONFLICT ON CONSTRAINT cache_clearing_ports_category_port_idx DO NOTHING';

	my $rows = $this->{dbh}->do($sql, undef, $port_id);
	if (!$rows) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql", 1);
	}

	$this->{dbh}->do('NOTIFY port_updated') if ($rows > 0);
}

#
# The ports whose counts depend on this vuln: those with a commit marked for
# it, and those with a package name it lists.  Call this before the vuln is
# deleted or replaced, and recount them after.  Otherwise a port which the
# vuln no longer affects keeps its old count.
#
sub PortsForVuln($) {
	my $this = shift;
	my $VID  = shift;

	return @{ $this->{dbh}->selectcol_arrayref('
SELECT CLPV.port_id
  FROM commit_log_ports_vuxml CLPV
  JOIN vuxml V ON V.id = CLPV.vuxml_id
 WHERE V.vid = ?
UNION
SELECT PV.port_id
  FROM vuxml V
  JOIN vuxml_affected   VA ON VA.vuxml_id          = V.id
  JOIN vuxml_names      VN ON VN.vuxml_affected_id = VA.id
  JOIN ports            P  ON P.package_name       = VN.name
  JOIN ports_vulnerable PV ON PV.port_id           = P.id
 WHERE V.vid = ?', undef, $VID, $VID) };
}

sub PortsVulnerabilityCountAdjust($) {
	my $this = shift;
	#
	# given the ports touched by this commit
	# mark any commits that are vulnerable
	#


	my $CommitLogPortsRef = shift;
	my %CommitLogPorts    = %{$CommitLogPortsRef};

	my $port;
	my $error;
	my $ErrorFound = 0;

	#
	# mark each and every port we are told about, if vulnerable
	#
	print "# # # # Updating ports_vulnerable table # # # #\n\n";
	while (my ($portname, $commit_log_ports) = each %CommitLogPorts) {
		$port = $commit_log_ports->{port};
		print "port = $portname, port_id = '$port->{id}', category_id='$port->{category_id}'\n";

		$this->AdjustVulnerabilityCountForPort($port->{id});
	}

	print "# # # # done updating ports_vulnerable table # # # #\n\n";

	return $ErrorFound;
}

sub DESTROY {
	my $this = shift;

	undef $this->{dbh};
}

1;
