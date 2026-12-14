################################################################################
#
# File:         $RCSfile: MAPS.pm,v $
# Revision:     $Revision: 1.1 $
# Description:  Main module for Mail Authentication and Permission System (MAPS)
# Author:       Andrew@DeFaria.com
# Created:      Fri Nov 29 14:17:21  2002
# Modified:     $Date: 2013/06/12 14:05:47 $
# Language:     perl
#
# (c) Copyright 2000-2018, Andrew@DeFaria.com, all rights reserved.
#
################################################################################
package MAPS;

use strict;
use warnings;

use DBI;
use Carp;
use FindBin;
use lib "$FindBin::Bin", "$FindBin::Bin/../lib";
use Exporter;
use Encode;
use MIME::Words qw(:all);

use MAPSLog;
use MAPS::Filter::DisplayNameSpoof;
use MIME::Entity;
use Net::SMTP;

use Display;
use MyDB;
use Utils;
use DateUtils;

use base qw(Exporter);

our $db;

our $VERSION = '4.0';

# Globals
my $userid = $ENV{MAPS_USERNAME} ? $ENV{MAPS_USERNAME} : $ENV{USER};

my %useropts;
my $mailLoopMax = 5;

## no critic (Modules::ProhibitAutomaticExportation)
our @EXPORT = qw(
  Add2Blacklist
  Add2Nulllist
  Add2Whitelist
  AddEmail
  AddList
  AddLog
  AddUserxx
  AddUserOptions
  AuthFailMsg
  AutoFinalizeSpamCopReport
  Blacklist
  CheckAndEscalateRecruiterDomain
  check_and_escalate_recruiter_domain
  CheckDKIM
  CheckDMARC
  CheckEmail
  CheckSPF
  CleanEmail
  CleanLog
  CleanList
  CountEmail
  CountList
  CountLog
  CountLogDistinct
  Decrypt
  DeleteEmail
  DeleteList
  Encrypt
  ExtractPhishingDetails
  FindEmail
  FindList
  FindLog
  FindUser
  FindUsers
  ForwardMsg
  %FREE_DOMAINS
  @FREE_DOMAINS
  GetBaseDomain
  GetContext
  GetEmail
  GetList
  GetLog
  GetNextSequenceNo
  GetRows
  GetUser
  GetUserOptions
  IsFreeDomain
  IsProtectedDomain
  ListLog
  ListUsers
  Login
  Nulllist
  OnBlacklist
  OnNulllist
  OnWhitelist
  OptimizeDB
  ReadMsg
  ReportPhishing
  ResequenceList
  ReturnList
  ReturnWholeList
  ReturnMsg
  ReturnMessages
  ReturnSenders
  ReturnTopHitters
  ReturnTopDomains
  SaveMsg
  SearchEmails
  SeedDisplayNameDomain
  SendMsg
  SetContext
  Space
  SpoofMsg
  SubmitToSpamCop
  TriggerPostfixDomainBlock
  UpdateList
  UpdateUser
  UpdateUserOptions
  UserExists
  Whitelist
);

my $mapsbase = "$FindBin::Bin/..";

# Insternal routines
sub _cleanTables($$;$) {
  my ($table, $timestamp, $dryrun) = @_;

  my $condition = "userid = '$userid' and timestamp < '$timestamp'";

  if ($dryrun) {
    return $db->count ($table, $condition);
  } else {
    my ($count, $msg) = $db->delete ($table, $condition);

    return $count;
  }    # if
}    # _cleanTables

sub _retention2Days($) {
  my ($retention) = @_;

  # Of the retnetion periods I'm thinking of where they are <n> and then
  # something like (days|weeks|months|years) none are tricky except for months
  # because months, unlike (days|weeks|years) are ill-defined. Are there 28, 29
  # 30 or 31 days in a month? Days are simple <n> days. Weeks are simple <n> * 7
  # days. Years are simple - just change the year (a little oddity of 365 or
  # 366) days this year? To keep things simple, we will ignore the oddities of
  # leap years and just use 30 for number of days in month. We really don't need
  # to be that accurate here...
  #
  # BTW we aren't checking for odd things like 34320 weeks or 5000 years...
  if ($retention =~ /(\d+)\s+(day|days)/) {
    return $1;
  } elsif ($retention =~ /(\d+)\s+(week|weeks)/) {
    return $1 * 7;
  } elsif ($retention =~ /(\d+)\s+(month|months)/) {
    return $1 * 30;
  } elsif ($retention =~ /(\d+)\s+(year|years)/) {
    return $1 * 365;
  }    # if
}    # _retention2Days

sub _getnext() {
  return $db->getnext;
}    # _getnext

sub OpenDB($$) {
  my ($username, $password) = @_;

  my $dbname   = 'MAPS';
  my $dbserver = $ENV{MAPS_SERVER} || 'localhost';

  $db = MyDB->new ($username, $password, $dbname, $dbserver);

  croak "Unable to instantiate MyDB ($username\@$dbserver:$dbname)" unless $db;

  return;
}    # OpenDB

BEGIN {
  my $MAPS_username = "maps";
  my $MAPS_password = "spam";

  OpenDB ($MAPS_username, $MAPS_password);
}    # BEGIN

sub Add2Blacklist(%) {
  my (%params) = @_;

  # Add2Blacklist will add an entry to the blacklist
  # First SetContext to the userid whose black list we are adding to
  SetContext ($params{userid});

  # Check if already on blacklist (includes wildcard matches)
  my ($status, $rec) = OnBlacklist ($params{sender}, 0);
  if ($status) {
    my $rule = ($rec->{pattern} // '') . '@' . ($rec->{domain} // '');
    $rule .= " ($rec->{comment})" if $rec->{comment};
    return -1, "Entry already matches existing rule - $rule";
  }    # if

  # Add to black list
  $params{sequence} = 0;
  $params{type}     = 'black';
  my ($err, $msg) = AddList (%params);

  return -$err, $msg if $err;

  # Remove from other lists
  for my $type (qw(white null)) {
    FindList (
      userid => $params{userid},
      type   => $type,
      sender => $params{sender}
    );
    my $deleted = 0;
    while (my $rec = GetList ()) {
      DeleteList (
        userid   => $params{userid},
        type     => $type,
        sequence => $rec->{sequence}
      );
      $deleted++;
    }    # while
    ResequenceList (userid => $params{userid}, type => $type) if $deleted;
  }    # for

  # Log that we black listed the sender
  Info (
    userid  => $params{userid},
    message => "Added $params{sender} to "
      . ucfirst $params{userid}
      . "'s black list"
  );
  Logmsg (
    userid  => $params{userid},
    type    => 'blacklist',
    sender  => $params{sender},
    message => 'Blacklisted sender',
  );

  # Delete old emails
  my ($count) = DeleteEmail (
    userid => $params{userid},
    sender => $params{sender},
  );

  # Log out many emails we managed to remove
  Info (
    userid  => $params{userid},
    message => "Removed $count emails from $params{sender}"
  );

  $msg = $count == 1 ? "$count message deleted" : "$count messages deleted";

  # Ongoing Real-Time Strike Escalation Hook:
  # When an individual address is added to the blacklist with 'recruiter' in
  # the comment field, check if the domain has reached the strike threshold.
  if (($params{comment} // '') =~ /recruiter/i && ($params{sender} // '') =~ /^[^@]+\@([^@]+)$/) {
    my ($esc_status, $esc_msg) = check_and_escalate_recruiter_domain (
      $db->{db},
      $params{sender},
      $params{threshold},
      $params{userid}
    );
    if ($esc_status && $esc_status > 0) {
      $msg .= " ($esc_msg)";
    }
  }

  return $count, $msg;
}    # Add2Blacklist

sub Add2Nulllist(%) {
  my (%params) = @_;

  # First SetContext to the userid whose null list we are adding to
  SetContext ($params{userid});

  # Check if already on nulllist (includes wildcard matches)
  my ($status, $rec) = OnNulllist ($params{sender}, 0);
  if ($status) {
    my $rule = ($rec->{pattern} // '') . '@' . ($rec->{domain} // '');
    $rule .= " ($rec->{comment})" if $rec->{comment};
    return -1, "Entry already matches existing rule - $rule";
  }    # if

  # Add to null list
  $params{sequence} = 0;
  $params{type}     = 'null';
  my ($err, $msg, $sequence) = AddList (%params);

  return -$err, $msg if $err;

  # Remove from other lists
  for my $type (qw(white black)) {
    FindList (
      userid => $params{userid},
      type   => $type,
      sender => $params{sender}
    );
    my $deleted = 0;
    while (my $rec = GetList ()) {
      DeleteList (
        userid   => $params{userid},
        type     => $type,
        sequence => $rec->{sequence}
      );
      $deleted++;
    }    # while
    ResequenceList (userid => $params{userid}, type => $type) if $deleted;
  }    # for

  # Log that we null listed the sender
  Info (
    userid  => $params{userid},
    message => "Added $params{sender} to "
      . ucfirst $params{userid}
      . "'s null list"
  );
  Logmsg (
    userid  => $params{userid},
    type    => 'nulllist',
    sender  => $params{sender},
    message => 'Nulllisted sender',
  );

  # Delete old emails
  my ($count) = DeleteEmail (
    userid => $params{userid},
    sender => $params{sender},
  );

  # Log out many emails we managed to remove
  Info (
    userid  => $params{userid},
    message => "Removed $count emails from $params{sender}"
  );

  $msg = $count == 1 ? "$count message deleted" : "$count messages deleted";

  return $count, $msg, $sequence;
}    # Add2Nulllist

sub SeedDisplayNameDomain(%) {
  my (%params) = @_;

  return 0 unless $db && $db->{db};

  my $filter = MAPS::Filter::DisplayNameSpoof->new(dbh => $db->{db});
  return eval {
    $filter->seed_display_name(
      display_name => $params{display_name},
      domain       => $params{domain} || $params{sender} || $params{org_domain},
      source       => $params{source} || 'whitelist',
      now          => $params{now},
    );
  } || 0;
}    # SeedDisplayNameDomain

sub Add2Whitelist(%) {
  my (%params) = @_;

  # Add2Whitelist will add an entry to the whitelist
  # First SetContext to the userid whose white list we are adding to
  SetContext ($params{userid});

  # Seed display_name_domains trust map if a display name or comment was supplied
  my $seed_name = $params{display_name} // $params{comment};
  if (defined $seed_name && length $seed_name && defined $params{sender}) {
    SeedDisplayNameDomain (
      display_name => $seed_name,
      sender       => $params{sender},
      source       => 'whitelist',
    );
  }

  # Check if already on whitelist (includes wildcard matches)
  my ($status, $rec) = OnWhitelist ($params{sender}, $params{userid}, 0);
  if ($status) {
    my $rule = ($rec->{pattern} // '') . '@' . ($rec->{domain} // '');
    $rule .= " ($rec->{comment})" if $rec->{comment};
    return -1, "Entry already matches existing rule - $rule";
  }    # if

  # Add to white list
  $params{sequence} = 0;
  $params{type}     = 'white';

  my ($err, $msg) = AddList (%params);

  return -$err, $msg if $err;

  # Remove from other lists
  for my $type (qw(black null)) {
    FindList (
      userid => $params{userid},
      type   => $type,
      sender => $params{sender}
    );
    my $deleted = 0;
    while (my $rec = GetList ()) {
      DeleteList (
        userid   => $params{userid},
        type     => $type,
        sequence => $rec->{sequence}
      );
      $deleted++;
    }    # while
    ResequenceList (userid => $params{userid}, type => $type) if $deleted;
  }    # for

  # Log that we registered a user
  Logmsg (
    userid  => $params{userid},
    type    => 'registered',
    sender  => $params{sender},
    message => 'Registered new sender',
  );

  # Check to see if there are any old messages to deliver
  ($err, $msg) = $db->find (
    'email',
    "sender = '$params{sender}'",
    ['userid', 'sender', 'data']
  );

  return ($err, $msg) if $err;

  # Deliver old emails
  my $messages = 0;
  $status = 0;

  while (my $rec = $db->getnext) {
    last unless $rec->{userid};

    # Live seeding hook: extract From: display name from rescued/ham-trained message
    if (defined $rec->{data} && $rec->{data} =~ /^From:\s*([^\r\n]+)/mi) {
      my ($dn, $addr, $dom) = MAPS::Filter::DisplayNameSpoof::parse_from_header($1);
      if ($dn && ($dom || $rec->{sender})) {
        SeedDisplayNameDomain (
          display_name => $dn,
          domain       => $dom || $rec->{sender},
          source       => 'whitelist',
        );
      }
    }

    $status = Whitelist ($rec->{sender}, $rec->{data});

    last if $status;

    $messages++;
  }    # while

  # Return if we has a problem delivering email
  return -1, 'Problem delivering some email' if $status;

  # Remove delivered messages
  my ($count, $d_msg) = DeleteEmail (
    userid => $params{userid},
    sender => $params{sender},
  );

  $msg = $count == 1 ? "$count message deleted" : "$count messages deleted";

  return $count, $msg;
}    # Add2Whitelist

sub AddEmail(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'sender', 'subject', 'data'], \%rec);

  $rec{timestamp} = UnixDatetime2SQLDatetime (scalar (localtime));

  # Pass data as BLOB to prevent UTF-8 corruption
  if (exists $rec{data}) {
    $rec{data} = {type => 'BLOB', value => $rec{data}};
  }

  return $db->add ('email', %rec);
}    # AddEmail

sub AddList(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'type', 'sender', 'sequence'], \%rec);

  croak "Type $rec{type} not valid. Must be one of white, black or null"
    unless $rec{type} =~ /(white|black|null)/;

  croak "Sender must contain \@" unless $rec{sender} =~ /\@/;

  $rec{retention} //= '';
  $rec{retention} = lc $rec{retention};

  $rec{hit_count} //= $db->count ('email',
    "userid = '$rec{userid}' and sender like '%$rec{sender}%'");

  ($rec{pattern}, $rec{domain}) = split /\@/, delete $rec{sender};

  my $p_cond =
    length ($rec{pattern} || '')
    ? "pattern = '$rec{pattern}'"
    : "(pattern is null or pattern = '')";
  my $d_cond =
    length ($rec{domain} || '')
    ? "domain = '$rec{domain}'"
    : "(domain is null or domain = '')";

  if (
    $db->count (
      'list',
      "userid = '$rec{userid}' and type = '$rec{type}' and $p_cond and $d_cond"
    )
    )
  {
    return 1, "Entry already exists";
  }    # if

  $rec{sequence} = GetNextSequenceNo (%rec);

  $rec{last_hit} //= UnixDatetime2SQLDatetime (scalar (localtime));

  return $db->add ('list', %rec), $rec{sequence};
}    # AddList

