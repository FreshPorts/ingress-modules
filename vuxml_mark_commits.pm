#!/usr/local/bin/perl -w
#
# $Id: vuxml_mark_commits.pm,v 1.7 2012-07-22 12:02:19 dan Exp $
#
# Copyright (c) 1999-2026 Dan Langille
#

package FreshPorts::vuxml_mark_commits;

use strict;
use DBI;
use FreshPorts::database;
use FreshPorts::constants;
use FreshPorts::email;
use FreshPorts::ports_vulnerable;
use FreshPorts::caching;
use POSIX qw(uname);
use Carp;

sub new {
	my $this		= {};
	my $class		= shift;
	
	my %args   = ref( $_[0] ) eq 'HASH' ? %{ shift() } : @_;
	
    if ( defined $args{DBHandle} ) {
        croak "new(): Argument is not a DB handle: DBHandle => $args{DBHandle}"
          unless ( $args{DBHandle}->isa("DBI::db") );
        $this->{dbh} = $args{DBHandle};
    }

    # are we processing just one vid?
    if ( defined $args{vid} ) {
        $this->{vid} = $args{vid};
        print "vuxml_mark_commits has been restricted to a single vid: '" . $this->{vid} . "\n";
    }

	bless $this;

	$this->_initialize();

	return $this
}

sub _initialize {
	my $this = shift;
}

#
# Return each distinct port version which has, or had, this package name.
#
# A port's package name can change: devel/py-foo was py38-foo, then
# py311-foo.  Both names are tried:
#
# - the name at the time of each commit.  Without this, a vuln filed under
#   an old name found no commits at all.  Since 2018-09-05,
#   commit_log_ports.pm sets port_name_revision to package name, '-',
#   port_version.  Older rows hold something else there (e.g. nginx-0, a
#   name and a PORTREVISION), so the = below does not match them.
#
# - the port's name today, for all of its commits.  A vuln which lists only
#   phpmyfaq-php85 also applies to the commits made when the same port was
#   called phpmyfaq.  On 2026-12-25, 2,419 marks on 187 vulns on the dvl
#   database depended on this.
#
# See https://github.com/FreshPorts/freshports/issues/87
#
sub CommitsForThisPackage($) {
    my $this        = shift;
    my $PackageName = shift;

    my $dbh = $this->{dbh};
    my $sth;
    my $sql;
    my $row;
    my @Commits;

    # The package name comes from vuln.xml; pass it as a parameter, so a
    # name with a ' in it cannot break or change the query.
    #
    # The LIKE adds nothing to the = after it, except that PostgreSQL can
    # use the index on port_name_revision for it.  _ and % are wildcards
    # in LIKE, and _ is common in package names, so they are escaped.
    my $NamePrefix = $PackageName;
    $NamePrefix =~ s/([\\_%])/\\$1/g;
    $NamePrefix .= '-%';

    $sql = "
SELECT CLP.port_id, CLP.port_version, CLP.port_revision, CLP.port_epoch, CLP.port_name_revision
  FROM commit_log_ports CLP
 WHERE CLP.port_name_revision LIKE ?
   AND CLP.port_name_revision = ?::text || '-' || CLP.port_version
   AND CLP.port_version <> ''
UNION
SELECT CLP.port_id, CLP.port_version, CLP.port_revision, CLP.port_epoch, CLP.port_name_revision
  FROM commit_log_ports CLP, ports P
 WHERE CLP.port_id       = P.id
   AND P.package_name    = ?
   AND CLP.port_version <> ''";

    print "sql is $sql with '$PackageName'\n";

    $sth = $dbh->prepare($sql);
    $sth->execute($NamePrefix, $PackageName, $PackageName) ||
           die "Could not execute SQL $sql ... maybe invalid?";

    while ($row = $sth->fetchrow_hashref()) {
        push @Commits, $row;
    }
    
    $sth->finish();

    return @Commits;
}

