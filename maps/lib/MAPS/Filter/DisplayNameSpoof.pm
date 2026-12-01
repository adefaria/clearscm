################################################################################
#
# File:         DisplayNameSpoof.pm
# Description:  3-Layer Display-Name Spoof & Brand-Impersonation Detection
#               Filter for MAPS.
#
# Layers:
#   Layer 1: Email-in-Display-Name mismatch (zero-config)
#   Layer 2: Auto-seeded Display-Name history in MAPS DB (with TLD/SLD
#            continuity, buyout override via whitelist, and TTL decay)
#   Layer 3: Display-Name-to-Domain token overlap heuristic (zero-config)
#
################################################################################
package MAPS::Filter::DisplayNameSpoof;

use strict;
use warnings;

use Carp qw(croak);
use Encode qw(decode decode_utf8);
use POSIX qw(strftime);
use Exporter qw(import);

our @EXPORT_OK = qw(
  extract_org_domain
  parse_from_header
  parse_address_list
  normalize_display_name
  is_freemail
  looks_like_personal_name
  extract_non_noise_tokens
  inject_header
);

my $HAS_MOZILLA_PSL = eval { require Mozilla::PublicSuffix; 1 } ? 1 : 0;
my $SSL_PSL         = (!$HAS_MOZILLA_PSL && eval { require IO::Socket::SSL::PublicSuffix; 1 })
  ? eval { IO::Socket::SSL::PublicSuffix->default }
  : undef;

# Common public freemail providers excluded from triggering false positives
# on human-name collisions (e.g. two different people named "John Smith").
our %FREEMAIL_DOMAINS = map { $_ => 1 } qw(
  gmail.com
  googlemail.com
  yahoo.com
  ymail.com
  rocketmail.com
  outlook.com
  hotmail.com
  live.com
  msn.com
  icloud.com
  me.com
  mac.com
  aol.com
  protonmail.com
  protonmail.ch
  proton.me
  pm.me
  gmx.com
  gmx.net
  mail.com
  zoho.com
  fastmail.com
  comcast.net
  sbcglobal.net
  att.net
  verizon.net
  cox.net
);

# Noise/role words stripped during Layer 3 token overlap evaluation
our %NOISE_WORDS = map { $_ => 1 } qw(
  support
  billing
  security
  alert
  alerts
  notice
  notification
  team
  service
  services
  noreply
  no-reply
  reply
  info
  admin
  help
  desk
  account
  accounts
  update
  verify
  inc
  llc
  ltd
  corp
  company
  official
);

# Generic single-word display names / greetings ignored for Layer 2 history
our %IGNORED_SINGLE_WORDS = map { $_ => 1 } (
  keys %NOISE_WORDS,
  qw(
    hi
    hello
    hey
    greetings
    welcome
    mail
    email
    user
    customer
    client
    sales
    contact
    office
    news
    newsletter
    recruiter
    recuiter
    neighbor
    spam
    test
    unknown
    system
    mailer
    postmaster
    daemon
  )
);

# Corporate / service / brand keywords that disqualify a display name from
# being treated as a simple personal name on a freemail domain in Layer 3.
our %CORPORATE_KEYWORDS = map { $_ => 1 } (
  keys %NOISE_WORDS,
  qw(
    bank
    banking
    brokers
    brokerage
    financial
    finance
    payroll
    department
    group
    holdings
    capital
    credit
    card
    wallet
    cloud
    network
    systems
    solutions
    technologies
    tech
    store
    shop
    order
    orders
    delivery
    shipping
    payment
    payments
    invoice
    invoices
    insurance
    healthcare
    medical
    pharmacy
    government
    federal
    tax
    irs
    fedex
    ups
    usps
    dhl
    paypal
    apple
    google
    microsoft
    amazon
    chase
    citibank
    schwab
    fidelity
    vanguard
    coinbase
    netflix
    adobe
    dropbox
    docusign
    linkedin
  )
);

#-------------------------------------------------------------------------------
# Constructor
#-------------------------------------------------------------------------------
sub new {
  my ($class, %args) = @_;

  my $self = {
    dbh            => $args{dbh},
    ttl_days       => defined $args{ttl_days} ? $args{ttl_days} : 540,    # 18 months
    layer3_action  => $args{layer3_action} || 'quarantine',               # 'quarantine' or 'reject'
    layer3_score   => defined $args{layer3_score} ? $args{layer3_score} : 5.0,
    auto_learn_tld => $args{auto_learn_tld} ? 1 : 0,
  };

  return bless $self, $class;
}

