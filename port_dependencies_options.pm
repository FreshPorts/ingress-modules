#!/usr/local/bin/perl -w
#
# Copyright (c) 2026 Dan Langille
#
# The dependencies a port has only when one of its options is changed from
# the default.  They are kept in port_dependencies_options, and the website
# shows them under "This port is required by".
#
# https://github.com/FreshPorts/freshports/issues/15
#

package FreshPorts::PortDependenciesOptions;

use strict;
use FreshPorts::utilities;

#
# the one-letter codes, as used in port_dependencies
#
my %TypeCodes = (
	'BUILD'     => 'B',
	'TEST'      => 'T',
	'RUN'       => 'R',
	'LIB'       => 'L',
	'FETCH'     => 'F',
	'EXTRACT'   => 'E',
	'PATCH'     => 'P',
	'BUILD_RUN' => 'A',
);

sub new {
	my $this  = {};
	my $class = shift;

	$this->{dbh} = shift;

	bless $this;

	return $this;
}

#
# The one-letter code for a type of dependency, or undef.  e.g. R for RUN
#
# port_dependencies_arch.pm uses this, and Origins() too.
#
sub TypeCode {
	my $type = shift;

	return $TypeCodes{$type};
}

#
# The ports named in a list of dependencies, as a hash of origins.
#
# e.g. py311-setuptools>0:devel/py-setuptools@py311 /usr/local/bin/git:devel/git:configure
# gives devel/py-setuptools and devel/git
#
sub Origins {
	my $depends = shift;
	my %origins;

	foreach my $depend (split(' ', $depends)) {
		(undef, my $origin) = split(/:/, $depend);
		next if (!defined($origin));

		$origin =~ s/\@.*//;

		# sometimes it is a full path, such as /usr/ports/devel/git
		if ($origin =~ m|^(?:/.*/)?([^/]+/[^/]+)$|) {
			$origins{$1} = 1;
		}
	}

	return \%origins;
}

#
# Take the output of the jail script make-option-depends.sh, which describes
# its own format, and return two hash references:
#
# - what each option adds to the default dependencies.  The key is
#   'category/port type-code option on|off', the value is 1.
# - the options which make could not evaluate.  The key is the option.
#
# This takes no database handle so that it can be tested without one.
#
sub Parse {
	my $output = shift;

	my %defaults;
	my %found;
	my %wanted;
	my %failed;

	foreach my $line (split(/\n/, $output)) {
		my ($option, $change, $type, $depends) = split(/\t/, $line, 4);

		next if (!defined($change));

		if ($change eq 'failed') {
			$failed{$option} = 1;
			next;
		}

		next if (!defined($depends) || !defined($TypeCodes{$type}));

		my $code    = $TypeCodes{$type};
		my $origins = Origins($depends);

		if ($option eq '-') {
			# the script prints the defaults before any option
			$defaults{$code}{$_} = 1 foreach (keys %{$origins});
		} elsif ($change eq 'on' || $change eq 'off') {
			foreach my $origin (keys %{$origins}) {
				next if ($defaults{$code}{$origin});
				$found{"$option $change"}{$code}{$origin} = 1;
			}
		}
	}

	foreach my $optionchange (keys %found) {
		my $bytype = $found{$optionchange};

		foreach my $code (keys %{$bytype}) {
			foreach my $origin (keys %{$bytype->{$code}}) {
				# The ports tree adds BUILD_RUN_DEPENDS to both
				# BUILD_DEPENDS and RUN_DEPENDS.  Once is enough.
				next if (($code eq 'B' || $code eq 'R') && $bytype->{'A'}{$origin});

				$wanted{"$origin $code $optionchange"} = 1;
			}
		}
	}

	return (\%wanted, \%failed);
}

#
# Make the rows for a port match the output of make-option-depends.sh.
#
# Only what differs is written: every row added or deleted clears the cached
# pages of two ports, and most refreshes change nothing here.
#
# Returns the number of rows added and the number deleted.
#
sub Save {
	my $this    = shift;
	my $port_id = shift;
	my $output  = shift;

	my $dbh = $this->{dbh};
	my ($wanted, $failed) = Parse($output);

	my %existing;
	my ($added, $deleted) = (0, 0);

	#
	# What we have now, by the id of the port depended upon.
	#
	my $sql = "SELECT port_id_dependent_upon, dependency_type, option_name,
                          CASE WHEN when_enabled THEN 'on' ELSE 'off' END AS change
                     FROM port_dependencies_options
                    WHERE port_id = ?";
	my $sth = $dbh->prepare($sql);
	if (!$sth->execute($port_id)) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid? " . $dbh->errstr, 1);
	}
	while (my ($upon, $type, $option, $change) = $sth->fetchrow_array()) {
		$existing{"$upon $type $option $change"} = 1;
	}
	$sth->finish();

	#
	# What we should have.  GetPort() looks on the branch being processed.
	# A dependency which is not there is skipped, and not reported: ports
	# with optional dependencies on ports long gone are not unusual.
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
			print "PortDependenciesOptions: no such port: '$origin'\n";
			next;
		}

		$keep{"$ids{$origin} $rest"} = 1;
	}

	#
	# Delete before inserting: the key does not include on or off, and an
	# option whose default has changed goes from one to the other.
	#
	my $delete = $dbh->prepare('DELETE FROM port_dependencies_options
              WHERE port_id = ? AND port_id_dependent_upon = ? AND dependency_type = ? AND option_name = ?');
	foreach my $key (sort keys %existing) {
		next if ($keep{$key});

		my ($upon, $type, $option, $change) = split(/ /, $key);

		# make could not say, so leave what we knew
		next if ($failed->{$option});

		if (!$delete->execute($port_id, $upon, $type, $option)) {
			FreshPorts::Utilities::ReportError('warning', "Could not delete from port_dependencies_options: " . $dbh->errstr, 1);
		}
		$deleted++;
	}

	my $insert = $dbh->prepare('INSERT INTO port_dependencies_options
              (port_id, port_id_dependent_upon, dependency_type, option_name, when_enabled) VALUES (?, ?, ?, ?, ?)');
	foreach my $key (sort keys %keep) {
		next if ($existing{$key});

		my ($upon, $type, $option, $change) = split(/ /, $key);

		if (!$insert->execute($port_id, $upon, $type, $option, $change eq 'on' ? 't' : 'f')) {
			FreshPorts::Utilities::ReportError('warning', "Could not insert into port_dependencies_options: " . $dbh->errstr, 1);
		}
		$added++;
	}

	print "PortDependenciesOptions: $added added, $deleted deleted for port id $port_id\n";

	return ($added, $deleted);
}

sub DESTROY {
	my $this = shift;

	undef $this->{dbh};
}

1;
