#!/usr/local/bin/perl -w
#
# $Id: element.pm,v 1.13 2012-09-25 18:11:23 dan Exp $
#
# Copyright (c) 2001-2026 Dan Langille
#

package FreshPorts::Element;

use strict;
use File::Basename;
use FreshPorts::utilities;

$FreshPorts::Element::Active	= 'A';
$FreshPorts::Element::Deleted	= 'D';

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

sub save {
	my $this = shift;

	#
	# if id is supplied, we are updating. otherwise we are inserting.
	# if parent_id is supplied, it will be used.  Otherwise, it will
	# be derived from pathname.  if parent_id is set, it is assumed
	# that pathname is correct.
	# if name is not supplied, it will be derived from pathname.
	# 

	my $dbh = $this->{dbh}; # just a short cut...
	my $sth;
	my $sql;
	my @row;

	# get the name if not supplied
	if (!$this->{name}) {
		if (!$this->{pathname}) {
			FreshPorts::Utilities::ReportError('warning', "neither name nor pathname supplied", 1);
		}
		$this->{name} = File::Basename::basename($this->{pathname});
	}

	if (!$this->{status}) {
		$this->{status} = $FreshPorts::Element::Active;
	}

	if ($this->{id}) {
		# we are updating

		my $parentID;

		if ($this->{parent_id} eq '')
		{
			$parentID = 'null';
		}
		else
		{
			$parentID = $this->{parent_id}
		}

		$sql = "
update element  
   set name                = " . $dbh->quote($this->{name}) . ", 
       parent_id           = $parentID,
       directory_file_flag = " . $dbh->quote($this->{directory_file_flag}) . ", 
       status              = " . $dbh->quote($this->{status}) . " 
 where id                  = $this->{id}";

		$sth = $this->{dbh}->prepare($sql);
		$sth->execute ||
			FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);
		$sth->finish();
	} else {
		# we are inserting
		$sql = 'select Element_Add(' . $dbh->quote($this->{pathname}) . ', ' . $dbh->quote($this->{directory_file_flag}) . ')';

#		print "sql is $sql\n";

		$sth = $this->{dbh}->prepare($sql);
		$sth->execute ||
			FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);

		@row = $sth->fetchrow_array();

		$sth->finish();

		$this->{id} = $row[0];
	}

	# after saving, return the ID
	return $this->{id};
}

sub update_status {
	my $this = shift;

	#
	# if id is supplied, we are updating. otherwise we are inserting.
	# if parent_id is supplied, it will be used.  Otherwise, it will
	# be derived from pathname.  if parent_id is set, it is assumed
	# that pathname is correct.
	# if name is not supplied, it will be derived from pathname.
	# 

	my $dbh = $this->{dbh}; # just a short cut...
	my $sth;
	my $sql;
	my @row;

	if ($this->{id}) {
		# we are updating

		$sql = "
update element  
   set status = " . $dbh->quote($this->{status}) . " 
 where id     = $this->{id}";

		$sth = $this->{dbh}->prepare($sql);
		$sth->execute ||
			FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);
	}

	$sth->finish();
	
	# after saving, return the ID
	return $this->{id};
}