#-------------------------------------------------------------------------------
# Schema helper (compatible with MySQL/MariaDB and SQLite)
#-------------------------------------------------------------------------------
sub ensure_schema {
  my ($self_or_class, $dbh) = @_;
  $dbh ||= ref($self_or_class) ? $self_or_class->{dbh} : undef;
  croak 'ensure_schema requires a DBI handle' unless $dbh;

  my $driver = lc($dbh->{Driver}{Name} // '');

  if ($driver eq 'sqlite') {
    $dbh->do(q{
      CREATE TABLE IF NOT EXISTS display_name_domains (
        normalized_name VARCHAR(255) NOT NULL,
        org_domain      VARCHAR(255) NOT NULL,
        sld_label       VARCHAR(128) NOT NULL,
        source          VARCHAR(32)  NOT NULL,
        hit_count       INT          NOT NULL DEFAULT 1,
        first_seen      DATETIME     NOT NULL,
        last_seen       DATETIME     NOT NULL,
        PRIMARY KEY (normalized_name, org_domain)
      )
    });
    $dbh->do(q{
      CREATE INDEX IF NOT EXISTS idx_dnd_name_last_seen
      ON display_name_domains (normalized_name, last_seen)
    });
  } else {
    $dbh->do(q{
      CREATE TABLE IF NOT EXISTS display_name_domains (
        normalized_name VARCHAR(255) NOT NULL,
        org_domain      VARCHAR(255) NOT NULL,
        sld_label       VARCHAR(128) NOT NULL,
        source          VARCHAR(32)  NOT NULL,
        hit_count       INT          NOT NULL DEFAULT 1,
        first_seen      DATETIME     NOT NULL,
        last_seen       DATETIME     NOT NULL,
        PRIMARY KEY (normalized_name, org_domain),
        INDEX idx_dnd_name_last_seen (normalized_name, last_seen)
      )
    });
  }

  return 1;
}

#-------------------------------------------------------------------------------
# Domain & Header Helpers
#-------------------------------------------------------------------------------
sub extract_org_domain {
  my ($input) = @_;
  return wantarray ? ('', '') : '' unless defined $input && length $input;

  my $host = lc $input;
  $host =~ s/&#(?:8209|8210|8211|x2010|x2011);/-/gi;
  $host =~ s/^\s+|\s+$//g;
  $host =~ s/[<>"']//g;

  # If an email address was passed, extract domain part after last '@'
  if ($host =~ /\@([^\@\s]+)$/) {
    $host = $1;
  }

  $host =~ s/^\.+|\.+$//g;
  $host =~ s/:.*$//;    # strip optional port
  return wantarray ? ('', '') : '' unless $host =~ /\./;

  my ($org_domain, $sld_label) = ('', '');

  if ($HAS_MOZILLA_PSL) {
    my $suffix = eval { Mozilla::PublicSuffix::public_suffix($host) };
    if (defined $suffix && length $suffix) {
      if ($host eq $suffix) {
        # Host itself is a public suffix; cannot extract eTLD+1
        return wantarray ? ($host, $host) : $host;
      }
      if ($host =~ /(?:^|\.)([^.]+)\.\Q$suffix\E$/) {
        $sld_label  = $1;
        $org_domain = "$sld_label.$suffix";
        return wantarray ? ($org_domain, $sld_label) : $org_domain;
      }
    }
  } elsif ($SSL_PSL) {
    my $etld1 = eval { $SSL_PSL->public_suffix($host, 1) };
    if (defined $etld1 && length $etld1 && $etld1 =~ /\./) {
      my ($sld) = split /\./, $etld1, 2;
      return wantarray ? ($etld1, $sld) : $etld1;
    }
  }

  # Fallback heuristic (handles common 2-level ccTLDs and standard TLDs)
  if ($host =~ /(?:^|\.)([^.]+)\.((?:co|com|org|net|edu|gov|ac)\.[a-z]{2})$/i) {
    $sld_label  = lc $1;
    $org_domain = "$sld_label." . lc($2);
  } elsif ($host =~ /(?:^|\.)([^.]+)\.([^.]+)$/) {
    $sld_label  = lc $1;
    $org_domain = "$sld_label." . lc($2);
  } else {
    $org_domain = $host;
    ($sld_label) = split /\./, $host;
  }

  return wantarray ? ($org_domain, $sld_label) : $org_domain;
}

sub _decode_mime_text {
  my ($text) = @_;
  return '' unless defined $text;

  my $decoded = $text;
  if ($decoded =~ /=\?[^?]+\?[BQ]\?[^?]*\?=/i) {
    my $try = eval { decode('MIME-Header', $decoded) };
    $decoded = $try if defined $try && !$@;
  }
  if (!Encode::is_utf8($decoded)) {
    my $try = eval { decode_utf8($decoded) };
    $decoded = $try if defined $try && !$@;
  }
  return $decoded;
}

sub parse_from_header {
  my ($raw) = @_;
  return ('', '', '') unless defined $raw && length $raw;

  my $val = _decode_mime_text($raw);
  $val =~ s/^\s*From:\s*//i;
  $val =~ s/[\r\n]+/ /g;
  $val =~ s/^\s+|\s+$//g;

  my ($display_name, $address) = ('', '');

  # Case 1: Display Name <user@domain.com>
  if ($val =~ /^(.*?)\s*<\s*([^\s<>]+\@[^\s<>]+)\s*>\s*$/) {
    $display_name = $1;
    $address      = lc $2;
  }
  # Case 2: user@domain.com (Display Name)
  elsif ($val =~ /^([^\s()]+\@[^\s()]+)\s*\(([^)]*)\)\s*$/) {
    $address      = lc $1;
    $display_name = $2;
  }
  # Case 3: bare user@domain.com
  elsif ($val =~ /([^\s<>"]+\@[^\s<>"]+)/) {
    $address      = lc $1;
    $display_name = '';
  }

  # Clean surrounding quotes and whitespace from display_name
  $display_name =~ s/^\s+|\s+$//g;
  $display_name =~ s/^"(.*)"$/$1/;
  $display_name =~ s/^'(.*)'$/$1/;
  $display_name =~ s/\\"/"/g;
  $display_name =~ s/^\s+|\s+$//g;

  my ($from_domain) = ($address =~ /\@([^\@]+)$/);
  $from_domain = lc($from_domain // '');

  return ($display_name, $address, $from_domain);
}

sub parse_address_list {
  my ($raw) = @_;
  return () unless defined $raw && length $raw;

  my $val = _decode_mime_text($raw);
  $val =~ s/^\s*(?:To|Cc|Bcc|From):\s*//i;
  $val =~ s/[\r\n]+/ /g;

  # Split on commas outside double quotes
  my @parts;
  my $cur      = '';
  my $in_quote = 0;
  my $escape   = 0;

  for my $ch (split //, $val) {
    if ($escape) {
      $cur .= $ch;
      $escape = 0;
      next;
    }
    if ($ch eq '\\') {
      $cur .= $ch;
      $escape = 1;
      next;
    }
    if ($ch eq '"') {
      $in_quote = !$in_quote;
      $cur .= $ch;
      next;
    }
    if ($ch eq ',' && !$in_quote) {
      push @parts, $cur if $cur =~ /\S/;
      $cur = '';
      next;
    }
    $cur .= $ch;
  }
  push @parts, $cur if $cur =~ /\S/;

  my @results;
  for my $part (@parts) {
    my ($dn, $addr, $dom) = parse_from_header($part);
    next unless $addr && $dom;
    push @results, {
      display_name => $dn,
      address      => $addr,
      domain       => $dom,
    };
  }
  return @results;
}

sub normalize_display_name {
  my ($display_name) = @_;
  return undef unless defined $display_name;

  my $norm = _decode_mime_text($display_name);
  $norm = lc $norm;
  $norm =~ s/["'`]//g;
  $norm =~ s/[^\p{Alnum}\s]/ /g;
  $norm =~ s/\s+/ /g;
  $norm =~ s/^\s+|\s+$//g;

  return undef unless length($norm) >= 2;

  # Ignore generic single-word greetings or role names
  my @words = split /\s+/, $norm;
  if (@words == 1 && $IGNORED_SINGLE_WORDS{$words[0]}) {
    return undef;
  }

  return $norm;
}

sub is_freemail {
  my ($domain) = @_;
  return 0 unless defined $domain && length $domain;

  my ($org) = extract_org_domain($domain);
  $org ||= lc $domain;
  return $FREEMAIL_DOMAINS{$org} ? 1 : 0;
}

sub looks_like_personal_name {
  my ($display_name) = @_;
  return 0 unless defined $display_name && length $display_name;

  my $clean = _decode_mime_text($display_name);
  $clean =~ s/^\s+|\s+$//g;
  $clean =~ s/^["']+|["']+$//g;
  $clean =~ s/^\s+|\s+$//g;

  # Reject if it contains email-like or corporate punctuation
  return 0 if $clean =~ /[\@\/\\&|,;:!?#\$\%^*()\[\]{}]/;

  my @words = split /\s+/, $clean;
  return 0 unless @words >= 2 && @words <= 3;

  for my $w (@words) {
    # Allow capitalized words (including hyphenated or apostrophe names like O'Connor, Jean-Luc)
    # and single-letter middle initials like "Q."
    return 0 unless $w =~ /^\p{Uppercase}(?:[\p{Lowercase}'-]+|\.?)$/;
    my $lc = lc $w;
    $lc =~ s/\.//g;
    return 0 if $CORPORATE_KEYWORDS{$lc};
  }

  return 1;
}

sub extract_non_noise_tokens {
  my ($display_name) = @_;
  return () unless defined $display_name && length $display_name;

  my $clean = lc _decode_mime_text($display_name);
  # Preserve 'no-reply' removal before splitting on non-alnum
  $clean =~ s/\bno-reply\b/ /g;

  my @raw_tokens = ($clean =~ /([a-z0-9]+)/g);
  my @tokens;
  my %seen;
  for my $tok (@raw_tokens) {
    next if length($tok) < 3;
    next if $NOISE_WORDS{$tok};
    next if $seen{$tok}++;
    push @tokens, $tok;
  }

  return @tokens;
}

#-------------------------------------------------------------------------------
# Database Seeding & Lookup
#-------------------------------------------------------------------------------
sub _format_datetime {
  my ($epoch) = @_;
  $epoch = time() unless defined $epoch;
  return strftime('%Y-%m-%d %H:%M:%S', gmtime($epoch));
}

sub seed_display_name {
  my ($self, %args) = @_;
  my $dbh = $args{dbh} || (ref($self) ? $self->{dbh} : undef);
  return 0 unless $dbh;

  my $display_name = $args{display_name};
  my $domain_in    = $args{domain} || $args{address} || $args{org_domain};
  my $source       = $args{source} || 'whitelist';
  my $now_str      = defined $args{now}
    ? ($args{now} =~ /^\d+$/ ? _format_datetime($args{now}) : $args{now})
    : _format_datetime(time());

  my $norm = normalize_display_name($display_name);
  return 0 unless defined $norm;

  my ($org_domain, $sld_label) = extract_org_domain($domain_in);
  return 0 unless $org_domain && $sld_label;

  # Do not pollute corporate trust map with freemail providers unless explicitly forced
  if (!$args{allow_freemail} && is_freemail($org_domain)) {
    return 0;
  }

  # Dialect-agnostic upsert (works on both MySQL/MariaDB and SQLite)
  my $sth_check = $dbh->prepare(
    'SELECT hit_count, source, first_seen, last_seen FROM display_name_domains WHERE normalized_name = ? AND org_domain = ?'
  );
  $sth_check->execute($norm, $org_domain);
  my $existing = $sth_check->fetchrow_hashref;

  if ($existing) {
    # Whitelist source takes precedence over outbound/ham_train
    my $new_source = ($source eq 'whitelist') ? 'whitelist' : ($existing->{source} || $source);
    my $first_seen = ($existing->{first_seen} && $existing->{first_seen} lt $now_str)
      ? $existing->{first_seen}
      : $now_str;
    my $last_seen  = ($existing->{last_seen} && $existing->{last_seen} gt $now_str)
      ? $existing->{last_seen}
      : $now_str;
    my $sth_upd = $dbh->prepare(
      'UPDATE display_name_domains SET hit_count = hit_count + 1, first_seen = ?, last_seen = ?, source = ?, sld_label = ? '
        . 'WHERE normalized_name = ? AND org_domain = ?'
    );
    $sth_upd->execute($first_seen, $last_seen, $new_source, $sld_label, $norm, $org_domain);
  } else {
    my $sth_ins = $dbh->prepare(
      'INSERT INTO display_name_domains (normalized_name, org_domain, sld_label, source, hit_count, first_seen, last_seen) '
        . 'VALUES (?, ?, ?, ?, 1, ?, ?)'
    );
    $sth_ins->execute($norm, $org_domain, $sld_label, $source, $now_str, $now_str);
  }

  return 1;
}

sub seed_from_headers {
  my ($self, %args) = @_;
  my $dbh    = $args{dbh} || (ref($self) ? $self->{dbh} : undef);
  my $source = $args{source} || 'outbound';
  return 0 unless $dbh;

  my $seeded = 0;
  for my $header_val (@{ $args{headers} || [] }) {
    next unless defined $header_val && length $header_val;
    for my $entry (parse_address_list($header_val)) {
      next unless $entry->{display_name} && $entry->{domain};
      $seeded += $self->seed_display_name(
        dbh          => $dbh,
        display_name => $entry->{display_name},
        domain       => $entry->{domain},
        source       => $source,
        now          => $args{now},
      );
    }
  }
  return $seeded;
}

sub get_active_domains {
  my ($self, $normalized_name, %args) = @_;
  my $dbh = $args{dbh} || (ref($self) ? $self->{dbh} : undef);
  return () unless $dbh && defined $normalized_name && length $normalized_name;

  my $ttl_days = defined $args{ttl_days}
    ? $args{ttl_days}
    : (ref($self) ? $self->{ttl_days} : 540);
  my $now_epoch = defined $args{now} ? $args{now} : time();
  my $cutoff    = _format_datetime($now_epoch - ($ttl_days * 86400));

  my $sth = $dbh->prepare(
    'SELECT normalized_name, org_domain, sld_label, source, hit_count, first_seen, last_seen '
      . 'FROM display_name_domains '
      . 'WHERE normalized_name = ? AND last_seen >= ? '
      . 'ORDER BY hit_count DESC, last_seen DESC'
  );
  $sth->execute($normalized_name, $cutoff);

  my @rows;
  while (my $row = $sth->fetchrow_hashref) {
    push @rows, $row;
  }
  return @rows;
}

#-------------------------------------------------------------------------------
# Main 3-Layer Evaluation Pipeline
#-------------------------------------------------------------------------------
sub evaluate {
  my ($self, %args) = @_;
  my $dbh = $args{dbh} || $self->{dbh};

  # Respect MAPS whitelist-over-nulllist precedence at all times
  if ($args{is_whitelisted}) {
    return {
      status => 'PASS',
      action => 'pass',
      layer  => 0,
      reason => 'whitelisted',
      header => 'X-MAPS-Spoof-Check: PASS (whitelisted)',
    };
  }

  my ($display_name, $from_address, $from_domain);
  if (defined $args{from_header} && length $args{from_header}) {
    ($display_name, $from_address, $from_domain) = parse_from_header($args{from_header});
  }
  $display_name = $args{display_name} if defined $args{display_name};
  $from_address = lc($args{from_address}) if defined $args{from_address};
  $from_domain  = lc($args{from_domain})  if defined $args{from_domain};
  if (!$from_domain && $from_address && $from_address =~ /\@([^\@]+)$/) {
    $from_domain = lc $1;
  }

  $display_name //= '';
  $from_domain  //= '';

  # Nothing to check if display_name or from_domain is missing
  if (!length($display_name) || !length($from_domain)) {
    return {
      status => 'PASS',
      action => 'pass',
      layer  => 0,
      reason => 'no_display_name',
      header => 'X-MAPS-Spoof-Check: PASS (no display name)',
    };
  }

  my ($from_org, $from_sld) = extract_org_domain($from_domain);

  # Collect Return-Path and DKIM domains
  my $rp_domain = '';
  my $rp_org    = '';
  if (defined $args{return_path} && length $args{return_path}) {
    my (undef, undef, $rdom) = parse_from_header($args{return_path});
    $rp_domain = $rdom || lc($args{return_path});
    $rp_domain =~ s/[<>"'\s]//g;
    $rp_domain =~ s/^.*\@//;
    ($rp_org) = extract_org_domain($rp_domain);
  }

  my @dkim_raw;
  if (defined $args{dkim_domains}) {
    @dkim_raw = ref($args{dkim_domains}) eq 'ARRAY'
      ? @{ $args{dkim_domains} }
      : ($args{dkim_domains});
  } elsif (defined $args{dkim_domain} && length $args{dkim_domain}) {
    @dkim_raw = ($args{dkim_domain});
  }

  my @dkim_domains;
  my %dkim_org_set;
  for my $d (@dkim_raw) {
    next unless defined $d && length $d;
    my $ld = lc $d;
    $ld =~ s/^\s+|\s+$//g;
    push @dkim_domains, $ld;
    my ($dorg) = extract_org_domain($ld);
    $dkim_org_set{$dorg} = 1 if $dorg;
  }

  # Auth status (SPF/DKIM/DMARC)
  my $spf_status   = lc($args{spf_status}   // '');
  my $dkim_status  = lc($args{dkim_status}  // '');
  my $dmarc_status = lc($args{dmarc_status} // '');
  my $auth_passed  = ($dmarc_status eq 'pass' || ($spf_status eq 'pass' && $dkim_status eq 'pass')) ? 1 : 0;

  #---------------------------------------------------------------------------
  # Layer 1: Email-in-Display-Name Mismatch (Zero Config)
  #---------------------------------------------------------------------------
  if ($display_name =~ /([\w.+-]+\@([\w-]+\.[\w.-]+))/) {
    my $embedded_email  = lc $1;
    my ($display_org)   = extract_org_domain($2);
    if ($display_org && $from_org && $display_org ne $from_org) {
      my $reason = "email-in-display-name mismatch: display_email=\"$embedded_email\" display_domain=\"$display_org\" got=\"$from_org\"";
      return {
        status         => 'FAIL',
        action         => 'reject',
        layer          => 1,
        classification => 'Display-Name Spoof',
        reason         => $reason,
        header         => "X-MAPS-Spoof-Check: FAIL (Layer 1: $reason)",
      };
    }
    # If display_domain matches from_org, it is not spoofing another domain
    return {
      status => 'PASS',
      action => 'pass',
      layer  => 1,
      reason => 'email_in_display_name_match',
      header => "X-MAPS-Spoof-Check: PASS (Layer 1: display_domain=\"$display_org\" matches from_domain=\"$from_org\")",
    };
  }

  #---------------------------------------------------------------------------
  # Layer 2: Auto-Seeded Display-Name History in MAPS DB
  #---------------------------------------------------------------------------
  my $norm = normalize_display_name($display_name);
  if (defined $norm && $dbh) {
    my @active = $self->get_active_domains($norm, dbh => $dbh, now => $args{now});

    # Exclude freemail providers from corporate trust bindings to prevent
    # human-name collisions (e.g., two different people named "John Smith").
    my @corp_records = grep { !is_freemail($_->{org_domain}) } @active;

    if (@corp_records) {
      my %trusted_domains = map { $_->{org_domain} => $_ } @corp_records;

      # Check if from_org or any verified DKIM d= domain is in the trusted set
      my $matched_domain;
      if ($trusted_domains{$from_org}) {
        $matched_domain = $from_org;
      } elsif ($dkim_status ne 'fail') {
        for my $dorg (keys %dkim_org_set) {
          if ($trusted_domains{$dorg}) {
            $matched_domain = $dorg;
            last;
          }
        }
      }

      if ($matched_domain) {
        return {
          status => 'PASS',
          action => 'pass',
          layer  => 2,
          reason => 'historical_match',
          header => "X-MAPS-Spoof-Check: PASS (Layer 2: display_name=\"$norm\" matched=\"$matched_domain\")",
        };
      }

      my $expected_str = join(',', sort keys %trusted_domains);

      # Section 3.2: TLD Migration / SLD Continuity Check
      my %historical_slds = map { $_->{sld_label} => 1 } grep { $_->{sld_label} } @corp_records;
      if ($from_sld && $historical_slds{$from_sld} && $auth_passed) {
        my @tokens = extract_non_noise_tokens($display_name);
        my $concat = join('', @tokens);
        my $sld_matches_name = 0;
        for my $tok (@tokens, ($concat ? $concat : ())) {
          if ($tok eq $from_sld || index($from_sld, $tok) >= 0 || index($tok, $from_sld) >= 0) {
            $sld_matches_name = 1;
            last;
          }
        }

        if ($sld_matches_name) {
          if ($self->{auto_learn_tld}) {
            $self->seed_display_name(
              dbh          => $dbh,
              display_name => $display_name,
              domain       => $from_org,
              source       => 'ham_train',
              now          => $args{now},
            );
          }
          my $reason = "TLD migration detected for display_name=\"$norm\" sld=\"$from_sld\" expected=\"$expected_str\" got=\"$from_org\"";
          return {
            status        => 'WARN',
            action        => 'warn',
            layer         => 2,
            tld_migration => 1,
            reason        => $reason,
            header        => "X-MAPS-Spoof-Check: WARN (Layer 2: $reason)",
          };
        }
      }

      my $reason = "display_name=\"$norm\" expected=\"$expected_str\" got=\"$from_org\"";
      return {
        status         => 'FAIL',
        action         => 'reject',
        layer          => 2,
        classification => 'Historical Display-Name Impersonation',
        reason         => $reason,
        header         => "X-MAPS-Spoof-Check: FAIL (Layer 2: $reason)",
      };
    }
  }

  #---------------------------------------------------------------------------
  # Layer 3: Display-Name-to-Domain Token Overlap Heuristic (Zero Config)
  #---------------------------------------------------------------------------
  if (is_freemail($from_org) && looks_like_personal_name($display_name)) {
    return {
      status => 'PASS',
      action => 'pass',
      layer  => 3,
      reason => 'freemail_personal_name',
      header => "X-MAPS-Spoof-Check: PASS (Layer 3: freemail personal name skipped)",
    };
  }

  my @tokens = extract_non_noise_tokens($display_name);
  if (!@tokens) {
    return {
      status => 'PASS',
      action => 'pass',
      layer  => 3,
      reason => 'no_non_noise_tokens',
      header => 'X-MAPS-Spoof-Check: PASS (Layer 3: no non-noise tokens)',
    };
  }

  my $concat = join('', @tokens);
  my @candidates = ($from_domain, $from_org);
  push @candidates, $rp_domain, $rp_org if $rp_domain;
  push @candidates, @dkim_domains, keys %dkim_org_set if @dkim_domains;

  # Deduplicate non-empty candidate domains
  my %seen_cand;
  @candidates = grep { defined $_ && length $_ && !$seen_cand{$_}++ } @candidates;

  my @search_terms = (@tokens);
  push @search_terms, $concat if @tokens > 1;

  for my $cand (@candidates) {
    for my $term (@search_terms) {
      if (index($cand, $term) >= 0) {
        return {
          status => 'PASS',
          action => 'pass',
          layer  => 3,
          reason => "token_overlap:$term->$cand",
          header => "X-MAPS-Spoof-Check: PASS (Layer 3: token=\"$term\" matched domain=\"$cand\")",
        };
      }
    }
  }

  my $tok_list = join(',', @tokens);
  my $reason   = "display_name=\"$display_name\" tokens=[$tok_list] matched zero domains (from=\"$from_domain\")";
  return {
    status         => 'FAIL',
    action         => $self->{layer3_action},
    layer          => 3,
    score          => $self->{layer3_score},
    classification => 'Brand Impersonation Heuristic',
    reason         => $reason,
    header         => "X-MAPS-Spoof-Check: FAIL (Layer 3: $reason)",
  };
}

#-------------------------------------------------------------------------------
# Utility: Inject diagnostic header into raw RFC 5322 message string
#-------------------------------------------------------------------------------
sub inject_header {
  my ($raw_msg, $header_line) = @_;
  return $raw_msg unless defined $raw_msg && defined $header_line && length $header_line;

  $header_line =~ s/[\r\n]+$//;

  # Preserve leading mbox "From " line if present
  if ($raw_msg =~ /^(From\s+\S+[^\n]*\r?\n)(.*)$/s) {
    return $1 . $header_line . "\n" . $2;
  }
  return $header_line . "\n" . $raw_msg;
}

1;