#
# Active ports whose current version has no commit of its own, such as a
# slave port which takes its version from its master.  There is no commit to
# mark for these.
#
# Pass the column to look them up by, and its value:
# ('P.package_name', 'nginx-lite') or ('P.id', 1234).
#
# The three = tests are those in PortsVulnerabilityCountAdjust(), so a port
# is listed here exactly when that function can find no commit for it.
#
# See https://github.com/dlangille/freshports/issues/14
#
sub PortsWithoutCommitForVersion($;$) {
	my $this   = shift;
	my $Column = shift;
	my $Value  = shift;

	croak "PortsWithoutCommitForVersion(): unknown column $Column"
	  unless ($Column eq 'P.id' || $Column eq 'P.package_name');

	my $rows = $this->{dbh}->selectall_arrayref("
SELECT P.id, P.package_name, P.version, P.revision, P.portepoch
  FROM ports P
  JOIN element E ON E.id = P.element_id
 WHERE $Column = ?
   AND E.status        = 'A'
   AND P.version      <> ''
   AND P.package_name <> ''
   AND NOT EXISTS (SELECT 1
                     FROM commit_log_ports CLP
                    WHERE CLP.port_id       = P.id
                      AND CLP.port_version  = P.version
                      AND CLP.port_revision = P.revision
                      AND CLP.port_epoch    = P.portepoch)", { Slice => {} }, $Value);

	return @{$rows};
}

#
# The ids of the vulns which affect this version of this package.
#
sub VulnsForVersion($;$;$;$) {
	my $this         = shift;
	my $Package      = shift;
	my $PortVersion  = shift;
	my $PortRevision = shift;
	my $PortEpoch    = shift;

	my $Version = $this->PackageVersion($PortVersion, $PortRevision, $PortEpoch);
	my $ranges  = $this->{dbh}->selectall_arrayref('select * from vuxml_ranges_package(?)', { Slice => {} }, $Package);

	# a vuln can have several ranges: stop at the first which matches
	my %Vulns;
	foreach my $range (@{$ranges}) {
		next if ($Vulns{$range->{id}});
		$Vulns{$range->{id}} = 1 if ($this->IsCommitAffected($Version, $range));
	}

	return keys %Vulns;
}

sub MarkOneCommit($) {
	my $this        = shift;
	my $VID         = shift;
	my $PortID      = shift;
	my $CommitLogID = shift;

	my $Commit;
	my $dbh = $this->{dbh};
	my $sth;
	my $sql;

	#
	# A repeat mark for the same commit, port and vuln is skipped instead
	# of failing the commit being processed.  The constraint is named so
	# that only that duplicate is skipped: a conflict on any other unique
	# constraint still fails loudly.  It needs
	# updates-2026-11-22-commit-log-ports-vuxml-unique.ddl (database-schema)
	# to have been run on the database; without it, every insert fails.
	#
	$sql = "INSERT INTO commit_log_ports_vuxml(commit_log_id, port_id, vuxml_id)
            values (?, ?, ?)
            ON CONFLICT ON CONSTRAINT commit_log_ports_vuxml_commit_port_vuxml_key DO NOTHING";

#	print "sql is $sql\n";

	$sth = $dbh->prepare($sql);
	$sth->execute($CommitLogID, $PortID, $VID) ||
		die "Could not execute SQL $sql ... maybe invalid?";
	$sth->finish();
}

#
# Old marks for a vuln need no clearing here.  process_vuxml.pl marks a
# vuln only after vuxml_parsing.pm has deleted it and inserted it again,
# and commit_log_ports_vuxml.vuxml_id references vuxml(id) with ON DELETE
# CASCADE, so the delete has already taken that vuln's old marks with it.
#
# This used to call ClearCommitsForOneVuln() before each insert.  It
# passed vuxml.id (an integer) to commit_log_ports_vuxml_purge(), which
# matches vuxml.vid (the UUID), so it never deleted anything.  Passing the
# vid would have been worse: it ran once per affected port version, so it
# would have deleted the marks this same run had just inserted.
#
sub MarkTheseCommits($) {
	my $this    = shift;
	my $Commits = shift;

	my $Commit;
	my $dbh = $this->{dbh};
	my $sth;
	my $sql;

	print "now marking those commits\n";

	my $OldValue = $|;

	# This forces a flush right away and after every write or print
	$| = 1;

#	print "but first, let's display them all\n";
	for $Commit ( @{$Commits} ) {
	
#		print "==================\n";
#		for my $value (keys %$Commit) {
#			print "$value=$Commit->{$value}\n";
#		}
#
#		print "that was VULN => $Commit->{vid}\n";

		#
		# A port version is listed once for each range of the vuln it
		# falls in, e.g. both <lt>2.0</lt> and <ge>1.5</ge><lt>1.9</lt>
		# for 1.6.  Mark it once.  ON CONFLICT below would skip the
		# second insert's rows anyway, but only after a wasted query.
		#
		# port_name_revision is part of the key: a port can have had the
		# same version under two package names, and a vuln can list both.
		#
		my $key = join("\0", map { defined($_) ? $_ : '' } @{$Commit}{qw(vid port_id port_version port_revision port_epoch port_name_revision)});
		next if $this->{marked}{$key}++;

		#
		# when marking multiple commits
		# we optimize by only pulling in distinct values of version, revision, epoch.
		# we don't pull in commit_log_ids.
		# this SQL will add all the commit_log_id values we need.
		#

		# Every value is a parameter.  port_version used to be pasted in
		# between quotes, so a version with a ' in it broke the query.
		# A NULL revision or epoch has to be matched with IS NULL, not = ?.
		my @params = ($Commit->{vid}, $Commit->{port_id}, $Commit->{port_version});
		my $revision_test = 'IS NULL';
		if (defined($Commit->{port_revision})) {
			$revision_test = '= ?';
			push @params, $Commit->{port_revision};
		}
		my $epoch_test = 'IS NULL';
		if (defined($Commit->{port_epoch})) {
			$epoch_test = '= ?';
			push @params, $Commit->{port_epoch};
		}
		# CommitsForThisPackage() returns one row per package name, so
		# mark only the commits with the name in this row.
		my $name_test = 'IS NULL';
		if (defined($Commit->{port_name_revision})) {
			$name_test = '= ?';
			push @params, $Commit->{port_name_revision};
		}

		# ON CONFLICT: see MarkOneCommit().  A repeat mark is skipped
		# rather than aborting the whole VuXML update.
        $sql = "
INSERT INTO commit_log_ports_vuxml(commit_log_id, port_id, vuxml_id)
SELECT commit_log_id,
       port_id,
       ?::integer as vuxml_id
  FROM commit_log_ports
 WHERE port_id       = ?
   AND port_version  = ?
   AND port_revision $revision_test
   AND port_epoch    $epoch_test
   AND port_name_revision $name_test
ON CONFLICT ON CONSTRAINT commit_log_ports_vuxml_commit_port_vuxml_key DO NOTHING";

#		print "sql is $sql\n";
		print ".";

		$sth = $dbh->prepare($sql);
		$sth->execute(@params) ||
			die "Could not execute SQL $sql ... maybe invalid?";
		$sth->finish();
	}

	$| = $OldValue;

	print "\nfinished marking those commits\n";
}

sub PackageVersion($;$;$) {
	my $this         = shift;
	my $PortVersion  = shift;
	my $PortRevision = shift;
	my $PortEpoch    = shift;

	my $PackageVersion = $PortVersion;
    if (defined($PortRevision) && $PortRevision ne '' && $PortRevision ne '0') {
		$PackageVersion .= '_' . $PortRevision
	}

	if (defined($PortEpoch) && $PortEpoch ne '' && $PortEpoch ne '0') {
		$PackageVersion .= ',' . $PortEpoch;
	}

	return $PackageVersion;
}

sub TestVersionValues($;$;$) {
	my $this       = shift;
	my $Version1   = shift;
	my $Operator   = shift;
	my $Version2   = shift;

	my $TestResult = undef;

	my %Operators = ('lt' => {
                                '<' => 1,
                             },
	                 'le' => {
	                            '<' => 1,
	                            '=' => 2,
	                         },
	                 'gt' => {
	                            '>' => 1,
	                         },
	                 'ge' => {
	                            '>' => 1,
	                            '=' => 2,
	                         },
	                 'eq' => {
	                             '=' => 1,
	                         },
	                );

	#
	# Run pkg version -t without a shell.  The versions come from vuln.xml
	# and from port Makefiles, and used to be pasted into a backtick
	# command line, so a version such as "1.0;touch /tmp/x" would have
	# run the extra command, and one with a space or quote in it would
	# have been split or broken by the shell.  PKGVERSION is one or two
	# words ("/usr/sbin/pkg version"), so it is split into the list here.
	#
	my @command = (split(' ', $FreshPorts::vuxml_mark_commits::PKGVERSION), '-t', $Version1, $Version2);
	print "testing for @command\n";
	my $result = '';
	if (open(my $pkg, '-|', @command)) {
		local $/;
		$result = <$pkg>;
		$result = '' if !defined($result);
		close($pkg);
	} else {
		#
		# pkg could not be started (fork failed, or the binary is gone).
		# $? is not set by a failed open and still holds the status of the
		# last pkg run, usually 0, so without this the empty result would
		# be read as "not affected" and the commit left unmarked.
		#
		my $err = $!;
		Sys::Syslog::syslog('notice', "could not run @command: $err");
		die("could not run @command: $err");
	}
	my $error   = $?;
	if ( $error != 0 ) {
          Sys::Syslog::syslog('notice', 'invoking PKGVERSION for ' . `uname -a` . "Version1='$Version1' Version2='$Version2' failed: " . $error);
          die('invoking PKGVERSION for ' . `uname -a` . "Version1='$Version1' Version2='$Version2' failed: " . $error);
	}

	chomp $result;
	# chomp stopped chomping after we started feeding the vuxml in one at a time.
	$result =~ s/\s+$//;
	
#	print "result is '$result'\n";

	my $ValidResults = $Operators{$Operator};
#	while ( my ($op, $index) = each %$ValidResults) {
#		print "valid match for '$Operator' is '$op'\n"
#	}

	
	if (defined($ValidResults->{$result})) {
		$TestResult = 1;
	} else {
		$TestResult = 0;
	}

	return $TestResult;
}


sub IsCommitAffected($;$) {
	my $this          = shift;
	my $CommitVersion = shift;
	my $Range         = shift;

	my $TestResult    = undef;

	$TestResult = $this->TestVersionValues($CommitVersion, $Range->{'op1'}, $Range->{'v1'});
	if ($TestResult) {
		if (defined($Range->{'v2'})) {
			$TestResult = $this->TestVersionValues($CommitVersion, $Range->{'op2'}, $Range->{'v2'});
		}
	}

	return $TestResult;
}

sub ProcessEachRangeRecord() {
	my $this = shift;

	my $dbh = $this->{dbh};
	my $sth;
	my $sql;
	my $range;
	my $i           = 0;
	my $LastPackage = undef;

	my @Commits         = undef;
	my @AffectedCommits = ();
	my @NoCommit        = ();
	my %Ports;

	# the vid comes from vuln.xml: quote it rather than paste it in
	if (defined($this->{vid}))
	{
	  $sql = "select * from vuxml_ranges(" . $dbh->quote($this->{vid}) . ");";
        }
        else
        {
          $sql = "select * from vuxml_ranges();";
        }

	print "sql is $sql\n";

	$sth = $dbh->prepare($sql);
	$sth->execute ||
		die "Could not execute SQL $sql ... maybe invalid?";

	while ($range = $sth->fetchrow_hashref()) {
		$i++;
		# This is effectively the exit of the loop... once we find a new package,
		# we mark the commits
		if (!defined($LastPackage) || $LastPackage ne $range->{'package_name'}) {
			if (defined($LastPackage)) {
				$this->MarkTheseCommits(\@AffectedCommits);
			}
			
			$LastPackage = $range->{'package_name'};

			print "We have a new package name: '$LastPackage'\n";
			@Commits = $this->CommitsForThisPackage($LastPackage);
			@NoCommit = $this->PortsWithoutCommitForVersion('P.package_name', $LastPackage);
			@AffectedCommits = ();
		} else {
			print "processing another record for that package\n";
		}
		print "*** Working on $range->{'op1'} $range->{'v1'}";
		if (defined($range->{'op2'})) {
			print "*** $range->{'op2'} $range->{'v2'}";
		}
		print "\n";

	        foreach my $Commit (@Commits) {
			my $CommitVersion = $this->PackageVersion($Commit->{'port_version'},  $Commit->{'port_revision'}, $Commit->{'port_epoch'});

			print "Looking at port='$Commit->{'port_id'}' " . sprintf "%10s", $CommitVersion . ' ';
			print "$range->{'op1'} " . sprintf "%10s", $range->{'v1'};
			if (defined($range->{'op2'})) {
				print " $range->{'op1'} " . sprintf "%10s", $range->{'v1'};
			}
			print "\n";

			if ($this->IsCommitAffected($CommitVersion, $range)) {
				print "### this version is affected\n";
				$Commit->{'id'} =  $range->{'id'};

				print "***** saving away this commit:\n";
#				for my $value (keys %$Commit) {
#					print "$value=$Commit->{$value}\n";
#				}

				push @AffectedCommits, ( { commit_log_id => $Commit->{'id'},
				                           vid           => $range->{'id'},
				                           port_id       => $Commit->{'port_id'},
				                           port_version  => $Commit->{'port_version'},
				                           port_revision => $Commit->{'port_revision'},
				                           port_epoch    => $Commit->{'port_epoch'},
				                           port_name_revision => $Commit->{'port_name_revision'},
				                         }
				);

				# keep track of this ports because we need to recalculate
				$Ports{$Commit->{'port_id'}} = $Commit->{'port_id'};

#				$Commit = undef;

				print "We have found " . scalar(@AffectedCommits) . " affected commits\n";

			}
			else
			{
				print "not affected\n";
			}
		}

		# These have no commit to mark, but still need to be recounted.
		foreach my $port (@NoCommit) {
			next if ($Ports{$port->{id}});

			my $Version = $this->PackageVersion($port->{version}, $port->{revision}, $port->{portepoch});
			if ($this->IsCommitAffected($Version, $range)) {
				print "port_id $port->{id} is at $Version, which is affected but has no commit\n";
				$Ports{$port->{id}} = $port->{id};
			}
		}
	}

	# whatever you do as you exit this loop, you must
	# also do in the 'found new package'-loop above
	$this->MarkTheseCommits(\@AffectedCommits);
	
	# when all else is done, we do this for all the ports.
	$this->CalculateVulnerabilityCount(\%Ports);

	return $i;
}

sub CalculateVulnerabilityCount($;$) {
	my $this     = shift;
	my $PortsRef = shift;
	my %Ports	 = %{$PortsRef};

	
	my $PV = FreshPorts::PortsVulnerable->new($this->{dbh});
	while (my ($port_id, $ignore) = each %Ports) {
		$PV->AdjustVulnerabilityCountForPort($port_id);
	}	
}

sub RecordVulnerabilitiesForThisPortVersion($;$;$;$;$;$) {
	my $this         = shift;
	my $CommitLogID  = shift;
	my $PortID       = shift;
	my $Package      = shift;
	my $PortVersion  = shift;
	my $PortRevision = shift;
	my $PortEpoch    = shift;

	my $dbh = $this->{dbh};
	my $sth;
	my $sql;
	my $range;
	my $i           = 0;
	my $LastPackage = undef;

	my @Commits         = undef;
	my @AffectedCommits = ();

	my $Version = $this->PackageVersion($PortVersion, $PortRevision, $PortEpoch);

	$sql = 'select * from vuxml_ranges_package(' . $dbh->quote($Package) . ')';

	print "sql is $sql\n";

	$sth = $dbh->prepare($sql);
	$sth->execute ||
		die "Could not execute SQL $sql ... maybe invalid?";

	# one row per vuln: a vuln can have several ranges this version falls in
	my %Marked;
	while ($range = $sth->fetchrow_hashref()) {
		$i++;
		if ($this->IsCommitAffected($Version, $range)) {
			print '### this version is affected by ' . $range->{id} . "\n";
			if (!$Marked{$range->{id}}) {
				$Marked{$range->{id}} = 1;
				$this->MarkOneCommit($range->{id}, $PortID, $CommitLogID);
			}			
		}
	}
	$sth->finish();

	return $i;
}

sub ClearCachedEntries($) {
	my $this = shift;
	my $VID  = shift;

	my $dbh  = $this->{dbh};
	my $sth;
	my $sql;
	my $updated_port;
	my $i = 0;

	$sql = '
SELECT P.id   AS port_id,
       C.name AS category,
       E.name AS port
 FROM element E, categories C, ports P 
    JOIN (SELECT DISTINCT port_id
            FROM commit_log_ports_vuxml CLPV, vuxml V
           WHERE CLPV.vuxml_id = V.id
             AND V.vid = ' . $dbh->quote($VID) . ') as tmp on P.id = tmp.port_id
           WHERE E.id = P.element_id
             AND C.id = P.category_id
        ORDER BY category, port';

	print "sql is $sql\n";

	$sth = $dbh->prepare($sql);
	$sth->execute ||
		die "Could not execute SQL $sql ... maybe invalid?";

	my $Caching = FreshPorts::Caching->new($dbh);
	while ($updated_port = $sth->fetchrow_hashref()) {
        	$i++;
		$Caching->RemovePortFromCache($updated_port->{port_id}, $updated_port->{category}, $updated_port->{port});
	}

	$sth->finish();

	return $i;
}


my @var = uname();

my ($FreeBSDVersion) = $var[2]  =~ /(\d+)/;

if ($FreeBSDVersion eq 4) {
  $FreshPorts::vuxml_mark_commits::PKGVERSION = '/usr/local/sbin/pkg_version';
} else {
  if ($FreeBSDVersion eq 6 || $FreeBSDVersion eq 7 || $FreeBSDVersion eq 8 || $FreeBSDVersion eq 9) {
    $FreshPorts::vuxml_mark_commits::PKGVERSION = '/usr/sbin/pkg_version';
  } else {
    if ( $FreeBSDVersion ge 10 ) {
      $FreshPorts::vuxml_mark_commits::PKGVERSION = '/usr/sbin/pkg version';
    } else {
      Sys::Syslog::syslog('notice', 'cannot determine correct PKGVERSION for ' . `uname -a`);
      die('cannot determine correct PKGVERSION for ' . `uname -a`);
    }
  }
}

1;