sub reactivate_parents {
	my $this = shift;

	#
	# Set every deleted ('D') directory above this element back to active ('A').
	#
	# Call this when a file is added or modified: the file exists, so every
	# directory above it exists too.  Without this, a directory that was once
	# marked deleted stays deleted after files are added to it again.  Under
	# SVN that happened whenever a commit emptied a directory: the commit email
	# listed the directory as deleted.  Example: devel/emscripten/files was
	# marked deleted in 2019 and stayed so while it held files for years.
	# updates-2026-12-09-reactivate-refilled-directories.ddl repaired the rows
	# already affected.
	#
	# Port directories (rows in the ports table) are not changed here.  A
	# port's status follows its Makefile (check_siblings trigger), and
	# ports.status follows element.status, so a port is brought back by its
	# Makefile, not by any other file.  The walk upwards still passes through
	# a port directory, so directories above it are still reactivated.
	#
	# Returns the number of directories changed.
	#

	return 0 if !$this->{id};

	my $sql = "
WITH RECURSIVE up (id) AS (
   SELECT parent_id
     FROM element
    WHERE id = \$1
      AND parent_id IS NOT NULL
   UNION
   SELECT E.parent_id
     FROM element E
     JOIN up ON E.id = up.id
    WHERE E.parent_id IS NOT NULL
)
UPDATE element
   SET status = '$FreshPorts::Element::Active'
 WHERE id IN (SELECT id FROM up)
   AND status              = '$FreshPorts::Element::Deleted'
   AND directory_file_flag = 'D'
   AND NOT EXISTS (SELECT 1 FROM ports P WHERE P.element_id = element.id)";

	my $sth = $this->{dbh}->prepare($sql);
	my $rows = $sth->execute($this->{id});
	if (!defined($rows)) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql with id $this->{id}", 1);
		return 0;
	}
	$sth->finish();

	# DBI returns '0E0' for zero rows: true, but numerically 0.
	return $rows + 0;
}


sub FetchByID {
	my $this = shift;

	my $dbh  = $this->{dbh};

	my $sql = "select *, element_pathname(id) as pathname from element where id = $this->{id}";
#	print "sql = '$sql'\n";

	my $sth = $dbh->prepare($sql);
	if (!$sth->execute) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);
	}

	my $row = $sth->fetchrow_hashref();

	$sth->finish();

	$this->{id}                  = $row->{id};
	$this->{name}                = $row->{name};
	$this->{parent_id}           = $row->{parent_id};
	$this->{directory_file_flag} = $row->{directory_file_flag};
	$this->{status}              = $row->{status};
	$this->{pathname}            = $row->{pathname};

	return $this->{id};
}

sub FetchByName {
	# obtain the element based on the pathname supplied
	my $this = shift;

	my $dbh  = $this->{dbh};
	if (!$dbh) {
		FreshPorts::Utilities::ReportError('warning', " no database handle!", 1);
	}

	my ($sql, $sth, @row);

	$sql = "select Pathname_ID(" . $dbh->quote($this->{pathname}) . ")";
	print "sql = '$sql'\n";

	$sth = $dbh->prepare($sql);
	if (!$sth->execute) {
		FreshPorts::Utilities::ReportError('warning', "Could not execute SQL $sql ... maybe invalid?", 1);
	}

	@row = $sth->fetchrow_array();

	print "Element::FetchByName - here is what that SQL returned\n";	
	foreach (@row) {
		if (defined($_)) {
			print "Element::FetchByName found: $_ \n";
		}
	}
	print "done....\n";	

	$sth->finish();
	$this->{id} = $row[0];
	
	# now that we have the ID for this name, let's fetch it...
	#
	if ($this->{id}) {
		print "I found this element id for that pathname: " . $this->{id} . "\n";
		return $this->FetchByID();
	} else {
		print "I found nothing for that pathname\n";
		return $this->{id};
	}
}

sub strip_ports_dir($) {

	# take an element name, and remove the leading /ports/head or /ports/branches/foo from the path name
	# for example: /ports/head/lang/yap/Makefile
	#              /ports/head/lang/yap/files/patch-Makefile.in
	#              /ports/head/lang/yap/pkg-descr
	# in all three cases, the return strings are:
	

	my $this	= shift;

	# split the incoming path up by /
	# This will have a leading /, so we wind up with
	#
	# 1 = '';
	# 2 = 'ports';
	# 3 = 'head';
	#
	# for example.
	#
	my @path = split '/', shift;
	
	# shift off elements until it 'ports'
	while(@path && shift @path ne 'ports') {};

	# the next bit must be either branches or head
	my $bit = shift @path;
	if ($bit eq 'branches') {
		# if branches, shift it away
		shift @path;
	} elsif ($bit ne 'head') {
		# if not the expected values, die
		die "Invalid ports path";
	}

	# add a / to the front of the path
	return join '/', @path;
}


1;
