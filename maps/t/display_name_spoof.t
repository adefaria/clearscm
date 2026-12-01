#!/usr/bin/perl
################################################################################
#
# File:         display_name_spoof.t
# Description:  Unit and integration tests for 3-Layer Display-Name Spoof &
#               Brand-Impersonation Detection (MAPS::Filter::DisplayNameSpoof
#               and MAPS integration).
#
################################################################################
use strict;
use warnings;

use Test::More;
use DBI;
use FindBin;

use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/../../lib";

use MAPS::Filter::DisplayNameSpoof qw(
  extract_org_domain
  parse_from_header
  parse_address_list
  normalize_display_name
  is_freemail
  looks_like_personal_name
  extract_non_noise_tokens
  inject_header
);
use MAPS qw(DeleteEmail FindEmail GetEmail ReadMsg SeedDisplayNameDomain SpoofMsg);

# Helper to create an isolated test DB handle (SQLite :memory: if installed,
# otherwise an isolated MariaDB/MySQL TEMPORARY TABLE session that never touches
# production display_name_domains rows).
sub create_isolated_dbh {
  if (eval { require DBD::SQLite; 1 }) {
    my $mem = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', {
      RaiseError => 1,
      PrintError => 0,
    });
    MAPS::Filter::DisplayNameSpoof->ensure_schema($mem);
    return $mem;
  }

  my $dbserver = $ENV{MAPS_SERVER} || 'localhost';
  my $tmp_dbh  = DBI->connect("dbi:mysql:database=MAPS;host=$dbserver", 'maps', 'spam', {
    RaiseError => 1,
    PrintError => 0,
  });
  $tmp_dbh->do(q{
    CREATE TEMPORARY TABLE display_name_domains (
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
  return $tmp_dbh;
}

my $dbh = create_isolated_dbh();

my $filter = MAPS::Filter::DisplayNameSpoof->new(
  dbh      => $dbh,
  ttl_days => 540,
);

my $fixed_now = 1796000000;    # Fixed epoch for deterministic TTL testing

#-------------------------------------------------------------------------------
# 1. Organizational Domain & Header Parsing Helpers
#-------------------------------------------------------------------------------
{
  my ($org1, $sld1) = extract_org_domain('mail.interactivebrokers.com');
  is($org1, 'interactivebrokers.com', 'eTLD+1 extracted for subdomain');
  is($sld1, 'interactivebrokers',     'SLD label extracted for .com');

  my ($org2, $sld2) = extract_org_domain('alerts@notify.acme.co.uk');
  is($org2, 'acme.co.uk', 'eTLD+1 extracted for multi-part public suffix .co.uk');
  is($sld2, 'acme',       'SLD label extracted for .co.uk');

  is(normalize_display_name('"Interactive Brokers, LLC"'),
    'interactive brokers llc', 'Normalized corporate display name with quotes and punctuation');
  is(normalize_display_name('Support'), undef, 'Generic single-word role name ignored');
  is(normalize_display_name('Hello!'),  undef, 'Generic single-word greeting ignored');

  my ($dn, $addr, $dom) = parse_from_header('"support@ibkr.com" <evil@foo.com>');
  is($dn,   'support@ibkr.com', 'Parsed embedded email display name');
  is($addr, 'evil@foo.com',     'Parsed actual angle-bracket sender address');
  is($dom,  'foo.com',          'Parsed actual sender domain');
}

#-------------------------------------------------------------------------------
# 2. Layer 1: Email-in-Display-Name Mismatch
#-------------------------------------------------------------------------------
{
  my $res_fail = $filter->evaluate(
    from_header  => '"support@ibkr.com" <evil@foo.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_fail->{status}, 'FAIL',   'Layer 1 flags email-in-display-name mismatch');
  is($res_fail->{layer},  1,        'Classified at Layer 1');
  is($res_fail->{action}, 'reject', 'Layer 1 action is reject');
  like($res_fail->{header}, qr/^X-MAPS-Spoof-Check: FAIL \(Layer 1:.*ibkr\.com.*foo\.com/i,
    'Layer 1 diagnostic header contains expected and actual domains');

  my $res_pass = $filter->evaluate(
    from_header  => '"support@ibkr.com" <alerts@mail.ibkr.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_pass->{status}, 'PASS', 'Layer 1 allows matching org domain across subdomains');
}

#-------------------------------------------------------------------------------
# 3. Layer 2: Historical Display-Name Mismatch & Multi-Domain Coexistence
#-------------------------------------------------------------------------------
{
  ok($filter->seed_display_name(
    display_name => '"Interactive Brokers, LLC"',
    domain       => 'mail.interactivebrokers.com',
    source       => 'whitelist',
    now          => $fixed_now - 86400,
  ), 'Seeded Interactive Brokers LLC -> interactivebrokers.com');

  # Spoof attempt from evil.com
  my $res_spoof = $filter->evaluate(
    from_header  => '"Interactive Brokers, LLC" <alerts@evil.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_spoof->{status}, 'FAIL',   'Layer 2 catches historical display-name impersonation');
  is($res_spoof->{layer},  2,        'Classified at Layer 2');
  is($res_spoof->{action}, 'reject', 'Layer 2 mismatch action is reject');
  like(
    $res_spoof->{header},
    qr/X-MAPS-Spoof-Check: FAIL \(Layer 2: display_name="interactive brokers llc" expected="interactivebrokers\.com" got="evil\.com"\)/,
    'Layer 2 diagnostic header matches specification format'
  );

  # Legitimate subdomain match
  my $res_legit = $filter->evaluate(
    from_header  => 'Interactive Brokers LLC < statements@notify.interactivebrokers.com >',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_legit->{status}, 'PASS', 'Layer 2 passes legitimate subdomain of trusted org domain');
  is($res_legit->{layer},  2,      'Matched at Layer 2');

  # Multi-domain set coexistence (interactivebrokers.com + ibkr.com)
  $filter->seed_display_name(
    display_name => 'Interactive Brokers, LLC',
    domain       => 'ibkr.com',
    source       => 'outbound',
    now          => $fixed_now,
  );
  my $res_ibkr = $filter->evaluate(
    from_header  => '"Interactive Brokers, LLC" <trading@ibkr.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_ibkr->{status}, 'PASS', 'Layer 2 allows second coexisting org domain ibkr.com');
}

#-------------------------------------------------------------------------------
# 4. Section 3.2: TLD Migration / SLD Continuity
#-------------------------------------------------------------------------------
{
  $filter->seed_display_name(
    display_name => 'Acme Corp',
    domain       => 'acme.com',
    source       => 'whitelist',
    now          => $fixed_now - 1000,
  );

  # Legitimate TLD migration acme.com -> acme.ai with passing SPF/DKIM/DMARC
  my $res_mig = $filter->evaluate(
    from_header  => '"Acme Corp" <hello@acme.ai>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_mig->{status}, 'WARN', 'TLD migration acme.com -> acme.ai downgraded to WARN');
  is($res_mig->{action}, 'warn', 'TLD migration is not hard-rejected');
  ok($res_mig->{tld_migration}, 'tld_migration flag set');

  # Lookalike burner domain acme-verify-login.xyz must STILL hard-fail
  my $res_burner = $filter->evaluate(
    from_header  => '"Acme Corp" <security@acme-verify-login.xyz>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($res_burner->{status}, 'FAIL',   'Lookalike burner domain acme-verify-login.xyz hard-fails');
  is($res_burner->{action}, 'reject', 'Lookalike burner domain is rejected');

  # Unauthenticated acme.ai must NOT get TLD migration downgrade
  my $res_unauth = $filter->evaluate(
    from_header  => '"Acme Corp" <hello@acme.ai>',
    spf_status   => 'none',
    dkim_status  => 'none',
    dmarc_status => 'none',
    now          => $fixed_now,
  );
  is($res_unauth->{status}, 'FAIL', 'Unauthenticated TLD migration is rejected');
}

#-------------------------------------------------------------------------------
# 5. Section 3.3: Buyout Recovery & Whitelist-Over-Nulllist Precedence
#-------------------------------------------------------------------------------
{
  $filter->seed_display_name(
    display_name => 'OldBrand',
    domain       => 'oldbrand.com',
    source       => 'whitelist',
    now          => $fixed_now - 5000,
  );

  # Before buyout whitelisting, OldBrand from newparent.com fails Layer 2
  my $before = $filter->evaluate(
    from_header  => '"OldBrand" <updates@newparent.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($before->{status}, 'FAIL', 'Before buyout whitelisting, newparent.com is blocked by Layer 2');

  # Explicit whitelist immediately overrides spoof filter
  my $whitelisted_override = $filter->evaluate(
    from_header    => '"OldBrand" <updates@newparent.com>',
    is_whitelisted => 1,
    now            => $fixed_now,
  );
  is($whitelisted_override->{status}, 'PASS', 'Whitelist-over-nulllist precedence bypasses spoof check');

  # Whitelisting/rescuing OldBrand from newparent.com upserts newparent.com into allowed set
  $filter->seed_display_name(
    display_name => 'OldBrand',
    domain       => 'newparent.com',
    source       => 'whitelist',
    now          => $fixed_now,
  );

  my $after = $filter->evaluate(
    from_header  => '"OldBrand" <billing@mail.newparent.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($after->{status}, 'PASS', 'After whitelisting buyout domain, newparent.com passes Layer 2');
}

#-------------------------------------------------------------------------------
# 6. Section 3.4: TTL / Staleness Decay (18 Months / 540 Days)
#-------------------------------------------------------------------------------
{
  $filter->seed_display_name(
    display_name => 'Ancient Corp',
    domain       => 'ancientcorp.com',
    source       => 'outbound',
    now          => $fixed_now - (600 * 86400),    # 600 days old (> 540 day TTL)
  );

  my $stale_res = $filter->evaluate(
    from_header  => '"Ancient Corp" <hello@ancient-rebrand.io>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($stale_res->{status}, 'PASS', 'Stale Layer 2 record (>540 days) decays and passes Layer 3 token match');
  is($stale_res->{layer},  3,      'Evaluated by Layer 3 instead of stale Layer 2');
}

#-------------------------------------------------------------------------------
# 7. Freemail Human-Name Collision Protection
#-------------------------------------------------------------------------------
{
  # Seed attempt with freemail is ignored by default
  is($filter->seed_display_name(
    display_name => 'John Smith',
    domain       => 'gmail.com',
    source       => 'whitelist',
    now          => $fixed_now,
  ), 0, 'seed_display_name skips freemail domains to prevent human-name lock-in');

  # Even if a freemail row exists in DB, Layer 2 and Layer 3 must not false-positive
  $filter->seed_display_name(
    display_name   => 'John Smith',
    domain         => 'gmail.com',
    source         => 'whitelist',
    allow_freemail => 1,
    now            => $fixed_now,
  );

  my $freemail1 = $filter->evaluate(
    from_header  => '"John Smith" <jsmith1@gmail.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($freemail1->{status}, 'PASS', 'John Smith <jsmith1@gmail.com> passes without false positive');

  my $freemail2 = $filter->evaluate(
    from_header  => '"John Smith" <jsmith2@gmail.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($freemail2->{status}, 'PASS', 'Second John Smith <jsmith2@gmail.com> passes without false positive');

  my $freemail3 = $filter->evaluate(
    from_header  => '"John Smith" <completely.different@yahoo.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($freemail3->{status}, 'PASS', 'John Smith on yahoo.com also passes without false positive');

  # Corporate brand spoofing FROM a freemail address must STILL be caught!
  my $corp_on_freemail = $filter->evaluate(
    from_header  => '"PayPal Security" <urgent.verify99@gmail.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($corp_on_freemail->{status}, 'FAIL', 'Brand impersonation from freemail (PayPal Security) is caught');
}

#-------------------------------------------------------------------------------
# 8. Layer 3: Display-Name-to-Domain Token Overlap Heuristic
#-------------------------------------------------------------------------------
{
  # Unseeded brand passing token overlap (concatenated tokens match domain)
  my $l3_pass = $filter->evaluate(
    from_header  => '"Charles Schwab" <alerts@schwab.com>',
    spf_status   => 'pass',
    dkim_status  => 'pass',
    dmarc_status => 'pass',
    now          => $fixed_now,
  );
  is($l3_pass->{status}, 'PASS', 'Layer 3 passes when brand token matches from_domain');
  is($l3_pass->{layer},  3,      'Evaluated at Layer 3');

  # Unseeded Interactive Brokers on fresh DB
  my $fresh_dbh = create_isolated_dbh();
  my $fresh_flt = MAPS::Filter::DisplayNameSpoof->new(dbh => $fresh_dbh);

  my $ib_pass = $fresh_flt->evaluate(
    from_header => '"Interactive Brokers" <alerts@interactivebrokers.com>',
  );
  is($ib_pass->{status}, 'PASS', 'Layer 3 passes "Interactive Brokers" <alerts@interactivebrokers.com>');

  my $ib_fail = $fresh_flt->evaluate(
    from_header => '"Interactive Brokers" <alerts@xyz-verify.com>',
  );
  is($ib_fail->{status}, 'FAIL',       'Layer 3 flags "Interactive Brokers" <alerts@xyz-verify.com>');
  is($ib_fail->{layer},  3,            'Classified at Layer 3');
  is($ib_fail->{action}, 'quarantine', 'Layer 3 default action is quarantine');
  like($ib_fail->{header}, qr/^X-MAPS-Spoof-Check: FAIL \(Layer 3:/, 'Layer 3 diagnostic header generated');
}

#-------------------------------------------------------------------------------
# 9. Outbound Header Seeding & MAPS ReadMsg / Header Injection Integration
#-------------------------------------------------------------------------------
{
  my $seeded_cnt = $filter->seed_from_headers(
    headers => [
      '"Vanguard Client Services" <service@vanguard.com>, "Jane Doe" <jane@gmail.com>',
      '"Fidelity Investments" <notify@mail.fidelity.com>',
    ],
    source => 'outbound',
    now    => $fixed_now,
  );
  is($seeded_cnt, 2, 'seed_from_headers seeded 2 corporate recipients and skipped gmail.com');

  my $raw_email = <<'EOM';
From bounce@random-vps.com Mon Nov 30 08:00:00 2026
Return-Path: <bounce@random-vps.com>
DKIM-Signature: v=1; a=rsa-sha256; d=random-vps.com; s=default; b=abc123
From: "Interactive Brokers" <alerts@random-vps.com>
To: "Andrew DeFaria" <andrew@defaria.com>
Cc: "Partner Corp" <contact@partnercorp.io>
Subject: Urgent Account Verification

Please verify your account.
EOM

  open my $fh, '<', \$raw_email or die "Cannot open scalar fh: $!";
  my %info = ReadMsg($fh, 1);
  close $fh;

  is($info{sender},      'alerts@random-vps.com',                      'ReadMsg extracted actual sender');
  is($info{return_path}, '<bounce@random-vps.com>',                    'ReadMsg extracted Return-Path');
  is_deeply($info{dkim_domains}, ['random-vps.com'],                   'ReadMsg extracted DKIM d= domain');
  like($info{cc_raw}, qr/Partner Corp/,                                'ReadMsg preserved raw Cc header');

  my $injected = inject_header($info{data}, 'X-MAPS-Spoof-Check: FAIL (Layer 2: test)');
  like($injected, qr/\AFrom bounce\@random-vps\.com[^\n]*\nX-MAPS-Spoof-Check: FAIL \(Layer 2: test\)\nReturn-Path:/,
    'inject_header inserts diagnostic header cleanly below mbox From_ line');

  require MAPSLog;
  ok((grep { $_ eq 'spoof' } @MAPSLog::Types), '@MAPSLog::Types includes dedicated spoof category');

  require MAPSWeb;
  my %parsed_hdr = MAPSWeb::ParseEmail(
    'From: "Acme Corp" <alerts@new-acme-domain.io>',
    'To: andrew@defaria.com',
    'Subject: Domain Transition Notice',
    'X-MAPS-Spoof-Check: FAIL (Layer 2: display_name="acme corp" expected="acme.com" got="new-acme-domain.io")',
    '',
  );
  like($parsed_hdr{Spoof}, qr/^FAIL \(Layer 2:/, 'MAPSWeb::ParseEmail extracts X-MAPS-Spoof-Check header for display.cgi');

  # Verify SpoofMsg holds the message in MAPS.email and logs type='spoof'
  my $test_spoof_sender = 'spoof-hold-test-' . $$ . '@rebranded-corp.example';
  eval {
    SpoofMsg(
      userid       => 'andrew',
      sender       => $test_spoof_sender,
      subject      => 'Corporate Domain Move Test',
      spoof_report => 'X-MAPS-Spoof-Check: FAIL (Layer 2: test hold)',
      data         => $injected,
    );

    FindEmail(userid => 'andrew', sender => $test_spoof_sender);
    my $held_email = GetEmail();
    ok($held_email && $held_email->{subject} eq 'Corporate Domain Move Test',
      'SpoofMsg holds spoofed email in MAPS.email for inspection/whitelisting');

    my $spoof_log_cnt = $MAPS::db->count('log', "userid='andrew' and type='spoof' and sender='$test_spoof_sender'");
    is($spoof_log_cnt, 1, 'SpoofMsg logs entry under type=spoof');
  };
  my $spoof_test_err = $@;
  DeleteEmail(userid => 'andrew', sender => $test_spoof_sender);
  $MAPS::db->delete('log', "userid='andrew' and sender='$test_spoof_sender'");
  is($spoof_test_err, '', 'SpoofMsg integration test ran cleanly without errors');
}

done_testing();