sub AddLog(%) {
  my (%params) = @_;

  # Some email senders are coming in mixed case. We don't want that
  $params{sender} = $params{sender} ? lc $params{sender} : '';

  if (defined $params{message} && length ($params{message}) > 255) {
    $params{message} = substr ($params{message}, 0, 251) . '...]'
      if $params{message} =~ /\[/ && $params{message} !~ /\]$/;
    $params{message} = substr ($params{message}, 0, 252) . '...'
      if length ($params{message}) > 255;
  }

  $params{timestamp} = UnixDatetime2SQLDatetime (scalar (localtime));

  return $db->add ('log', %params);
}    # AddLog

sub AddUser(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'name', 'email', 'password'], \%rec);

  return 1 if UserExists ($rec{userid});

  return $db->add ('user', %rec);
}    # Adduser

sub AddUserOptions(%) {
  my (%rec) = @_;

  croak ('Userid is required') unless $rec{userid};
  croak ('No options to add')  unless $rec{options};

  return (1, "User doesn't exists") unless UserExist ($rec{userid});

  my %useropts = delete $rec{userid};
  my %opts     = delete $rec{options};

  my ($err, $msg);

  for my $key (%opts) {
    $useropts{name}  = $_;
    $useropts{value} = $opts{$_};

    ($err, $msg) = $db->add ('useropts', %useropts);

    last if $err;
  }    # for

  return ($err, $msg) if $err;
  return;
}    # AddUserOptions

sub Blacklist(%) {

  # Blacklist will send a message back to the $sender telling them that
  # they've been blacklisted. Currently we save a copy of the message.
  # In the future we should just disregard the message.
  my (%rec) = @_;

  # Check to see if this sender has already been returned to. Count log entries
  # (type='returned') rather than saved emails - the email table is scrubbed by
  # mapsscrub and resets before mailLoopMax is ever reached.
  my $msg_count = $db->count ('email',
    "userid='$rec{userid}' and sender like '%$rec{sender}%'");

  if ($msg_count < $mailLoopMax) {

    # Bounce email
    my @spammsg = split "\n", $rec{data};

    SendMsg (
      userid  => $rec{userid},
      sender  => $rec{sender},
      subject => 'Your email has been discarded by MAPS',
      msgfile => "$mapsbase/blacklist.html",
      data    => $rec{data},
    );

    Logmsg (
      userid  => $userid,
      type    => 'blacklist',
      sender  => $rec{sender},
      message => 'Sent blacklist reply',
    );
  } else {
    Logmsg (
      userid  => $userid,
      type    => 'mailloop',
      sender  => $rec{sender},
      message => 'Mail loop encountered',
    );
  }    # if

  $rec{hit_count}++ if $rec{sequence};

  RecordHit (
    userid    => $userid,
    type      => 'black',
    sequence  => $rec{sequence},
    hit_count => $rec{hit_count},
  );

  return;
}    # Blacklist

sub CheckEmail(;$$) {
  my ($username, $domain) = @_;

  return lc "$username\@$domain" if $username and $domain;

  # Check to see if a full email address in either $username or $domain
  if ($username) {
    if ($username =~ /(.*)\@(.*)/) {
      return lc "$1\@$2";
    } else {
      return lc "$username\@";
    }    # if
  } elsif ($domain) {
    if ($domain =~ /(.*)\@(.*)/) {
      return lc "$1\@$2";
    } else {
      return "\@$domain";
    }    # if
  }    # if
}    # CheckEmail

sub CheckOnList2 ($$;$) {

  # CheckOnList will check to see if the $sender is on the list.  Return 1 if
  # found 0 if not.
  my ($listtype, $sender, $update) = @_;

  $update //= 1;

  my ($status, $rule, $sequence);

  my $table     = 'list';
  my $condition = "userid='$userid' and type='$listtype'";

  my ($err, $errmsg) = $db->find ($table, $condition, '*', 'order by sequence');

  my ($email_on_file, $rec);

  while ($rec = $db->getnext) {
    unless ($rec->{domain}) {
      $email_on_file = $rec->{pattern};
    } else {
      unless ($rec->{pattern}) {
        $email_on_file = '@' . $rec->{domain};
      } else {
        $email_on_file = $rec->{pattern} . '@' . $rec->{domain};
      }    # if
    }    # unless

    # Escape some special characters
    $email_on_file =~ s/\@/\\@/;
    $email_on_file =~ s/^\*/.\*/;

    # We want to terminate the search string with a "$" iff there's an
    # "@" in there. This is because some "email_on_file" may have no
    # domain (e.g. "mailer-daemon" with no domain). In that case we
    # don't want to terminate the search string with a "$" rather we
    # wish to terminate it with an "@". But in the case of say
    # "@ti.com" if we don't terminate the search string with "$" then
    # "@ti.com" would also match "@tixcom.com"!
    my $search_for =
      $email_on_file =~ /\@/
      ? ($email_on_file =~ /\$$/ ? $email_on_file : "$email_on_file\$")
      : (!defined $rec->{domain} && $email_on_file !~ /\$$/)
      ? "$email_on_file\@"
      : $email_on_file;

    my $matches = 0;
    {
      no warnings 'uninitialized'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      $matches = eval {$sender && $sender =~ /$search_for/i};
    }

    if ($matches) {
      $status = 1;

      $rec->{hit_count} //= 0;

      RecordHit (
        userid    => $userid,
        type      => $listtype,
        sequence  => $rec->{sequence},
        hit_count => $rec->{hit_count} + 1,
      ) if $update;

      last;
    }    # if
  }    # while

  return ($status, $rec);
}    # CheckOnList2

sub CheckOnList ($$;$) {

  # CheckOnList will check to see if the $sender is on the list.  Return 1 if
  # found 0 if not.
  my ($listtype, $sender, $update) = @_;

  $update //= 1;

  my $status = 0;
  my ($rule, $sequence);

  my $table     = 'list';
  my $condition = "userid='$userid' and type='$listtype'";

  my ($err, $errmsg) = $db->find ($table, $condition, '*', 'order by sequence');

  my ($email_on_file, $rec);

  while ($rec = $db->getnext) {
    unless ($rec->{domain}) {
      $email_on_file = $rec->{pattern};
    } else {
      unless ($rec->{pattern}) {
        $email_on_file = '@' . $rec->{domain};
      } else {
        $email_on_file = $rec->{pattern} . '@' . $rec->{domain};
      }    # if
    }    # unless

    # Escape some special characters
    $email_on_file =~ s/\@/\\@/;
    $email_on_file =~ s/^\*/.\*/;

    # We want to terminate the search string with a "$" iff there's an
    # "@" in there. This is because some "email_on_file" may have no
    # domain (e.g. "mailer-daemon" with no domain). In that case we
    # don't want to terminate the search string with a "$" rather we
    # wish to terminate it with an "@". But in the case of say
    # "@ti.com" if we don't terminate the search string with "$" then
    # "@ti.com" would also match "@tixcom.com"!
    my $search_for =
      $email_on_file =~ /\@/
      ? ($email_on_file =~ /\$$/ ? $email_on_file : "$email_on_file\$")
      : (!defined $rec->{domain} && $email_on_file !~ /\$$/)
      ? "$email_on_file\@"
      : $email_on_file;

    my $matches = 0;
    {
      no warnings 'uninitialized'; ## no critic (TestingAndDebugging::ProhibitNoWarnings)
      $matches = eval {$sender && $sender =~ /$search_for/i};
    }

    if ($matches) {
      my $comment = $rec->{comment} ? " - $rec->{comment}" : '';

      $rule =
"Matching rule: ($listtype:$rec->{sequence}) \"$email_on_file$comment\"";
      $rule .= " - $rec->{comment}" if $rec->{comment};
      $status = 1;

      $rec->{hit_count} //= 0;

      RecordHit (
        userid    => $userid,
        type      => $listtype,
        sequence  => $rec->{sequence},
        hit_count => $rec->{hit_count} + 1,
      ) if $update;

      last;
    }    # if
  }    # while

  return ($status, $rule, $rec->{sequence}, $rec->{hit_count});
}    # CheckOnList

sub CleanEmail($;$) {
  my ($timestamp, $dryrun) = @_;

  return _cleanTables 'email', $timestamp, $dryrun;
}    # ClearEmail

sub CleanLog($;$) {
  my ($timestamp, $dryrun) = @_;

  return _cleanTables ('log', $timestamp, $dryrun);
}    # CleanLog

sub CleanList(%) {
  my (%params) = @_;

  CheckParms (['userid', 'type'], \%params);

  my $dryrunstr = $params{dryrun} ? '(dryrun)' : '';

  my $table     = 'list';
  my $condition = "userid='$params{userid}' and type='$params{type}'";
  my $count     = 0;
  my $msg;

  # First let's go through the list to see if we have an domain level entry
  # (e.g. @spammer.com) and also individual entries (baddude@spammer.com) then
  # we don't really need any of the individual entries since the domain block
  # covers them.
  $db->find ($table, $condition, ['domain'], ' and pattern is null');

  while (my $domains = $db->getnext) {
    for my $recs (
      $db->get (
        $table, $condition,
        ['sequence', 'pattern', 'domain'],
        " and domain='$domains->{domain}' and pattern is not null"
      )
      )
    {
      if (@$recs and not $params{dryrun}) {
        for my $rec (@$recs) {
          DeleteList (
            userid   => $params{userid},
            type     => $params{type},
            sequence => $rec->{sequence},
          );

          $params{log}
            ->msg ("Deleted $params{userid}:$params{type}:$rec->{sequence} "
              . "$rec->{pattern}\@$rec->{domain} $dryrunstr")
            if $params{log};

          $count++;
        }    # for
      } elsif (@$recs) {
        if ($params{log}) {
          $params{log}->msg (
            "The domain $domains->{domain} has the following subrecords");

          for my $rec (@$recs) {
            $params{log}->msg ("$rec->{pattern}\@$rec->{domain}");
          }    # for
        }    # if
      }    # if
    }    # for
  }    # while

  $condition =
"userid='$params{userid}' and type='$params{type}' and retention is not null";

  # First see if anything needs to be deleted for retention
  my ($retention_count, $retention_msg) = $db->count ($table, $condition);

  if ($retention_count) {
    my ($err, $errmsg) = $db->find ($table, $condition);

    croak "Unable to find $params{type} entries for $condition - $errmsg" if $err;

    my $todaysDate = Today2SQLDatetime;

    while (my $rec = $db->getnext) {
      my $days = _retention2Days ($rec->{retention});

      my $agedDate = SubtractDays ($todaysDate, $days);

      # If last_hit < retentiondays then delete
      if (Compare ($rec->{last_hit}, $agedDate) == -1) {
        unless ($params{dryrun}) {
          DeleteList (
            userid   => $params{userid},
            type     => $params{type},
            sequence => $rec->{sequence},
          );

          if ($params{log}) {
            $rec->{pattern} //= '';
            $rec->{domain}  //= '';

            $params{log}
              ->msg ("Deleted $rec->{userid}:$params{type}:$rec->{sequence} "
                . "$rec->{pattern}\@$rec->{domain} $dryrunstr");
            $params{log}
              ->dbug ("last hit = $rec->{last_hit} < agedDate = $agedDate");
          }    # if
        }    # unless

        $count++;
      } else {
        $params{log}->dbug (
          "$rec->{userid}:$params{type}:$rec->{sequence}: nodelete $dryrunstr "
            . "last hit = $rec->{last_hit} >= agedDate = $agedDate")
          if $params{log};
      }    # if
    }    # while
  }    # if

  ResequenceList (
    userid => $params{userid},
    type   => $params{type},
  ) if $count && !$params{dryrun};

  return $count;
}    # CleanList

