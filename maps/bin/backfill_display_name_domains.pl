#!/usr/bin/perl
################################################################################
#
# File:         backfill_display_name_domains.pl
# Description:  One-time / idempotent backfill utility to seed the MAPS
#               display_name_domains table from existing MAPS whitelist entries
#               and outbound sent-mail records (mbox / Maildir / Copy Sent to
#               Current mbox trees).
#
################################################################################
use strict;
use warnings;

use FindBin;
use Getopt::Long;
use File::Find qw(find);

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../lib";

use MAPS;
use MAPS::Filter::DisplayNameSpoof qw(
  extract_org_domain
  is_freemail
  normalize_display_name
  parse_address_list
  parse_from_header
);

my $HAS_DATE_PARSE = eval { require Date::Parse; 1 } ? 1 : 0;

my %opts = (
  dry_run   => 0,
  verbose   => 0,
  user      => undef,
  sent_mbox => [],
  sent_dir  => [],
  mbox_tree => [],
);

GetOptions(
  'dry-run|n!'    => \$opts{dry_run},
  'verbose|v!'    => \$opts{verbose},
  'user|u=s'      => \$opts{user},
  'sent-mbox=s@'  => \$opts{sent_mbox},
  'sent-dir=s@'   => \$opts{sent_dir},
  'mbox-tree=s@'  => \$opts{mbox_tree},
) or die "Usage: $0 [--dry-run] [--verbose] [--user <userid>] [--sent-mbox <file>] [--sent-dir <dir>] [--mbox-tree <dir_or_mbox>]\n";

my $dbh    = $MAPS::db->{db};
my $filter = MAPS::Filter::DisplayNameSpoof->new(dbh => $dbh);

$filter->ensure_schema($dbh) unless $opts{dry_run};

# Collect known local user email addresses so --mbox-tree (Copy Sent to Current)
# extracts recipients ONLY from messages sent BY the MAPS user(s).
my %own_emails;
{
  my $u_sql = 'SELECT email FROM user';
  my @u_bind;
  if ($opts{user}) {
    $u_sql .= ' WHERE userid = ?';
    push @u_bind, $opts{user};
  }
  my $sth_u = $dbh->prepare($u_sql);
  $sth_u->execute(@u_bind);
  while (my ($em) = $sth_u->fetchrow_array) {
    $own_emails{ lc $em } = 1 if defined $em && length $em;
  }
}

my %stats = (
  whitelist_scanned => 0,
  whitelist_seeded  => 0,
  outbound_scanned  => 0,
  outbound_seeded   => 0,
  skipped_freemail  => 0,
  skipped_noise     => 0,
);

sub clean_whitelist_comment {
  my ($comment) = @_;
  return undef unless defined $comment && length $comment;

  my $c = $comment;
  $c =~ s/^\s+|\s+$//g;

  # Strip automated Reachout prefixes while keeping organization/venue name
  $c =~ s/^Reachout\s+(?:Recruiter|reply|target)\s*:\s*//i;

  # Strip trailing parenthetical metadata or phone numbers
  $c =~ s/\s*\([^)]*\)\s*$//;
  $c =~ s/\b\d{3}[-.\s]?\d{3}[-.\s]?\d{4}\b//g;
  $c =~ s/^\s+|\s+$//g;

  # Skip internal automated comments or casual relational notes
  return undef if $c =~ /\b(?:consolidated|strikes?|rejected|auto\s+null|mail\s+loop|dmarc)\b/i;
  return undef if $c =~ /\bfrom\s+\w+/i;

  return $c;
}

sub record_seed {
  my ($display_name, $domain, $source, $timestamp) = @_;

  my $norm = normalize_display_name($display_name);
  if (!defined $norm) {
    $stats{skipped_noise}++;
    return 0;
  }

  my ($org_domain, $sld_label) = extract_org_domain($domain);
  if (!$org_domain || !$sld_label) {
    $stats{skipped_noise}++;
    return 0;
  }

  if (is_freemail($org_domain)) {
    $stats{skipped_freemail}++;
    return 0;
  }

  if ($opts{verbose}) {
    printf "  [%s] %-32s -> %-28s (sld=%s)\n", $source, $norm, $org_domain, $sld_label;
  }

  return 1 if $opts{dry_run};

  return $filter->seed_display_name(
    dbh          => $dbh,
    display_name => $display_name,
    domain       => $org_domain,
    source       => $source,
    now          => $timestamp,
  );
}

#-------------------------------------------------------------------------------
# 1. Backfill from MAPS Whitelist Entries
#-------------------------------------------------------------------------------
my $where = "type = 'white' AND domain IS NOT NULL AND domain != '' AND comment IS NOT NULL AND comment != ''";
my @bind;
if ($opts{user}) {
  $where .= ' AND userid = ?';
  push @bind, $opts{user};
}

my $sth = $dbh->prepare("SELECT userid, pattern, domain, comment, last_hit FROM list WHERE $where");
$sth->execute(@bind);

while (my $row = $sth->fetchrow_hashref) {
  $stats{whitelist_scanned}++;
  my $candidate = clean_whitelist_comment($row->{comment});
  next unless defined $candidate && length $candidate;

  if (record_seed($candidate, $row->{domain}, 'whitelist', $row->{last_hit})) {
    $stats{whitelist_seeded}++;
  }
}

