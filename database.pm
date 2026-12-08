#!/usr/local/bin/perl -w
#
# $Id: database.pm,v 1.5 2006-12-17 12:04:00 dan Exp $
#
# Copyright (c) 2001-2026 Dan Langille
#

package FreshPorts::Database;

use strict;
use FreshPorts::utilities;
use DBI;
use Sys::Syslog;
use FreshPorts::constants;

require FreshPorts::config;

#
# Load the database passwords from FreshPorts/config_secrets.pm, found
# through @INC like config.pm (it may be a symlink to the real file).  It
# is loaded here, and only here, so code which needs config.pm but never
# connects to the database does not need read access to the passwords.
#
# No config_secrets.pm: the passwords are whatever config.pm set, as they
# were before this file existed.  Returns false, after logging why, if the
# file exists but cannot be loaded (most often: this user may not read it).
#
my $SecretsLoaded = 0;

sub LoadSecrets {
    return 1 if $SecretsLoaded;

    my ($Secrets) = grep { -e } map { "$_/FreshPorts/config_secrets.pm" } grep { !ref } @INC;

    if (defined $Secrets) {
        if (!eval { require FreshPorts::config_secrets; 1 }) {
            FreshPorts::Utilities::ReportError('err', "could not load $Secrets: $@", 0);
            return 0;
        }
    }

    $SecretsLoaded = 1;
    return 1;
}

sub GetDBHandle {
    my %opts = @_;
    
    my $user;
    my $password;

    LoadSecrets() or return undef;

    # was anything passed in
    my $ConnectionType = delete($opts{$FreshPorts::Constants::DB_ConnectionType});

    # was anything passed in
    my $sslmode = $FreshPorts::Config::ssl_mode;

    # assign a default value for $ConnectionType
    if (!defined($ConnectionType)) {
        $ConnectionType = $FreshPorts::Constants::DB_ConnectionType_Commits;
    }

    # assign a default value
    if (!defined($sslmode)) {
        $sslmode = 'require';
    }

    # check values for $sslmode
    # as found at https://www.postgresql.org/docs/current/static/libpq-ssl.html
    #
    # Anything else is replaced by require, and said so in syslog.  This
    # list used to have 'verify-ca' with a TAB after it, so a configured
    # verify-ca never matched and was quietly turned into require, which
    # does not check the server certificate.
    my %ValidSSLModes = map { $_ => 1 } qw(disable allow prefer require verify-ca verify-full);
    if (!$ValidSSLModes{$sslmode}) {
        FreshPorts::Utilities::ReportError('warning', "ssl_mode '$sslmode' is not one libpq knows; using require", 0);
        $sslmode = 'require';
    }

    # check values for $ConnectionType
    if ($ConnectionType eq $FreshPorts::Constants::DB_ConnectionType_Commits) {
        $user     = $FreshPorts::Config::user;
        $password = $FreshPorts::Config::password;
    } elsif ($ConnectionType eq $FreshPorts::Constants::DB_ConnectionType_ReadOnly) {
        $user     = $FreshPorts::Config::user_readonly;
        $password = $FreshPorts::Config::password_readonly;
    } else {
        # There was once a Listener type, for fp-listen, but fp-listen is
        # Python on the web host and logs in with fp-listen.ini; nothing used it.
        FreshPorts::Utilities::ReportError('err', "unknown connection type '$ConnectionType'", 0);
        return undef;
    }

    my $dbh_pg = DBI->connect('DBI:Pg:dbname=' . $FreshPorts::Config::dbname . ';host=' . $FreshPorts::Config::host . ';sslcertmode=disable ;sslmode=' . $sslmode . ';client_encoding=UTF8', $user, $password);
    #
    # DBI->connect returns undef when it fails.  Return undef, so a caller's
    # "GetDBHandle() || die" and "if (!$dbh)" work.
    #
    # This used to test $dbh_pg->{Active} first.  On undef that quietly
    # turns $dbh_pg into an empty hash, which is true, so "could not
    # connect" was never logged, "|| die" never fired, and the caller
    # crashed later with "Can't call method prepare on unblessed reference".
    # Callers which test $dbh->{Active} still see false.
    #
    if (!$dbh_pg) {
        FreshPorts::Utilities::ReportError('err', "could not connect to $FreshPorts::Config::dbname: " . ($DBI::errstr // 'no error given'), 0);
        return undef;
    }

    $dbh_pg->{AutoCommit} = 0;

    # trying to avoid DBI db handle 0x142b99534a68 has 1 uncleared child handles during global destruction
    $dbh_pg->{AutoInactiveDestroy} = 1;

    return $dbh_pg;
}

1;