sub CountEmail(%) {
  my (%params) = @_;

  CheckParms (['userid'], \%params);

  my $table     = 'email';
  my $condition = "userid='$params{userid}'";
  $condition .= " and $params{additional}" if $params{additional};

  return $db->count ($table, $condition);
}    # CountEmail

sub CountList(%) {
  my (%params) = @_;

  CheckParms (['userid', 'type'], \%params);

  my $table     = 'list';
  my $condition = "userid='$params{userid}' and type='$params{type}'";

  return $db->count ($table, $condition);
}    # CountList

sub CountLog(%) {
  my (%params) = @_;

  CheckParms (['userid'], \%params);

  my ($additional_condition) = delete $params{additional} || '';

  my $condition = "userid='$userid'";
  $condition .= " and $additional_condition" if $additional_condition;

  return $db->count ('log', $condition);
}    # CountLog

sub CountLogDistinct(%) {
  my (%params) = @_;

  CheckParms (['userid', 'column'], \%params);

  my ($additional_condition) = delete $params{additional} || '';

  my $condition = "userid='$userid'";
  $condition .= " and $additional_condition" if $additional_condition;

  return $db->count_distinct ('log', $params{column}, $condition);
}    # CountLog

sub Decrypt ($$) {
  my ($password, $userid) = @_;

  return $db->decode ($password, $userid);
}    # Decrypt

sub DeleteEmail(%) {
  my (%rec) = @_;

  my $table = 'email';

  CheckParms (['userid', 'sender'], \%rec);

  my ($username, $domain) = split /@/, $rec{sender};
  my $condition;

  if ($username) {
    $condition = "userid = '$rec{userid}' and sender = '$rec{sender}'";
  } else {
    $condition = "userid = '$rec{userid}' and sender like '%\@$domain'";
  }    # if

  return $db->delete ($table, $condition);
}    # DeleteEmail

sub DeleteList(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'type', 'sequence'], \%rec);

  my $condition =
      "userid = '$rec{userid}' and "
    . "type = '$rec{type}' and "
    . "sequence = $rec{sequence}";

  return $db->delete ('list', $condition);
}    # DeleteList

sub Encrypt($$) {
  my ($password, $userid) = @_;

  return $db->encode ($password, $userid);
}    # Encrypt

sub FindEmail(%) {
  my (%params) = @_;

  CheckParms (['userid'], \%params);

  my $table     = 'email';
  my $condition = "userid='$params{userid}'";
  $condition .= " and sender='$params{sender}'"       if $params{sender};
  $condition .= " and timestamp='$params{timestamp}'" if $params{timestamp};

  return $db->find ($table, $condition);
}    # FindEmail

sub FindList(%) {
  my (%params) = @_;

  my ($type, $sender) = @_;

  CheckParms (['userid', 'type'], \%params);

  my $table     = 'list';
  my $condition = "userid='$params{userid}' and type='$params{type}'";

  if ($params{sender}) {
    my ($username, $domain) = split /\@/, $params{sender};

    # Split will return '' if either username or domain is missing. This messes
    # up SQL's find as '' ~= NULL. Therefore we only specify username or domain
    # if it is present.
    $condition .= " and pattern='$username'" if $username;
    $condition .= " and domain='$domain'"    if $domain;
  }    # if

  return $db->find ($table, $condition);
}    # FindList

sub FindLog($) {
  my ($how_many) = @_;

  my $start_at = 0;
  my $end_at   = CountLog (userid => $userid,);

  if ($how_many < 0) {
    $start_at = $end_at - abs ($how_many);
    $start_at = 0 if ($start_at < 0);
  }    # if

  my $table      = 'log';
  my $condition  = "userid='$userid'";
  my $additional = "order by timestamp limit $start_at, $end_at";

  return $db->find ($table, $condition, '*', $additional);
}    # FindLog

sub FindUser(%) {
  my (%params) = @_;

  my $table     = 'user';
  my $condition = '';

  $condition = "userid='$userid'" if $params{userid};

  return $db->find ($table, $condition, $params{fields});
}    # FindUser

sub FindUsers() {
  return $db->find ('user', '', ['userid']);
}    # FindUsers

sub GetEmail() {
  goto &_getnext;
}    # GetEmail

sub GetContext() {
  return $userid;
}    # GetContext

sub GetList() {
  goto &_getnext;
}    # GetList

sub GetLog() {
  goto &_getnext;
}    # GetLog

sub GetNextSequenceNo(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'type'], \%rec);

  my $table     = 'list';
  my $condition = "userid='$rec{userid}' and type='$rec{type}'";

  my $row = $db->getone ($table, $condition, 'max(sequence) as max_seq');
  my $max = $row->{max_seq} // 0;

  return $max + 1;
}    # GetNextSequenceNo

sub GetUser() {
  goto &_getnext;
}    # GetUser

sub GetUserInfo($) {
  my ($userid) = @_;

  return %{$db->getone ('user', "userid='$userid'", ['name', 'email'])};
}    # GetUserInfo

sub GetUserOptions($) {
  my ($userid) = @_;

  my $table     = 'useropts';
  my $condition = "userid='$userid'";

  $db->find ($table, $condition);

  my %useropts;

  while (my $rec = $db->getnext) {
    $useropts{$rec->{name}} = $rec->{value};
  }    # while

  return %useropts;
}    # GetUserOptions

sub Login($$) {
  my ($userid, $password) = @_;

  $password = Encrypt ($password, $userid);

  # Check if user exists
  my $dbpassword = UserExists ($userid);

  # Return -1 if user doesn't exist
  return -1 unless $dbpassword;

  # Return -2 if password does not match
  if ($password eq $dbpassword) {
    SetContext ($userid);
    return 0;
  } else {
    return -2;
  }    # if
}    # Login

sub Nulllist($;$$) {

  # Nulllist will simply discard the message.
  my ($sender, $sequence, $hit_count) = @_;

  RecordHit (
    userid    => $userid,
    type      => 'null',
    sequence  => $sequence,
    hit_count => ++$hit_count,
  ) if $sequence;

  # Discard Message
  Logmsg (
    userid  => $userid,
    type    => 'nulllist',
    sender  => $sender,
    message => 'Discarded message'
  );

  return;
}    # Nulllist

sub OnBlacklist($;$) {
  my ($sender, $update) = @_;

  return CheckOnList2 ('black', $sender, $update);
}    # OnBlacklist

sub OnNulllist($;$) {
  my ($sender, $update) = @_;

  return CheckOnList2 ('null', $sender, $update);
}    # CheckOnNulllist

sub OnWhitelist($;$$) {
  my ($sender, $userid, $update) = @_;

  SetContext ($userid) if $userid;

  return CheckOnList2 ('white', $sender, $update);
}    # OnWhitelist

sub OptimizeDB() {
  my @tables = qw(email list log user useropts);

  my ($err, $msg) = $db->lock ('read', \@tables);

  croak "Unable to lock table - $msg" if $err;

  ($err, $msg) = $db->check (\@tables);

  croak 'Unable to check tables ' . $msg if $err;

  ($err, $msg) = $db->optimize (\@tables);

  croak 'Unable to optimize tables ' . $msg if $err;

  return $db->unlock ();
}    # OptimizeDB

sub _parse_header_line {
  my ($info, $line) = @_;

  if ($line =~ /^received:\s*(.*)/i) {
    push @{$info->{received_headers}}, $1;
    unless ($info->{client_ip}) {
      if ($1 =~ /\[(\d{1,3}(?:\.\d{1,3}){3})\]/) {
        $info->{client_ip} = $1;
      } elsif ($1 =~ /\[([0-9a-fA-F:]+)\]/) {
        $info->{client_ip} = $1;
      } elsif ($1 =~ /\b(\d{1,3}(?:\.\d{1,3}){3})\b/) {
        $info->{client_ip} = $1;
      }
    }
  } elsif ($line =~ /^from: (.*)/i) {
    $info->{sender_long} = $info->{sender} = $1;

    if ($info->{sender} =~ /<(\S*)@(\S*)>/) {
      $info->{sender} = lc ("$1\@$2");
    } elsif ($info->{sender} =~ /(\S*)@(\S*)\ /) {
      $info->{sender} = lc ("$1\@$2");
    } elsif ($info->{sender} =~ /(\S*)@(\S*)/) {
      $info->{sender} = lc ("$1\@$2");
    }    # if
  } elsif ($line =~ /^subject: (.*)/i) {
    my $subject = '';
    for my $part (decode_mimewords ($1)) {
      my ($text, $charset) = @$part;
      if ($charset) {
        eval {$text = decode ($charset, $text)};
      }
      $subject .= $text;
    } ## end for my $part (decode_mimewords...)
    $info->{subject} = $subject;
  } elsif ($line =~ /^reply-to: (.*)/i) {
    $info->{reply_to} = $1;

    if ($info->{reply_to} =~ /<(\S*)@(\S*)>/) {
      $info->{reply_to} = lc ("$1\@$2");
    } elsif ($info->{reply_to} =~ /(\S*)@(\S*)\ /) {
      $info->{reply_to} = lc ("$1\@$2");
    } elsif ($info->{reply_to} =~ /(\S*)@(\S*)/) {
      $info->{reply_to} = lc ("$1\@$2");
    }    # if
  } elsif ($line =~ /^to:\s*(.*)/i) {
    $info->{to_raw} = $1;
    $info->{to}     = $1;

    if ($info->{to} =~ /<(\S*)@(\S*)>/) {
      $info->{to} = lc ("$1\@$2");
    } elsif ($info->{to} =~ /(\S*)@(\S*)\ /) {
      $info->{to} = lc ("$1\@$2");
    } elsif ($info->{to} =~ /(\S*)@(\S*)/) {
      $info->{to} = lc ("$1\@$2");
    }    # if
  } elsif ($line =~ /^cc:\s*(.*)/i) {
    $info->{cc_raw} = $1;
  } elsif ($line =~ /^return-path:\s*(.*)/i) {
    $info->{return_path} = $1;
    $info->{return_path} =~ s/^\s+|\s+$//g;
  } elsif ($line =~ /^dkim-signature:\s*(.*)/i) {
    my $sig = $1;
    if ($sig =~ /\bd=([\w.-]+)/i) {
      push @{$info->{dkim_domains}}, lc($1);
    }
  } elsif ($line =~ /^in-reply-to:\s*(.*)/i) {
    $info->{in_reply_to} = $1;
    $info->{in_reply_to} =~ s/^\s+|\s+$//g;
  } elsif ($line =~ /^references:\s*(.*)/i) {
    $info->{references} = $1;
    $info->{references} =~ s/^\s+|\s+$//g;
  } elsif ($line =~ /^x-reachout-id:\s*(.*)/i) {
    $info->{x_reachout_id} = $1;
    $info->{x_reachout_id} =~ s/^\s+|\s+$//g;
  } elsif ($line =~ /^x-fdb-ref:\s*(.*)/i) {
    $info->{x_fdb_ref} = $1;
    $info->{x_fdb_ref} =~ s/^\s+|\s+$//g;
  }    # if

  return;
}    # _parse_header_line

