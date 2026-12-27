#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#
# The default dependencies of a port which differ from amd64 on another
# architecture.  They are kept in port_dependencies_arch, and the website
# marks them in the lists of dependencies.
#
# https://github.com/FreshPorts/freshports/issues/752
#

package FreshPorts::PortDependenciesArch;

use strict;
use FreshPorts::port_dependencies_options;
use FreshPorts::utilities;

sub new {
	my $this  = {};
	my $class = shift;

	$this->{dbh} = shift;

	bless $this;

	return $this;
}

#
# Take the output of the jail script make-arch-depends.sh, which describes
# its own format, and return two hash references:
#
# - what differs from amd64.  The key is 'category/port type-code arch yes|no',
#   the value is 1.  yes: only that arch has it.  no: only amd64 has it.
# - the arches which make could evaluate, not including amd64.  The key is
#   the arch.
#
# A port which can be built on amd64, but not on an arch (ONLY_FOR_ARCHS, say),
# has no differences there: what it would depend upon says nothing useful.
#
# BUILD_RUN_DEPENDS is also in BUILD_DEPENDS and RUN_DEPENDS, and all three
# are kept, because port_dependencies has all three.  A row here can then be
# matched with a row there.
#
# This takes no database handle so that it can be tested without one.
#
sub Parse {
	my $output = shift;

	my %depends;
	my %evaluated;
	my %ignored;
	my %wanted;

	foreach my $line (split(/\n/, $output)) {
		my ($arch, $type, $depends) = split(/\t/, $line, 3);

		next if (!defined($type));

		if ($type eq 'ok') {
			$evaluated{$arch} = 1;
			next;
		}

		if ($type eq 'IGNORE') {
			$ignored{$arch} = 1;
			next;
		}

		my $code = FreshPorts::PortDependenciesOptions::TypeCode($type);
		next if (!defined($depends) || !defined($code));

		my $origins = FreshPorts::PortDependenciesOptions::Origins($depends);
		$depends{$arch}{"$_ $code"} = 1 foreach (keys %{$origins});
	}

	# without amd64, everything would look like a difference
	return ({}, {}) if (!delete($evaluated{'amd64'}));

	my $amd64 = $depends{'amd64'} // {};

	foreach my $arch (keys %evaluated) {
		next if ($ignored{$arch} && !$ignored{'amd64'});

		my $other = $depends{$arch} // {};

		foreach my $depend (keys %{$other}) {
			$wanted{"$depend $arch yes"} = 1 if (!$amd64->{$depend});
		}

		foreach my $depend (keys %{$amd64}) {
			$wanted{"$depend $arch no"} = 1 if (!$other->{$depend});
		}
	}

	return (\%wanted, \%evaluated);
}

#
# Make the rows for a port match the output of make-arch-depends.sh.
#
# Only what differs is written: every row added or deleted clears the cached
# pages of two ports, and most refreshes change nothing here.
#
# Rows for an arch which make could not evaluate, or which was not asked
# about, are left as they are.
#
# Returns the number of rows added and the number deleted.
#
sub Save {
	my $this    = shift;
	my $port_id = shift;
	my $output  = shift;

	my $dbh = $this->{dbh};
	my ($wanted, $evaluated) = Parse($output);

	my %existing;
	my ($added, $deleted) = (0, 0);

	#
	# What we have now, by the id of the port depended upon.
	#
	my $sql = "SELECT port_id_dependent_upon, dependency_type, arch,
                          CASE WHEN present THEN 'yes' ELSE 'no' END AS present
                     FROM port_dependencies_arch
                    WHERE port_id = ?";
	my $sth = $dbh->prepare($sql);
	if (!$sth->execute($port_id)) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid? " . $dbh->errstr, 1);
	}
	while (my ($upon, $type, $arch, $present) = $sth->fetchrow_array()) {
		$existing{"$upon $type $arch $present"} = 1;
	}
	$sth->finish();

	#
	# What we should have.  GetPort() looks on the branch being processed.
	# A dependency which is not there is skipped, as it is in
	# port_dependencies_options.pm.
	#
	my %keep;
	my %ids;
	my $getport = $dbh->prepare('SELECT GetPort(?::text)');
	foreach my $key (keys %{$wanted}) {
		my ($origin, $rest) = split(/ /, $key, 2);

		if (!exists($ids{$origin})) {
			if (!$getport->execute($origin)) {
				FreshPorts::Utilities::ReportError('warning', "Could not look up port $origin: " . $dbh->errstr, 1);
			}
			($ids{$origin}) = $getport->fetchrow_array();
			$getport->finish();
		}

		if (!defined($ids{$origin})) {
			print "PortDependenciesArch: no such port: '$origin'\n";
			next;
		}

		$keep{"$ids{$origin} $rest"} = 1;
	}

	#
	# Delete before inserting: the key does not include present, and a
	# dependency can go from one arch having it to only amd64 having it.
	#
	my $delete = $dbh->prepare('DELETE FROM port_dependencies_arch
              WHERE port_id = ? AND port_id_dependent_upon = ? AND dependency_type = ? AND arch = ?');
	foreach my $key (sort keys %existing) {
		next if ($keep{$key});

		my ($upon, $type, $arch, $present) = split(/ /, $key);

		# make could not say, so leave what we knew
		next if (!$evaluated->{$arch});

		if (!$delete->execute($port_id, $upon, $type, $arch)) {
			FreshPorts::Utilities::ReportError('warning', "Could not delete from port_dependencies_arch: " . $dbh->errstr, 1);
		}
		$deleted++;
	}

	my $insert = $dbh->prepare('INSERT INTO port_dependencies_arch
              (port_id, port_id_dependent_upon, dependency_type, arch, present) VALUES (?, ?, ?, ?, ?)');
	foreach my $key (sort keys %keep) {
		next if ($existing{$key});

		my ($upon, $type, $arch, $present) = split(/ /, $key);

		if (!$insert->execute($port_id, $upon, $type, $arch, $present eq 'yes' ? 't' : 'f')) {
			FreshPorts::Utilities::ReportError('warning', "Could not insert into port_dependencies_arch: " . $dbh->errstr, 1);
		}
		$added++;
	}

	print "PortDependenciesArch: $added added, $deleted deleted for port id $port_id\n";

	return ($added, $deleted);
}

sub DESTROY {
	my $this = shift;

	undef $this->{dbh};
}

1;