#-------------------------------------------------------------------------------
# 2. Helper to extract To: / Cc: headers from RFC 5322 message stream
#-------------------------------------------------------------------------------
sub scan_message_headers {
  my ($lines_ref, $require_own_sender) = @_;
  my @recipient_headers;
  my $from_hdr = '';
  my $date_hdr = '';
  my $cur      = '';

  my $flush_hdr = sub {
    return unless length $cur;
    if ($cur =~ /^(?:To|Cc):\s*(.+)/i) {
      push @recipient_headers, $1;
    } elsif (!$from_hdr && $cur =~ /^From:\s*(.+)/i) {
      $from_hdr = $1;
    } elsif (!$date_hdr && $cur =~ /^Date:\s*(.+)/i) {
      $date_hdr = $1;
    }
  };

  for my $line (@$lines_ref) {
    $line =~ s/\r?\n$//;
    last if $line eq '';
    if ($line =~ /^\s+/ && length $cur) {
      $line =~ s/^\s+/ /;
      $cur .= $line;
    } else {
      $flush_hdr->();
      $cur = $line;
    }
  }
  $flush_hdr->();

  if ($require_own_sender) {
    return unless length $from_hdr;
    my (undef, $from_addr, undef) = parse_from_header($from_hdr);
    return unless $from_addr && $own_emails{ lc $from_addr };
  }

  my $msg_epoch;
  if ($HAS_DATE_PARSE && length $date_hdr) {
    $msg_epoch = eval { Date::Parse::str2time($date_hdr) };
    # Guard against bogus/future dates in malformed headers
    if (defined $msg_epoch && ($msg_epoch <= 0 || $msg_epoch > time() + 86400)) {
      $msg_epoch = undef;
    }
  }

  for my $hdr (@recipient_headers) {
    for my $rec (parse_address_list($hdr)) {
      next unless $rec->{display_name} && $rec->{domain};
      next if $own_emails{ lc($rec->{address} // '') };
      $stats{outbound_scanned}++;
      if (record_seed($rec->{display_name}, $rec->{domain}, 'outbound', $msg_epoch)) {
        $stats{outbound_seeded}++;
      }
    }
  }
}

sub scan_mbox_file {
  my ($mbox, $require_own_sender) = @_;
  return unless -f $mbox && -r $mbox;

  open my $fh, '<', $mbox or do {
    warn "Could not open mbox '$mbox': $!\n";
    return;
  };
  my @hdr_lines;
  my $in_headers = 0;
  while (my $line = <$fh>) {
    if ($line =~ /^From\s+\S+\s+\S+/) {
      scan_message_headers(\@hdr_lines, $require_own_sender) if @hdr_lines;
      @hdr_lines  = ();
      $in_headers = 1;
      next;
    }
    if ($in_headers) {
      if ($line =~ /^\r?\n$/) {
        scan_message_headers(\@hdr_lines, $require_own_sender);
        @hdr_lines  = ();
        $in_headers = 0;
      } else {
        push @hdr_lines, $line;
      }
    }
  }
  scan_message_headers(\@hdr_lines, $require_own_sender) if @hdr_lines;
  close $fh;
}

#-------------------------------------------------------------------------------
# 3. Backfill from Dedicated Sent Mbox Files
#-------------------------------------------------------------------------------
for my $mbox (@{ $opts{sent_mbox} }) {
  scan_mbox_file($mbox, 0);
}

#-------------------------------------------------------------------------------
# 4. Backfill from Copy-Sent-to-Current Mbox Trees / Files (--mbox-tree)
#-------------------------------------------------------------------------------
for my $target (@{ $opts{mbox_tree} }) {
  if (-f $target) {
    scan_mbox_file($target, 1);
  } elsif (-d $target) {
    find(
      {
        preprocess => sub {
          # Skip Dovecot index dirs (.imap) and Drafts/Trash/Templates
          return grep { $_ ne '.imap' && $_ !~ /^(?:Drafts|Trash|Templates|Junk|Spam)$/i } @_;
        },
        wanted => sub {
          return unless -f $_ && -r $_ && -s $_;
          scan_mbox_file($File::Find::name, 1);
        },
      },
      $target
    );
  }
}

#-------------------------------------------------------------------------------
# 5. Backfill from Optional Sent Maildir / Message Directories
#-------------------------------------------------------------------------------
for my $dir (@{ $opts{sent_dir} }) {
  next unless -d $dir;
  find(
    sub {
      return unless -f $_ && -r $_;
      open my $fh, '<', $_ or return;
      my @hdr_lines;
      while (my $line = <$fh>) {
        last if $line =~ /^\r?\n$/;
        push @hdr_lines, $line;
      }
      close $fh;
      scan_message_headers(\@hdr_lines, 0) if @hdr_lines;
    },
    $dir
  );
}

#-------------------------------------------------------------------------------
# 6. Summary Output
#-------------------------------------------------------------------------------
my $mode = $opts{dry_run} ? 'DRY-RUN' : 'EXECUTED';
print "=== MAPS display_name_domains Backfill ($mode) ===\n";
print "Whitelist entries scanned : $stats{whitelist_scanned}\n";
print "Whitelist entries seeded  : $stats{whitelist_seeded}\n";
print "Outbound recipients found : $stats{outbound_scanned}\n";
print "Outbound entries seeded   : $stats{outbound_seeded}\n";
print "Skipped (freemail)        : $stats{skipped_freemail}\n";
print "Skipped (noise/generic)   : $stats{skipped_noise}\n";

exit 0;