sub ReadMsg($;$) {
  my ($input, $single_message) = @_;

  my (%msgInfo, @data, $envelope_sender);

  # Reads an email message file from $input. Returns sender, subject, date and
  # data, which is a copy of the entire message. Find first message's "From "
  # line indicating start of message.
  unless ($single_message) {
    while (<$input>) {
      chomp;
      if (/^From\s+\S+\s+\S+/) {
        if (/From (\S*)/) {
          $msgInfo{sender_long} = $envelope_sender = $1;
        }    # if
        push @data, $_;
        last;
      } ## end if (/^From\s+\S+\s+\S+/)
    }    # while

    # If we hit eof here then the message was garbled. Return indication of this
    return if eof ($input);
  } else {

    # Single message mode: Check for optional From line at start
    my $pos  = tell ($input);
    my $line = <$input>;
    if (defined $line && $line =~ /^From\s+(\S+)\s+\S+/) {
      chomp $line;
      $msgInfo{sender_long} = $envelope_sender = $1;
      push @data, $line;
    } elsif (defined $line) {

      # Not a From line, rewind
      seek ($input, $pos, 0);
    }
  }    # unless

  my $header = '';
  binmode $input;

  while (<$input>) {
    chomp;
    chop if /\r$/;

    push @data, $_;

    # Blank line indicates start of message body
    last if ($_ eq '' || $_ eq "\r");

    # Heuristic: If line doesn't start with whitespace (continuation)
    # and doesn't look like a header (Key: Value), assume it's body.
    if (!/^\s/ && !/^[\w-]+:/) {
      push @data, $_;    # Push back to data as it will be part of body

# We need to unshift this line back to input or handle it so the body reader gets it.
# However, ReadMsg reads into @data then @body.
# Actually, the loop pushes to @data.
# If we break here, the next loop reads body.
# But we just consumed a line that is part of the body.
# We need to seek back? No, file handle is sequential.
# We can just simulate the 'seek back' logic or special handling.
# Wait, the original code pushes to @data.
# If we 'last', we go to processing headers.
# Then we enter body loop.
# The body loop reads <$input>. We effectively "ate" one line of body.
# We should put it back.

      seek ($input, -length ($_) - 1, 1)
        ;    # Seek back (assuming $_ has chomp/chop handled?)
             # Actually $_ has been chomped.
             # This seek logic is tricky because of chomp.
       # Easier approach: Since we are in the header loop, we haven't parsed this line as header yet.
       # We just need to stop.
       # But careful, we already did 'push @data, $_'.
       # The body reading loop does 'while (<$input>)'.
       # If we rely on the file handle, we must seek back.

      # Let's look at existing seek logic at end of ReadMsg.
      # "seek ($input, -length () - 1, 1) if !eof $input;"

 # Standard ReadMsg doesn't seek back for the blank line.
 # If detecting body, we should probably seek back so the body loop picks it up?
 # OR, since @data collects the raw message, we just leave it in @data,
 # but we MUST NOT add it to $header.

      last;
    } ## end if (!/^\s/ && !/^[\w-]+:/)

    if (/^\s/ && $header) {
      s/^\s+/ /;
      $header .= $_;
    } else {
      _parse_header_line (\%msgInfo, $header) if $header;
      $header = $_;
    }    # if
  }    # while

  _parse_header_line (\%msgInfo, $header) if $header;

  my @body;

  # Read message body
  while (<$input>) {
    chomp;

    last if (!$single_message && /^From\s+\S+\s+\S+/);

    push @body, $_;
  }    # while

  # Set file pointer back by length of the line just read
  seek ($input, -length () - 1, 1) if !eof $input;

  push @data, @body;

  # Sanitize email addresses
  $envelope_sender =~ s/[<>"']//g if $envelope_sender;

  $msgInfo{sender} =~ s/[<>"']//g if $msgInfo{sender};

  if ($msgInfo{reply_to}) {
    $msgInfo{reply_to} =~ s/[<>"']//g;
  }    # if

  # Determine best addresses
  $msgInfo{sender}   = $envelope_sender unless $msgInfo{sender};
  $msgInfo{reply_to} = $msgInfo{sender} unless $msgInfo{reply_to};

  $msgInfo{subject} ||= '<Unspecified>';

  $msgInfo{data} = join "\n", @data;

  return %msgInfo;
}    # ReadMsg

sub CheckSPF($$$) {
  my ($client_ip, $envelope_sender, $domain) = @_;

  return 'none' unless $client_ip && ($envelope_sender || $domain);

  my $identity = $envelope_sender || ("postmaster@" . $domain);

  my $res = eval {
    require Mail::SPF;
    my $spf_server = Mail::SPF::Server->new();
    my $request    = Mail::SPF::Request->new(
      scope      => 'mfrom',
      identity   => $identity,
      ip_address => $client_ip,
    );
    my $result = $spf_server->process($request);
    return lc($result->code);
  };

  return $@ ? 'error' : ($res // 'none');
}    # CheckSPF

sub CheckDKIM($) {
  my ($msg_data) = @_;

  return wantarray ? ('none', undef) : 'none' unless defined $msg_data && length($msg_data) > 0;

  # Check for local trusted Authentication-Results header first
  if ($msg_data =~ /^Authentication-Results:\s*.*?\bdkim=(pass|fail|neutral|none)\b.*?\bheader\.d=([\w.-]+)/mi) {
    my $ar_status = lc($1);
    my $ar_domain = lc($2);
    if ($ar_status eq 'pass') {
      return wantarray ? ('pass', $ar_domain) : 'pass';
    }
  }

  # Ensure CRLF line endings for Mail::DKIM::Verifier
  my $data_crlf = $msg_data;
  $data_crlf =~ s/\r?\n/\r\n/g;

  my ($result_code, $sig_domain) = eval {
    require Mail::DKIM::Verifier;
    my $dkim = Mail::DKIM::Verifier->new();
    $dkim->PRINT($data_crlf);
    $dkim->CLOSE();
    my $res = lc($dkim->result // 'none');
    my $dom;
    if (my $sig = $dkim->signature) {
      $dom = lc($sig->domain // '');
    }
    return ($res, $dom);
  };

  my $status = $@ ? 'error' : ($result_code // 'none');
  return wantarray ? ($status, $sig_domain) : $status;
}    # CheckDKIM

sub CheckDMARC($$$$$$) {
  my ($from_domain, $spf_status, $spf_domain, $dkim_status, $dkim_domain, $client_ip) = @_;

  return 'none' unless $from_domain;

  my $res = eval {
    require Mail::DMARC::PurePerl;
    my $dmarc = Mail::DMARC::PurePerl->new();
    $dmarc->source_ip($client_ip) if $client_ip;
    $dmarc->header_from($from_domain);

    my ($mfrom_domain) = ($spf_domain // '') =~ /@?([^@]+)$/;
    $mfrom_domain ||= $from_domain;

    if ($spf_status) {
      $dmarc->spf([
        {
          scope  => 'mfrom',
          domain => $mfrom_domain,
          result => lc($spf_status),
        }
      ]);
    }

    if ($dkim_status && $dkim_domain) {
      $dmarc->dkim([
        {
          domain => $dkim_domain,
          result => lc($dkim_status),
        }
      ]);
    }

    my $result = $dmarc->validate();
    return lc($result->result // 'none');
  };

  return $@ ? 'error' : ($res // 'none');
}    # CheckDMARC

sub RecordHit(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'type', 'sequence'], \%rec);

  my $table = 'list';
  my $condition =
    "userid='$rec{userid}' and type='$rec{type}' and sequence='$rec{sequence}'";

  # We don't need these fields in %rec as we are not updating them
  delete $rec{sequence};
  delete $rec{type};
  delete $rec{userid};

  # We are, however, updating last_hit
  $rec{last_hit} = UnixDatetime2SQLDatetime (scalar (localtime));

  return $db->modify ($table, $condition, %rec);
}    # RecordHit

our @FREE_DOMAINS = qw(
    gmail.com yahoo.com hotmail.com outlook.com aol.com icloud.com
    me.com mac.com protonmail.com proton.me live.com msn.com
    comcast.net sbcglobal.net att.net verizon.net cox.net
    google.com ymail.com defaria.com
);

our %FREE_DOMAINS = map { $_ => 1 } @FREE_DOMAINS;

our @PROTECTED_DOMAINS = (
    @FREE_DOMAINS,
    qw(
      mailgun.org sendgrid.net amazonses.com mailchimp.com
      constantcontact.com postmarkapp.com sparkpostmail.com
    )
);

sub GetBaseDomain($) {
  my ($dom) = @_;
  return '' unless $dom;
  $dom = lc $dom;
  $dom =~ s/^\.+//;
  $dom =~ s/\s+//g;

  # Handle two-level ccTLDs (e.g. example.co.uk)
  if ($dom =~ /([^.]+\.(?:co|com|org|net|edu|gov)\.[a-z]{2})$/i) {
    return $1;
  } elsif ($dom =~ /([^.]+\.[^.]+)$/) {
    return $1;
  }
  return $dom;
}    # GetBaseDomain

sub IsProtectedDomain($) {
  my ($dom) = @_;
  return wantarray ? (0, undef) : 0 unless $dom;
  $dom = lc $dom;
  $dom =~ s/^[\.\@]+//;
  $dom =~ s/\s+//g;

  for my $prot (@PROTECTED_DOMAINS) {
    if ($dom eq $prot || $dom =~ /\.\Q$prot\E$/) {
      return wantarray ? (1, $prot) : 1;
    }
  }
  return wantarray ? (0, undef) : 0;
}    # IsProtectedDomain

sub IsFreeDomain($) {
  my ($dom) = @_;
  return wantarray ? (0, undef) : 0 unless $dom;
  $dom = lc $dom;
  $dom =~ s/^[\.\@]+//;
  $dom =~ s/\s+//g;

  if ($FREE_DOMAINS{$dom}) {
    return wantarray ? (1, $dom) : 1;
  }
  for my $free (@FREE_DOMAINS) {
    if ($dom =~ /\.\Q$free\E$/) {
      return wantarray ? (1, $free) : 1;
    }
  }
  return IsProtectedDomain ($dom);
}    # IsFreeDomain

sub TriggerPostfixDomainBlock($;$) {
  my ($domain, $action) = @_;
  return wantarray ? (-1, 'No domain specified') : 0 unless $domain;

  $domain = lc $domain;
  $domain =~ s/^[\.\@]+//;
  $domain =~ s/\s+//g;

  my ($is_free, $free_match) = IsFreeDomain ($domain);
  if ($is_free) {
    my $skip_msg = "MTA block skipped: '$domain' is a protected public/shared provider ($free_match)";
    return wantarray ? (-1, $skip_msg) : 0;
  }

  if ($ENV{MAPS_TEST_NO_POSTFIX}) {
    my $test_msg = "MTA domain block simulated in test mode for '$domain'";
    return wantarray ? (0, $test_msg) : 1;
  }

  $action ||= 'REJECT Blacklisted recruiter domain';

  my $worker = '/usr/local/sbin/postfix-worker.pl';
  if (!-x $worker && -x "$FindBin::Bin/../postfix-worker.pl") {
    $worker = "$FindBin::Bin/../postfix-worker.pl";
  } elsif (!-x $worker && -x '/opt/clearscm/maps/postfix-worker.pl') {
    $worker = '/opt/clearscm/maps/postfix-worker.pl';
  }

  my @cmd = ('sudo', '-n', $worker, "--action=$action");
  push @cmd, "--access-file=$ENV{MAPS_POSTFIX_ACCESS_FILE}" if $ENV{MAPS_POSTFIX_ACCESS_FILE};
  push @cmd, "--postmap=$ENV{MAPS_POSTMAP_BIN}"             if $ENV{MAPS_POSTMAP_BIN};
  push @cmd, $domain;

  my $rc = system (@cmd);
  if ($rc == 0) {
    my $ok_msg = "MTA domain block applied in Postfix for '$domain'";
    return wantarray ? (0, $ok_msg) : 1;
  } else {
    my $err_msg = "Failed to apply Postfix MTA block for '$domain' (exit code $rc)";
    return wantarray ? ($rc, $err_msg) : 0;
  }
}    # TriggerPostfixDomainBlock

sub check_and_escalate_recruiter_domain {
  my ($dbh_arg, $sender, $threshold, $target_userid);

  if (@_ >= 2 && !ref ($_[0]) && defined ($_[0]) && $_[0] =~ /^(dbh|sender|domain|threshold|userid)$/) {
    my %p = @_;
    $dbh_arg       = $p{dbh};
    $sender        = $p{sender} // $p{domain};
    $threshold     = $p{threshold};
    $target_userid = $p{userid};
  } else {
    ($dbh_arg, $sender, $threshold, $target_userid) = @_;
  }

  my $raw_dbh;
  if (defined $dbh_arg && eval { $dbh_arg->isa ('MyDB') }) {
    $raw_dbh = $dbh_arg->{db};
  } elsif (defined $dbh_arg && ref ($dbh_arg)) {
    $raw_dbh = $dbh_arg;
  } else {
    $raw_dbh = $db->{db};
  }

  $threshold     //= $ENV{MAPS_RECRUITER_THRESHOLD} || 2;
  $target_userid ||= $userid || $ENV{MAPS_USERNAME} || $ENV{USER} || 'andrew';
  if (!UserExists ($target_userid) && UserExists ('andrew')) {
    $target_userid = 'andrew';
  }

  return wantarray ? (0, 'Missing sender or domain') : 0
    unless defined $sender && $sender ne '';

  my $domain = lc ($sender);
  $domain =~ s/^\s+|\s+$//g;
  if ($domain =~ /\@([^@\s]+)$/) {
    $domain = $1;
  }
  $domain =~ s/^[\.\@]+//;

  return wantarray ? (0, 'Invalid domain') : 0 unless $domain ne '';

  # 1. Safeguard: Public / Shared Email Provider Exclusion List (%FREE_DOMAINS)
  my ($is_free, $free_match) = IsFreeDomain ($domain);
  if ($is_free) {
    return wantarray
      ? (0, "Skipped public/shared email provider '$domain' ($free_match)")
      : 0;
  }

  # 2. Safeguard: Whitelist Precedence
  my $w_sth = $raw_dbh->prepare (
    "SELECT pattern, domain, comment FROM list WHERE userid = ? AND type = 'white' AND LOWER(domain) = ?"
  );
  $w_sth->execute ($target_userid, $domain);
  my @white_conflicts;
  while (my $w_row = $w_sth->fetchrow_hashref) {
    my $w_rule = ($w_row->{pattern} // '') . '@' . ($w_row->{domain} // $domain);
    push @white_conflicts, $w_rule;
  }
  $w_sth->finish;

  if (!@white_conflicts) {
    my ($w_status, $w_rec) = OnWhitelist ("\@$domain", $target_userid, 0);
    if ($w_status && $w_rec) {
      push @white_conflicts, ($w_rec->{pattern} // '') . '@' . ($w_rec->{domain} // '');
    }
  }

  if (@white_conflicts) {
    my $conflict_str = join (', ', @white_conflicts);
    return wantarray
      ? (0, "Skipped '$domain' due to active whitelist rule(s): $conflict_str")
      : 0;
  }

  # 3. Query blacklist rows for this domain
  my $b_sth = $raw_dbh->prepare (
    "SELECT sequence, pattern, domain, comment, hit_count, last_hit, retention "
    . "FROM list WHERE userid = ? AND type = 'black' AND LOWER(domain) = ? ORDER BY sequence"
  );
  $b_sth->execute ($target_userid, $domain);

  my @all_domain_rows;
  my %distinct_recruiter_patterns;
  my $existing_domain_row;

  while (my $row = $b_sth->fetchrow_hashref) {
    push @all_domain_rows, $row;
    my $pat = $row->{pattern} // '';
    $pat =~ s/^\s+|\s+$//g;
    my $comm = $row->{comment} // '';

    if ($pat eq '') {
      $existing_domain_row ||= $row;
    } elsif ($comm =~ /recruiter/i) {
      $distinct_recruiter_patterns{lc ($pat)} = 1;
    }
  }
  $b_sth->finish;

  my $strike_count = scalar (keys %distinct_recruiter_patterns);
  if ($strike_count < $threshold) {
    return wantarray
      ? (0, "Domain '$domain' has $strike_count recruiter strike(s) (threshold: $threshold)")
      : 0;
  }

  # 4. Promote domain to whole-domain block & consolidate individual entries in a DB transaction
  my $consolidated_comment = "recruiter - consolidated domain block ($strike_count strikes)";
  my $total_hits           = 0;
  my $latest_hit           = '';
  my @removed_addresses;

  for my $r (@all_domain_rows) {
    $total_hits += ($r->{hit_count} || 0);
    if (($r->{last_hit} // '') gt $latest_hit) {
      $latest_hit = $r->{last_hit};
    }
    my $p = $r->{pattern} // '';
    $p =~ s/^\s+|\s+$//g;
    if ($p ne '') {
      push @removed_addresses, lc ("$p\@$domain");
    }
  }
  $latest_hit ||= UnixDatetime2SQLDatetime (scalar (localtime));

  my $orig_autocommit = $raw_dbh->{AutoCommit};
  eval {
    $raw_dbh->{AutoCommit} = 0 if $orig_autocommit;

    if ($existing_domain_row) {
      my $upd_sth = $raw_dbh->prepare (
        "UPDATE list SET comment = ?, hit_count = ?, last_hit = ? "
        . "WHERE userid = ? AND type = 'black' AND sequence = ?"
      );
      $upd_sth->execute (
        $consolidated_comment,
        $total_hits,
        $latest_hit,
        $target_userid,
        $existing_domain_row->{sequence}
      );
      $upd_sth->finish;
    } else {
      my $seq_sth = $raw_dbh->prepare (
        "SELECT COALESCE(MAX(sequence), 0) + 1 FROM list WHERE userid = ? AND type = 'black'"
      );
      $seq_sth->execute ($target_userid);
      my ($next_seq) = $seq_sth->fetchrow_array;
      $seq_sth->finish;
      $next_seq ||= 1;

      my $ins_sth = $raw_dbh->prepare (
        "INSERT INTO list (userid, type, pattern, domain, comment, sequence, hit_count, last_hit, retention) "
        . "VALUES (?, 'black', NULL, ?, ?, ?, ?, ?, NULL)"
      );
      $ins_sth->execute (
        $target_userid,
        $domain,
        $consolidated_comment,
        $next_seq,
        $total_hits,
        $latest_hit
      );
      $ins_sth->finish;
    }

    my $del_sth = $raw_dbh->prepare (
      "DELETE FROM list WHERE userid = ? AND type = 'black' AND LOWER(domain) = ? "
      . "AND pattern IS NOT NULL AND pattern != ''"
    );
    $del_sth->execute ($target_userid, $domain);
    $del_sth->finish;

    $raw_dbh->commit () if $orig_autocommit;
  };
  my $tx_err = $@;
  if ($orig_autocommit) {
    eval { $raw_dbh->rollback () } if $tx_err;
    $raw_dbh->{AutoCommit} = 1;
  }

  if ($tx_err) {
    return wantarray ? (-1, "Database transaction failed for '$domain': $tx_err") : 0;
  }

  # Resequence blacklist if running on primary MAPS DB handle
  if ($raw_dbh eq $db->{db}) {
    ResequenceList (
      userid => $target_userid,
      type   => 'black',
    );
    DeleteEmail (
      userid => $target_userid,
      sender => "\@$domain",
    );
  }

  # 5. Queue/trigger Postfix sender_access update
  my ($mta_rc, $mta_msg) = TriggerPostfixDomainBlock ($domain, 'REJECT Blacklisted recruiter domain');

  # 6. Audit Log
  if ($raw_dbh eq $db->{db}) {
    Info (
      userid  => $target_userid,
      message => "Escalated recruiter domain \@$domain to whole-domain block ($strike_count strikes; removed "
        . scalar (@removed_addresses) . " addresses: " . join (', ', @removed_addresses) . ")",
    );
  }

  my $summary_msg = "Escalated \@$domain to whole-domain block ($strike_count strikes)";
  my %details = (
    domain            => $domain,
    strikes           => $strike_count,
    comment           => $consolidated_comment,
    removed_addresses => \@removed_addresses,
    mta_rc            => $mta_rc,
    mta_status        => $mta_msg,
  );

  return wantarray ? (1, $summary_msg, \%details) : 1;
}    # check_and_escalate_recruiter_domain

sub CheckAndEscalateRecruiterDomain {
  goto &check_and_escalate_recruiter_domain;
}    # CheckAndEscalateRecruiterDomain

sub ExtractPhishingDetails($) {
  my ($msg_data) = @_;

  my %details = (
    envelope_sender  => '',
    envelope_domain  => '',
    dkim_domain      => '',
    from_domain      => '',
    from_display     => '',
    originating_ip   => '',
    brand            => '',
    message_id       => '',
    offending_domain => '',
    is_protected     => 0,
    protected_match  => '',
  );

  return \%details unless defined $msg_data && length ($msg_data) > 0;

  # 1. Primary: Return-Path
  if ($msg_data =~ /^Return-Path:\s*<([^>]+)>/im || $msg_data =~ /^Return-Path:\s*(\S+)/im) {
    my $rp = $1;
    $rp =~ s/[<>]//g;
    $details{envelope_sender} = $rp;
    if ($rp =~ /@([^@]+)$/) {
      $details{envelope_domain} = lc ($1);
    }
  }

  # 2. Secondary: Authentication-Results or DKIM-Signature
  if ($msg_data =~ /^Authentication-Results:.*?\bheader\.d=([\w.-]+)/im) {
    $details{dkim_domain} = lc ($1);
  } elsif ($msg_data =~ /^DKIM-Signature:.*?\bd=([\w.-]+)/ims) {
    $details{dkim_domain} = lc ($1);
  }

  # 3. Tertiary: From header
  if ($msg_data =~ /^From:\s*(.+)$/im) {
    my $from_line = $1;
    if ($from_line =~ /^"?(.*?)"?\s*<([^>]+)>/) {
      $details{from_display} = $1;
      my $from_addr = $2;
      if ($from_addr =~ /@([^@]+)$/) {
        $details{from_domain} = lc ($1);
      }
    } elsif ($from_line =~ /([^\s@]+@[^\s@]+)/) {
      my $from_addr = $1;
      if ($from_addr =~ /@([^@]+)$/) {
        $details{from_domain} = lc ($1);
      }
      $details{from_display} = '';
    }
  }

  # 4. Originating IP and Host from Received headers
  my @received = ($msg_data =~ /^Received:\s*(.*?)(?=\n[^\t\s]|\z)/gms);
  for my $rec (reverse @received) {
    if ($rec =~ /\[(\d{1,3}(?:\.\d{1,3}){3})\]/) {
      my $ip = $1;
      unless ($ip =~ /^(?:127\.|10\.|192\.168\.|172\.(?:1[6-9]|2[0-9]|3[01])\.)/) {
        $details{originating_ip} = $ip;
        last;
      }
    }
  }
  if (!$details{originating_ip}) {
    for my $rec (@received) {
      if ($rec =~ /\[(\d{1,3}(?:\.\d{1,3}){3})\]/) {
        $details{originating_ip} = $1;
        last;
      }
    }
  }

  # Message-ID
  if ($msg_data =~ /^Message-ID:\s*<([^>]+)>/im) {
    $details{message_id} = $1;
  }

  # Subject
  my $subject = '';
  if ($msg_data =~ /^Subject:\s*(.+)$/im) {
    $subject = $1;
  }

  # Brand Extraction
  my $brand_cand = $details{from_display};
  if ($brand_cand) {
    $brand_cand =~ s/^(?:From:\s*|["']|["']\s*$)//gi;
    $brand_cand =~ s/\s*(?:Support|Security|Team|Alert|Notice|Service|Desk|Center|Update|Notification|Billing|Account).*$//i;
    $brand_cand =~ s/^\s+|\s+$//g;
    unless ($brand_cand =~ /@/ || $brand_cand =~ /\.[a-z]{2,}/i) {
      $details{brand} = $brand_cand if length ($brand_cand) >= 2;
    }
  }
  if (!$details{brand} && $subject =~ /\b(Tastytrade|PayPal|IRS|Amazon|Microsoft|Google|Apple|Bank of America|Chase|Wells Fargo)\b/i) {
    $details{brand} = $1;
  }

  # Offending Domain Determination Hierarchy:
  # Return-Path > DKIM > From
  my $selected_domain = $details{envelope_domain} || $details{dkim_domain} || $details{from_domain} || '';
  my $base_domain     = GetBaseDomain ($selected_domain);

  my ($base_protected, $base_prot_name) = IsProtectedDomain ($base_domain);
  my ($sel_protected,  $sel_prot_name)  = IsProtectedDomain ($selected_domain);

  if ($base_protected || $sel_protected) {
    $details{is_protected}     = 1;
    $details{protected_match}  = $base_prot_name || $sel_prot_name;
    $details{offending_domain} = $selected_domain;
  } else {
    $details{is_protected}     = 0;
    $details{offending_domain} = $selected_domain;
  }

  return \%details;
}    # ExtractPhishingDetails

sub ReportPhishing(%) {
  my (%params) = @_;

  CheckParms (['userid', 'sender'], \%params);

  my ($user, $domain) = $params{sender} =~ /([^@]+)\@([^@]+)/;
  $domain = lc $domain if $domain;

  if (!$domain) {
    if ($params{sender} =~ /^\@([^@]+)/) {
      $domain = lc $1;
    } else {
      return -1, "Invalid sender address", {};
    }
  } ## end if (!$domain)

  my %stats = (
    processed       => 0,
    nulllist_status => '',
    dispatch_status => '',
    mta_status      => '',
  );

  # Check Whitelist
  my ($w_status, $w_rec) = OnWhitelist ($params{sender}, $params{userid}, 0);
  if ($w_status) {
    return -1, "Sender is whitelisted, ignoring phishing report", \%stats;
  }

  # Fetch messages data for this sender
  my $table     = 'email';
  my $condition = "userid='$params{userid}' and sender='$params{sender}'";
  my $fields    = ['data'];
  my $messages  = $db->get ($table, $condition, $fields);

  if (!$messages || @$messages == 0) {
    return -1, "No messages found for this sender", \%stats;
  }

  $stats{processed} = scalar (@$messages);

  # Extract true envelope domain, originating IP, brand, and check guardrails
  my $raw_first_msg    = $messages->[0]->{data} || '';
  my $phish_info       = ExtractPhishingDetails ($raw_first_msg);
  my $offending_domain = $phish_info->{offending_domain} || $domain;
  my $originating_ip   = $phish_info->{originating_ip}   || '';
  my $brand            = $phish_info->{brand}            || '';
  my $is_protected     = $phish_info->{is_protected}     || 0;
  my $protected_match  = $phish_info->{protected_match}  || '';

  # Determine target for MAPS Nulllist and Postfix MTA
  if ($is_protected) {
    # If the domain is protected (e.g. gmail.com, outlook.com), DO NOT block entire domain in Postfix or MAPS Nulllist!
    # Instead, block the specific sender address in MAPS
    $stats{mta_status} = "MTA block skipped: '$offending_domain' is protected infrastructure ($protected_match)";

    # Check if exact sender is already on Nulllist
    my ($f_err, $f_msg) = FindList (
      userid => $params{userid},
      type   => 'null',
      sender => $params{sender},
    );
    my $n_rec = ($f_err == 0) ? $db->getnext : undef;
    if ($n_rec) {
      my $today       = substr (DateUtils::Today2SQLDatetime (), 0, 10);
      my $new_comment = $n_rec->{comment} || '';
      if ($new_comment !~ /Additional phishing batch reported/) {
        $new_comment .= "Additional phishing batch reported - $today.";
      }
      UpdateList (
        userid    => $params{userid},
        type      => 'null',
        sequence  => $n_rec->{sequence},
        pattern   => $n_rec->{pattern},
        domain    => $n_rec->{domain},
        comment   => $new_comment,
        hit_count => $n_rec->{hit_count} + 1,
      );
      $stats{nulllist_status} = "Updated existing sender rule (protected provider)";
    } else {
      Add2Nulllist (
        userid  => $params{userid},
        sender  => $params{sender},
        comment => "Phishing attempt via $protected_match"
      );
      $stats{nulllist_status} = "Added sender to Nulllist (protected provider)";
    }
  } else {
    # Non-protected offending domain: block in MAPS Nulllist
    my ($f_err, $f_msg) = FindList (
      userid => $params{userid},
      type   => 'null',
      sender => "\@$offending_domain",
    );
    my $n_rec = ($f_err == 0) ? $db->getnext : undef;
    if ($n_rec) {
      my $today       = substr (DateUtils::Today2SQLDatetime (), 0, 10);
      my $new_comment = $n_rec->{comment} || '';
      if ($new_comment !~ /Additional phishing batch reported/) {
        $new_comment .= "Additional phishing batch reported - $today.";
      }
      UpdateList (
        userid    => $params{userid},
        type      => 'null',
        sequence  => $n_rec->{sequence},
        pattern   => $n_rec->{pattern},
        domain    => $n_rec->{domain},
        comment   => $new_comment,
        hit_count => $n_rec->{hit_count} + 1,
      );
      $stats{nulllist_status} = 'Updated existing entry';
    } else {
      Add2Nulllist (
        userid  => $params{userid},
        sender  => "\@$offending_domain",
        comment => 'Phishing attempt'
      );
      $stats{nulllist_status} = 'Added new entry';
    }

    # Execute direct Postfix MTA domain block
    my $mta_rc = system ('sudo', '/usr/local/sbin/postfix-worker.pl', $offending_domain);
    if ($mta_rc == 0) {
      $stats{mta_status} = "MTA domain block applied in Postfix for '$offending_domain'";
    } else {
      $stats{mta_status} = "Failed to apply Postfix MTA block (exit code $mta_rc)";
    }
  }

  $stats{domain}         = $offending_domain;
  $stats{originating_ip} = $originating_ip;
  $stats{brand}          = $brand;

  # External Reporting
  my @default_reports = qw(
    reportphishing@apwg.org
    phishing@irs.gov
    checkphish@netcraft.com
    abuse@outlook.com
    google-cloud-compliance@google.com
  );
  my @whois_reports = ();

  # For protected domains (e.g. gmail.com, outlook.com), do not query registrar WHOIS!
  # Instead, report to provider's designated abuse contact and clearinghouses.
  if ($is_protected) {
    if ($offending_domain =~ /gmail\.com|google\.com/i) {
      push @whois_reports, 'abuse@gmail.com';
    } elsif ($offending_domain =~ /outlook\.com|hotmail\.com|live\.com|office365\.com/i) {
      push @whois_reports, 'abuse@outlook.com';
    } elsif ($offending_domain =~ /yahoo\.com|ymail\.com/i) {
      push @whois_reports, 'abuse@yahoo.com';
    }
  } else {
    # Extract abuse from whois for the offending domain's registrable base domain
    my $whois_domain = GetBaseDomain ($offending_domain) || $offending_domain;
    my @whois_lines  = `timeout 5 whois $whois_domain 2>/dev/null`;

    for (@whois_lines) {
      if (/abuse/i) {
        while (/([a-zA-Z0-9._%+-]+\@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})/g) {
          push @whois_reports, lc ($1);
        }
      }
    }

    # Also query WHOIS for originating IP if available
    if ($originating_ip && $originating_ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/) {
      my @ip_whois = `timeout 5 whois $originating_ip 2>/dev/null`;
      for (@ip_whois) {
        if (/abuse/i) {
          while (/([a-zA-Z0-9._%+-]+\@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})/g) {
            push @whois_reports, lc ($1);
          }
        }
      }
    }
  }

  # De-duplicate whois reports and filter out generic/self/registrar auto-responder bot addresses
  my %unique_whois = map {$_ => 1} @whois_reports;
  delete $unique_whois{'phishingreport@defaria.com'};
  delete $unique_whois{'andrew@defaria.com'};
  # Filter out known registrar dead-end auto-responders (e.g. MarkMonitor, CSC)
  for (keys %unique_whois) {
    if (/markmonitor\.com$/i || /cscglobal\.com$/i || /whois-webform/i || /domainabuse/i) {
      delete $unique_whois{$_};
    }
  }
  @whois_reports = sort keys %unique_whois;

  my $to_addresses;
  my $cc_addresses;

  if (@whois_reports) {
    $to_addresses = join (', ', @whois_reports);
    $cc_addresses = join (', ', @default_reports);
  } else {
    $to_addresses = join (', ', @default_reports);
  }

  $stats{whois_emails}  = join (', ', @whois_reports);
  $stats{dispatch_list} = $to_addresses;
  $stats{dispatch_list} .= " (Cc: $cc_addresses)" if $cc_addresses;

  # Read SMTP creds and CC preference
  my $smtp_user = '';
  my $smtp_pass = '';
  my $cc_admin  = 0; # Default OFF, togglable via etc/mail.creds
  use File::Basename 'dirname';
  if (open my $creds_fh, '<', dirname (__FILE__) . "/../etc/mail.creds") {
    while (<$creds_fh>) {
      chomp;
      if (/^username:\s*(.+)$/)               {$smtp_user = $1;}
      if (/^password:\s*(.+)$/)               {$smtp_pass = $1;}
      if (/^cc_admin:\s*(0|false|no|off)/i)   {$cc_admin  = 0;}
      elsif (/^cc_admin:\s*(1|true|yes|on)/i) {$cc_admin  = 1;}
    }
    close $creds_fh;
  }

  my $subject_brand = $brand ? "Brand Impersonation ($brand)" : "Phishing Incident";
  my $subject_ip    = $originating_ip ? " from $originating_ip" : "";
  my $report_subject;
  if ($is_protected) {
    $report_subject = "Phishing Incident Report: $subject_brand via $offending_domain account ($params{sender})";
  } else {
    $report_subject = "Phishing Incident Report: $subject_brand$subject_ip ($offending_domain)";
  }

  my %mime_params = (
    From    => 'PhishingReport@DeFaria.com',
    To      => $to_addresses,
    Subject => $report_subject,
    Type    => "multipart/mixed"
  );
  $mime_params{Cc} = $cc_addresses if $cc_addresses;

  if ($cc_admin) {
    if ($mime_params{Cc}) {
      $mime_params{Cc} .= ', Andrew@DeFaria.com';
    } else {
      $mime_params{Cc} = 'Andrew@DeFaria.com';
    }
    $stats{dispatch_list} .= ', Andrew@DeFaria.com (CC)';
  }

  # Generate email
  my $msg = MIME::Entity->build (%mime_params);

  my $html_body;
  if ($is_protected) {
    $html_body =
"<p>A phishing incident has been detected and reported. Offending sender account: <b>$params{sender}</b> hosted on <b>$offending_domain</b>" .
($originating_ip ? " (Connecting IP: <b>$originating_ip</b>)" : "") .
($brand ? " impersonating <b>$brand</b>" : "") .
".</p>\n" .
"<p>Intact RFC 822 email payload(s) are attached for examination and account suspension.</p>\n";
  } else {
    $html_body =
"<p>A phishing incident has been detected and reported. Offending envelope domain: <b>$offending_domain</b>" .
($originating_ip ? " (Connecting IP: <b>$originating_ip</b>)" : "") .
($brand ? " impersonating <b>$brand</b>" : "") .
".</p>\n" .
"<p>Intact RFC 822 email payload(s) are attached for examination and takedown coordination.</p>\n";
  }
  $html_body .=
"<table border='1' cellpadding='5' cellspacing='0' style='border-collapse: collapse; width: 100%; font-family: Arial, sans-serif;'>\n";
  $html_body .=
"  <tr style='background-color: #f2f2f2;'><th>#</th><th>Subject</th><th>To</th><th>Date</th><th>From</th></tr>\n";

  my $i           = 1;
  my @attachments = ();
  foreach my $msg_rec (@$messages) {
    my $msg_data = $msg_rec->{data};
    my $msg_id   = "msg_$i";

    my $sender    = 'Unknown';
    my $subject   = 'No Subject';
    my $timestamp = 'Unknown Date';
    my $to_addr   = 'Andrew@DeFaria.com';

    if ($msg_data =~ /^From:\s*(.+)$/im) {
      $sender = $1;
      $sender =~ s/</&lt;/g;
      $sender =~ s/>/&gt;/g;
    }
    if ($msg_data =~ /^Subject:\s*(.+)$/im) {
      $subject = $1;
      $subject =~ s/</&lt;/g;
      $subject =~ s/>/&gt;/g;
    }
    if ($msg_data =~ /^Date:\s*(.+)$/im) {
      $timestamp = $1;
      $timestamp =~ s/</&lt;/g;
      $timestamp =~ s/>/&gt;/g;
    }
    if ($msg_data =~ /^To:\s*(.+)$/im) {
      $to_addr = $1;
      $to_addr =~ s/</&lt;/g;
      $to_addr =~ s/>/&gt;/g;
    }
    if ($msg_data =~ /^Message-ID:\s*<([^>]+)>/im) {
      $msg_id = $1;
      $msg_id =~ s/[^\w\.-]/_/g;
    }

    $html_body .=
"  <tr><td>$i</td><td>$subject</td><td>$to_addr</td><td>$timestamp</td><td>$sender</td></tr>\n";

    push @attachments, {
      Type        => "application/octet-stream",
      Filename    => "$msg_id.eml",
      Disposition => "attachment",
      Encoding    => "base64",
      Data        => $msg_data
    };
    $i++;
  }

  $html_body .=
"</table>\n<br><p>Sincerely,<br>\nAndrew DeFaria &lt;Andrew\@DeFaria.com&gt;</p>\n";

  $msg->attach (
    Type => "text/html",
    Data => $html_body
  );

  foreach my $att (@attachments) {
    $msg->attach (%$att);
  }

  # Send email
  my @errors            = ();
  my $suppress_dispatch = $params{no_dispatch} || $params{skip_dispatch} || $ENV{MAPS_TEST_NO_DISPATCH};
  if ($stats{mta_status} && $stats{mta_status} =~ /^Failed/) {
    push @errors, $stats{mta_status};
  }
  if ($suppress_dispatch) {
    $stats{dispatch_status} = "Report generated (dispatch suppressed in test mode)";
  } else {
    my $smtp = Net::SMTP->new ('defaria.com', Port => 587);
    if ($smtp) {
      if ($smtp->starttls ()) {
        if ($smtp_user && $smtp_pass) {
          $smtp->auth ($smtp_user, $smtp_pass);
        }
        $smtp->mail ('PhishingReport@DeFaria.com');

        # Send to all To and Cc recipients
        my @recipients = (@whois_reports, @default_reports);
        if ($cc_admin) {
          push @recipients, 'Andrew@DeFaria.com';
        }

        # De-duplicate recipients for SMTP delivery
        my %unique_recips = map {$_ => 1} @recipients;
        foreach my $recip (keys %unique_recips) {
          $smtp->to ($recip);
        }

        $smtp->data     ();
        $smtp->datasend ($msg->as_string);
        if ($smtp->dataend ()) {
          $stats{dispatch_status} = "Report sent successfully";
        } else {
          $stats{dispatch_status} = "Failed to send phishing report via SMTP: " . ($smtp->message || "Unknown error");
          push @errors, $stats{dispatch_status};
        }
        $smtp->quit ();
      } else {
        $stats{dispatch_status} = "Failed to start TLS: " . ($smtp->message || "Unknown error");
        push @errors, $stats{dispatch_status};
        $smtp->quit ();
      }
    } else {
      $stats{dispatch_status} = "Failed to connect to SMTP relay";
      push @errors, $stats{dispatch_status};
    }
  }


  # Also submit each message payload to SpamCop if enabled
  if (!$suppress_dispatch && (!defined $params{include_spamcop} || $params{include_spamcop})) {
    my $sc_failed = 0;
    foreach my $msg_rec (@$messages) {
      $sc_failed++ unless SubmitToSpamCop ($msg_rec->{data});
    }
    if ($sc_failed) {
      $stats{spamcop_error} = "Failed to submit $sc_failed message(s) to SpamCop";
      push @errors, $stats{spamcop_error};
    } else {
      $stats{dispatch_list} .= ', SpamCop' if $stats{dispatch_list};
    }
  }

  # Cleanup processed messages
  DeleteEmail (
    userid => $params{userid},
    sender => $params{sender}
  );

  if (@errors) {
    my $err_msg = "Problem reporting phishing for $offending_domain:\n" . join ("\n", @errors);
    return -1, $err_msg, \%stats;
  }

  my $status_msg = "Phishing reported successfully for $offending_domain.\n\n";
  $status_msg .= "Messages processed: $stats{processed}\n";
  $status_msg .= "Nulllist: $stats{nulllist_status}\n";
  $status_msg .= "MTA Blocking: $stats{mta_status}\n";
  $status_msg .= "Dispatch: $stats{dispatch_status}\n\n";

  if (@whois_reports) {
    $status_msg .= "WHOIS Abuse Email: $stats{whois_emails}\n";
  } else {
    $status_msg .= "WHOIS Abuse Email: None found\n";
  }

  $status_msg .= "Sent to: $to_addresses\n";
  $status_msg .= "Also CC'd: $cc_addresses\n" if $cc_addresses;

  return 0, $status_msg, \%stats;
}    # ReportPhishing

sub ResequenceList(%) {
  my (%params) = @_;

  CheckParms (['userid', 'type'], \%params);

  # Data checks
  return 1 unless $params{type} =~ /(white|black|null)/;
  return 2 unless UserExists ($params{userid});

  my $table     = 'list';
  my $condition = "userid='$params{userid}' and type ='$params{type}'";

  # Lock the table
  $db->lock ('write', $table);

  # Get all records for $userid and $type
  my $listrecs = $db->get ($table, $condition, '*', 'order by hit_count desc');

  # Delete all of the list entries for this $userid and $type
  my ($count, $msg) = $db->delete ($table, $condition);

  # Now re-add list entries renumbering them
  my $sequence = 1;

  for (@$listrecs) {
    $_->{sequence} = $sequence++;

    my ($err, $msg) = $db->add ($table, %$_);

    croak $msg if $err;
  }    # for

  $db->unlock;

  return 0;
}    # ResequenceList

sub ReturnList(%) {
  my (%params) = @_;

  CheckParms (['userid', 'type'], \%params);

  my $start_at = delete $params{start_at} || 0;
  my $lines    = delete $params{lines}    || 10;

  my $table      = 'list';
  my $condition  = "userid='$params{userid}' and type='$params{type}'";
  my $additional = "order by sequence limit $start_at, $lines";

  return $db->get ($table, $condition, '*', $additional);
}    # ReturnList

sub ReturnWholeList(%) {
  my (%params) = @_;

  CheckParms (['userid', 'type'], \%params);

  my $table      = 'list';
  my $condition  = "userid='$params{userid}' and type='$params{type}'";
  my $additional = "order by sequence";

  return $db->get ($table, $condition, '*', $additional);
}    # ReturnWholeList

sub ReturnMsg(%) {
  my (%params) = @_;

  # ReturnMsg will send back to the $sender the register message.
  # Messages are saved to be delivered when the $sender registers.
  #
  # Added reply_to. Previously we passed reply_to into here as sender. This
  # caused a problem in that we were filtering as per sender but logging it
  # as reply_to. We only need reply_to for SendMsg so as to honor reply_to
  # so we now pass in both sender and reply_to

  CheckParms (['userid', 'sender', 'reply_to', 'subject', 'data'], \%params);

  #my ($sender, $reply_to, $subject, $data) = @_;

  # Check to see if this sender has already been returned to. Count log entries
  # (type='returned') rather than saved emails - the email table is scrubbed by
  # mapsscrub and resets before mailLoopMax is ever reached.
  my $msg_count = $db->count ('log',
    "userid='$userid' and type='returned' and sender='$params{sender}'");

  if ($msg_count < $mailLoopMax) {

    # Return register message
    SendMsg (
      userid      => $params{userid},
      sender      => $params{reply_to},
      subject     => 'Your email has been returned by MAPS',
      msgfile     => "$mapsbase/register.html",
      data        => $params{data},
      auth_report => $params{auth_report},
      cc          => $params{cc},
    ) if $msg_count == 0;

    Logmsg (
      userid  => $params{userid},
      type    => 'returned',
      sender  => $params{sender},
      message => $params{auth_report} ? "Sent register reply [$params{auth_report}]" : "Sent register reply",
    );

    # Save message
    SaveMsg ($params{sender}, $params{subject}, $params{data}, $params{userid});

  } else {
    Add2Nulllist ($params{sender}, GetContext, "Auto Null List - Mail loop");

    Logmsg (
      userid  => $params{userid},
      type    => 'mailloop',
      sender  => $params{sender},
      message => 'Mail loop encountered',
    );
  }    # if

  return;
}    # ReturnMsg

sub ReturnMessages(%) {
  my (%params) = @_;

  CheckParms (['userid', 'sender'], \%params);

  my $table      = 'email';
  my $condition  = "userid='$params{userid}' and sender='$params{sender}'";
  my $fields     = ['subject', 'timestamp'];
  my $additional = 'group by timestamp order by timestamp desc';

  my $msgs = $db->get ($table, $condition, $fields, $additional);
  for my $m (@$msgs) {
    $m->{subject} = "(No subject available)" if !defined $m->{subject} || $m->{subject} eq '';
  }
  return $msgs;
}    # ReturnMessages

sub ReturnSenders(%) {
  my (%params) = @_;

  # This subroutine returns an array of senders in reverse chronological
  # order based on the timestamp from the log table. A sender is categorized
  # according to their latest log entry for the day to avoid listing the same
  # sender in both Returned and Auth Failed reports when their status changed.
  CheckParms (['userid', 'type', 'lines'], \%params);

  my $table      = 'log';
  my $condition  = "userid='$params{userid}'";
  my $additional = 'order by timestamp desc';

  $params{start_at} ||= 0;

  if ($params{date}) {
    $condition .= " and timestamp > '$params{date} 00:00:00' and "
      . "timestamp < '$params{date} 23:59:59'";
  }    # if

  $db->find ($table, $condition, '*', $additional);

  # Watch the distinction between senders (plural) and sender (singular)
  my (%senders, %latest_type);

  # Run through the results and add to %senders by sender key.
  # Since results are sorted by timestamp desc, the first time we encounter
  # a sender represents their latest activity for the requested timeframe.
  while (my $rec = $db->getnext) {
    my $sender = $rec->{sender};
    next unless $sender;
    if (!exists $latest_type{$sender}) {
      $latest_type{$sender} = $rec->{type};
      $senders{$sender}     = $rec->{timestamp};
    }
  }    # while

  my (@unsorted, @senders);

  while (my ($key, $value) = each %senders) {
    if ($latest_type{$key} eq $params{type}) {
      push @unsorted, {
        sender    => $key,
        timestamp => $value,
      };
    }
  }    # while

  push @senders, $_->{sender}
    for sort {$b->{timestamp} cmp $a->{timestamp}} @unsorted;

  # Finally slice for the given range
  my $end_at = $params{start_at} + ($params{lines} - 1);

  $end_at = (@senders) - 1 if $end_at >= @senders;

  return (@senders)[$params{start_at} .. $end_at];
}    # ReturnSenders

sub ReturnTopHitters(%) {
  my (%params) = @_;

  CheckParms (['userid', 'lines'], \%params);

  my $table      = 'list';
  my $condition  = "userid='$params{userid}' and type != 'white'";
  my $additional = "order by hit_count desc limit $params{lines}";

  return $db->get ($table, $condition, '*', $additional);
}    # ReturnTopHitters

sub ReturnTopDomains(%) {
  my (%params) = @_;

  CheckParms (['userid', 'lines'], \%params);

  my $table     = 'email';
  my $condition = "userid='$params{userid}'";
  my $fields    = [
    'count(sender) as count',
    'substring(sender, locate("@",sender, 1)+1) as domain'
  ];
  my $additional = "group by domain order by count desc limit $params{lines}";

  my $results = $db->get ($table, $condition, $fields, $additional);

  return @{$results || []};
}    # ReturnTopDomains

sub SaveMsg($$$;$) {
  my ($sender, $subject, $data, $user_id) = @_;

  # Use passed in userid if present, otherwise default to global userid
  $user_id ||= $userid;

  AddEmail (
    userid  => $user_id,
    sender  => $sender,
    subject => $subject,
    data    => $data,
  );

  return;
}    # SaveMsg

sub SearchEmails(%) {
  my (%params) = @_;

  CheckParms (['userid', 'search'], \%params);

  my $table  = 'email';
  my $fields = ['sender', 'subject', 'timestamp'];

  my $search_str = $db->quote ("%$params{search}%");

  my $condition =
      "userid='$params{userid}' and (sender like $search_str "
    . "or subject like $search_str)";
  my $additional = 'order by timestamp desc';

  my ($err, $msg) = $db->find ($table, $condition, $fields, $additional);

  my @emails;

  while (my $rec = $db->getnext) {
    push @emails, $rec;
  }    # while

  return @emails;
}    # SearchEmails

sub SendMsg(%) {

  # SendMsg will send the message contained in $msgfile.
  my (%params) = @_;

  #my ($sender, $subject, $msgfile, $userid, @spammsg) = @_;

  my @lines;

  # Open return message template file
  ## no critic (InputOutput::RequireBriefOpen)
  open my $return_msg_file, '<', $params{msgfile}
    or die "Unable to open return msg file ($params{msgfile}): $!\n";

  my $auth_report_html = '';
  if ($params{auth_report}) {
    my $report_text = $params{auth_report};
    $auth_report_html = <<"EOF";
<div style="border:2px solid #cc0000; background-color:#fff5f5; border-radius:6px; padding:16px; margin:20px 0; text-align:left; font-family:sans-serif; color:#333; font-size:14px; line-height:1.5;">
  <h3 style="margin-top:0; color:#cc0000; font-size:16px;">&#9888; Email Authentication Warning</h3>
  
  <p style="margin:8px 0;"><strong>Authentication Status:</strong> <code style="background-color:#fee; color:#900; padding:2px 6px; border-radius:4px; font-family:monospace; font-size:13px;">$report_text</code></p>
  
  <p style="margin:8px 0; font-weight:bold; color:#b30000; background-color:#ffe6e6; padding:8px; border-left:4px solid #cc0000; border-radius:3px;">
  Since your email server/provider is incorrectly configured, we have discarded your email. You will have to first fix your email server/provider and then resend your message if you wish to communicate properly.
  </p>

  <p style="margin:8px 0;"><strong>What is the problem?</strong><br>
  Your sending email server failed standard authentication checks. MAPS requires valid authentication to verify that incoming emails are legitimately sent by the domain owner and not spoofed or forged by spammers.</p>

  <ul style="padding-left:20px; margin:8px 0;">
    <li><strong>SPF (Sender Policy Framework):</strong> Authorizes sending mail server IP addresses.</li>
    <li><strong>DKIM (DomainKeys Identified Mail):</strong> Cryptographically signs outgoing messages.</li>
    <li><strong>DMARC:</strong> Ensures alignment between SPF/DKIM and the From: address header.</li>
  </ul>

  <h4 style="margin:14px 0 6px 0; color:#111; font-size:14px;">How to resolve this issue:</h4>

  <div style="background-color:#ffffff; border:1px solid #e0e0e0; border-radius:4px; padding:12px; margin-bottom:10px;">
    <strong>If you administer your own domain or mail server:</strong>
    <ol style="padding-left:20px; margin:6px 0 0 0;">
      <li>Add or update the <strong>SPF TXT record</strong> in your domain&apos;s DNS (e.g., <code>v=spf1 include:yourprovider.com ~all</code>).</li>
      <li>Enable <strong>DKIM signing</strong> on your MTA and publish the public key selector in DNS.</li>
      <li>Publish a <strong>DMARC TXT record</strong> in DNS (e.g., <code>_dmarc.yourdomain.com TXT &quot;v=DMARC1; p=none;&quot;</code>).</li>
    </ol>
  </div>

  <div style="background-color:#ffffff; border:1px solid #e0e0e0; border-radius:4px; padding:12px;">
    <strong>If you use an email hosting provider (e.g., Google Workspace, Microsoft 365, GoDaddy):</strong>
    <p style="margin:4px 0 0 0;">Contact your IT administrator or hosting provider support and request that they configure proper <strong>SPF</strong> and <strong>DKIM</strong> DNS records for your domain.</p>
  </div>

  <p style="margin-bottom:0; margin-top:12px; font-size:13px; color:#555;">
    <strong>Helpful Guides &amp; Verification Tools:</strong><br>
    &bull; <a href="https://dmarc.org/overview/" target="_blank" style="color:#0066cc; text-decoration:underline;">DMARC.org Overview &amp; Setup Guide</a><br>
    &bull; <a href="https://mxtoolbox.com/EmailHealth.aspx" target="_blank" style="color:#0066cc; text-decoration:underline;">MxToolbox Email Health &amp; Deliverability Check</a><br>
    &bull; <a href="https://dmarcian.com/spf-syntax-table/" target="_blank" style="color:#0066cc; text-decoration:underline;">dmarcian SPF Syntax &amp; Implementation Guide</a>
  </p>
</div>
EOF
  }

  my $current_year = (localtime)[5] + 1900;
  my $replaced_auth_report = 0;

  # Read return message template file and print it to $msg_body
  while (<$return_msg_file>) {
    s/2001-20\d\d/2001-$current_year/g;
    s/\$year/$current_year/g;

    if (/\$userid/) {

      # Replace userid
      s/\$userid/$userid/;
    }    # if
    if (/\$sender/) {

      # Replace sender
      s/\$sender/$params{sender}/;
    }    #if
    if (/__AUTH_REPORT__/) {
      s/__AUTH_REPORT__/$auth_report_html/;
      $replaced_auth_report = 1;
    }

    push @lines, $_;
  }    # while

  close $return_msg_file;

  if ($auth_report_html && !$replaced_auth_report) {
    # If placeholder was not present in template, inject warning before </body>
    my $injected = 0;
    for my $i (0 .. $#lines) {
      if ($lines[$i] =~ /<\/body>/i) {
        splice @lines, $i, 0, $auth_report_html;
        $injected = 1;
        last;
      }
    }
    push @lines, $auth_report_html unless $injected;
  }

  # Create the message, and set up the mail headers:
  my %msg_headers = (
    From    => "MAPS\@DeFaria.com",
    Subject => $params{subject},
    Type    => "text/html",
    Data    => \@lines,
  );

  if ($params{sender}) {
    # Only put sender in To: header if sender does not match the CC recipient.
    # If sender matches CC recipient (e.g. Andrew@DeFaria.com), ensure Andrew is CC'ed, not in To.
    unless ($params{cc} && lc($params{sender}) eq lc($params{cc})) {
      $msg_headers{To} = $params{sender};
    }
  }
  $msg_headers{Cc} = $params{cc} if $params{cc};

  my $msg = MIME::Entity->build (%msg_headers);

  # Attach the original email message as message/rfc822 attachment
  if (defined $params{data} && $params{data} ne '') {
    my $attach_str = ref ($params{data}) eq 'ARRAY'
      ? join('', @{$params{data}})
      : $params{data};

    # Strip leading envelope "From " line (mbox separator) so attachment starts with valid RFC822 headers
    # and prevents local mbox delivery agents / MUAs from splitting the attachment into a separate email.
    $attach_str =~ s/^From\s+\S+.*?\n//s;

    my @msg_data_lines = split /^/m, $attach_str;

    $msg->attach (
      Type        => "message/rfc822",
      Disposition => "attachment",
      Filename    => "original_message.eml",
      Data        => \@msg_data_lines,
    );
  }

  # Send it
  my %seen_recipients;
  my @recipients;
  for my $addr ($params{sender}, $params{cc}) {
    next unless defined $addr && $addr ne '';
    push @recipients, $addr unless $seen_recipients{lc($addr)}++;
  }

  open my $mail, '|-', '/usr/lib/sendmail', '-oi', '-oem', @recipients
    or croak "SendMsg: Unable to open pipe to sendmail $!";

  $msg->print (\*$mail);

  close $mail;

  return;
}    # SendMsg

sub SetContext($) {
  my ($to_user) = @_;

  if (UserExists ($to_user)) {
    $userid = $to_user;

    return GetUserOptions $userid;
  } else {
    return 0;
  }    # if
}    # SetContext

sub Space($) {
  my ($userid) = @_;

  my $total_space = 0;
  my $table       = 'email';
  my $condition   = "userid='$userid'";

  $db->find ($table, $condition);

  while (my $rec = $db->getnext) {
    $total_space +=
      length ($rec->{userid}) +
      length ($rec->{sender}) +
      length ($rec->{subject}) +
      length ($rec->{timestamp}) +
      length ($rec->{data});
  }    # while

  return $total_space;
}    # Space

sub UpdateList(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'type', 'sequence'], \%rec);

  my $table = 'list';
  my $condition =
"userid = '$rec{userid}' and type = '$rec{type}' and sequence = $rec{sequence}";

  if (defined $rec{pattern} && $rec{pattern} =~ /\@/ && !$rec{domain}) {
    ($rec{pattern}, $rec{domain}) = split /\@/, $rec{pattern};
  } elsif (!$rec{pattern} && defined $rec{domain} && $rec{domain} =~ /\@/) {
    ($rec{pattern}, $rec{domain}) = split /\@/, $rec{domain};
  } elsif (!exists $rec{pattern} && !exists $rec{domain}) {
    # Partial update: leave pattern and domain untouched
  } elsif (!$rec{pattern} && !$rec{domain}) {
    return "Must specify either Username or Domain";
  }    # if

  $rec{pattern} //= '' if exists $rec{pattern};
  $rec{domain}  //= '' if exists $rec{domain};
  $rec{comment} //= '' if exists $rec{comment};

  if ($rec{retention}) {
    $rec{retention} = lc $rec{retention};
  }    # if

  my $upd_userid = $rec{userid};
  my $upd_type   = $rec{type};
  my $upd_seq    = $rec{sequence};
  my $upd_comm   = $rec{comment};
  my $upd_dom    = $rec{domain};

  my ($err, $msg) = $db->update ($table, $condition, %rec);

  if (!$err && ($upd_type // '') eq 'black' && ($upd_comm // '') =~ /recruiter/i) {
    my $target_dom = $upd_dom;
    if (!$target_dom && $upd_seq) {
      my $row = $db->getone ($table, $condition, ['domain', 'pattern']);
      $target_dom = $row->{domain} if $row;
    }
    if ($target_dom) {
      check_and_escalate_recruiter_domain ($db->{db}, "\@$target_dom", undef, $upd_userid);
    }
  }

  return ($err, $msg);
}    # UpdateList

sub UpdateUser(%) {
  my (%rec) = @_;

  CheckParms (['userid', 'name', 'email'], \%rec);

  return 1 unless UserExists ($rec{userid});

  my $table     = 'user';
  my $condition = "userid='$rec{userid}'";

  return $db->update ($table, $condition, %rec);
}    # UpdateUser

sub UpdateUserOptions ($@) {
  my ($userid, %options) = @_;

  return unless UserExists ($userid);

  my $table     = 'useropts';
  my $condition = "userid='$userid' and name=";

  $db->update ($table, "$condition'$_'", (name => $_, value => $options{$_}))
    for (keys %options);

  return;
}    # UpdateUserOptions

sub UserExists($) {
  my ($userid) = @_;

  return 0 unless $userid;

  my $table     = 'user';
  my $condition = "userid='$userid'";

  my $rec = $db->get ($table, $condition);

  return 0 if scalar (@$rec) == 0;

  return $rec->[0]{password};
}    # UserExists

sub SubmitToSpamCop ($;$) {
  my ($data, $from) = @_;
  return 1 if $ENV{MAPS_TEST_NO_DISPATCH};
  return unless defined $data && $data ne '';

  my $spamcop_email = 'submit.y6vVL1H6VWHQq50k@spam.spamcop.net';
  $from //= 'Andrew@DeFaria.com';

  use File::Basename 'dirname';
  if (open my $creds_fh, '<', dirname (__FILE__) . '/../etc/mail.creds') {
    while (<$creds_fh>) {
      chomp;
      if (/^spamcop_submit:\s*(\S+)$/) {
        $spamcop_email = $1;
      }
    }
    close $creds_fh;
  }

  my $attach_str = ref ($data) eq 'ARRAY'
    ? join ('', @$data)
    : $data;

  # Strip leading envelope mbox "From " line if present
  $attach_str =~ s/^From\s+\S+.*?\n//s;
  my @msg_data_lines = split /^/m, $attach_str;

  my $msg = MIME::Entity->build (
    From    => $from,
    To      => $spamcop_email,
    Subject => 'Spam report',
    Type    => 'multipart/mixed',
  );

  $msg->attach (
    Type        => 'message/rfc822',
    Disposition => 'attachment',
    Filename    => 'spam.eml',
    Data        => \@msg_data_lines,
  );

  if (open my $mail, '|-', '/usr/lib/sendmail', '-oi', '-oem', $spamcop_email) {
    $msg->print (\*$mail);
    close $mail;
    return 1;
  } else {
    warn "SubmitToSpamCop: Unable to pipe to sendmail: $!\n";
    return 0;
  }
}    # SubmitToSpamCop

sub AutoFinalizeSpamCopReport ($) {
  my ($url) = @_;
  return 0 unless defined $url && $url =~ m{^https?://www\.spamcop\.net/sc\?id=\S+};

  require LWP::UserAgent;
  require HTML::Form;

  my $ua = LWP::UserAgent->new (
    agent      => 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)',
    timeout    => 15,
    cookie_jar => {},
  );

  my $max_attempts = 4;
  for my $attempt (1 .. $max_attempts) {
    my $res = $ua->get ($url);
    unless ($res->is_success) {
      warn "AutoFinalizeSpamCopReport: Failed to fetch $url: " . $res->status_line . "\n";
      return 0;
    }

    my @forms = HTML::Form->parse ($res);
    for my $form (@forms) {
      if (($form->attr ('name') // '') eq 'sendreport') {
        my $req = $form->click ();
        my $submit_res = $ua->request ($req);
        if ($submit_res->is_success) {
          return 1;
        } else {
          warn "AutoFinalizeSpamCopReport: Form submission failed: " . $submit_res->status_line . "\n";
          return 0;
        }
      }
    }

    my $content = $res->decoded_content // '';
    my $refresh = $res->header ('Refresh') // '';
    if ($attempt < $max_attempts && ($refresh =~ /^(\d+)/ || $content =~ /HTTP-EQUIV="Refresh"\s+CONTENT="(\d+)"/i || $content =~ /Please wait - subscribe to remove this delay/i)) {
      my $delay = $1 || 5;
      $delay = 6 if $delay < 5;
      sleep ($delay);
      next;
    }

    last;
  }

  warn "AutoFinalizeSpamCopReport: No sendreport form found at $url\n";
  return 0;
}    # AutoFinalizeSpamCopReport

sub AuthFailMsg(%) {
  my (%params) = @_;

  # AuthFailMsg logs authentication failures and forwards the incident to SpamCop.
  # The automated auth_fail.html notice back to the sender has been dropped to eliminate backscatter.
  CheckParms (['userid', 'sender', 'subject', 'data'], \%params);

  my $auth_report = $params{auth_report} // 'unknown';

  Logmsg (
    userid  => $params{userid},
    type    => 'auth_failed',
    sender  => $params{sender},
    message => "Authentication failure [$auth_report]",
  );

  # Forward the raw spam payload to SpamCop for IP blocklisting
  SubmitToSpamCop ($params{data});

  # Do NOT save message to DB for auth failures - message is discarded
  # SaveMsg ($params{sender}, $params{subject}, $params{data}, $params{userid});

  return;
}    # AuthFailMsg

sub SpoofMsg(%) {
  my (%params) = @_;

  # SpoofMsg quarantines display-name spoof emails under type='spoof' and saves
  # the message in MAPS.email so the user can inspect, rescue/whitelist (e.g.
  # corporate rebrand or ESP misconfiguration), nulllist, or report phishing,
  # without sending register backscatter.
  CheckParms (['userid', 'sender', 'subject', 'data'], \%params);

  my $spoof_report = $params{spoof_report} // $params{auth_report} // 'unknown';

  Logmsg (
    userid  => $params{userid},
    type    => 'spoof',
    sender  => $params{sender},
    message => "Display-name spoof [$spoof_report]",
  );

  SaveMsg ($params{sender}, $params{subject}, $params{data}, $params{userid});

  return;
}    # SpoofMsg

sub Whitelist ($$;$$) {

  # Whitelist will deliver the message.
  my ($sender, $data, $sequence, $hit_count) = @_;

  my $userid = GetContext;

  # Dump message into a file
  my $msgfile = "/tmp/MAPSMessage.$$";

  open my $message, '>', $msgfile
    or error ("Unable to open message file ($msgfile): $!\n"), return -1;

  print $message $data;

  close $message;

  # Now call MAPSDeliver
  my ($status, @output) = Execute "$FindBin::Bin/MAPSDeliver $userid $msgfile";

  if ($status != 0) {
    my $msg = "Unable to deliver message (message left at $msgfile\n\n";
    $msg .= join "\n", @output;

    Logmsg (
      userid  => $userid,
      type    => 'whitelist',
      sender  => $sender,
      message => $msg,
    );

    error ($msg, 1);
  }    # if

  unlink $msgfile;

  if ($status == 0) {
    Logmsg (
      userid  => $userid,
      type    => 'whitelist',
      sender  => $sender,
      message => 'Delivered message',
    );
  } else {
    error ("Unable to deliver message - is MAPSDeliver setgid? - $!", $status);
  }    # if

  $hit_count++ if $sequence;

  RecordHit (
    userid    => $userid,
    type      => 'white',
    sequence  => $sequence,
    hit_count => $hit_count,
  );

  return $status;
}    # Whitelist

1;
