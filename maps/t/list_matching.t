#!/usr/bin/perl
use strict;
use warnings;
use Test::More tests => 8;
use FindBin qw($Bin);
use lib "$Bin/../lib";

use MAPS;

ok (
  (MAPS::_list_entry_matches ({pattern => 'privacy+noreply', domain => 'inmar.com'}, 'privacy+noreply@inmar.com'))[0],
  'Exact match with + in local-part matches'
);

ok (
  !(MAPS::_list_entry_matches ({pattern => 'privacy+noreply', domain => 'inmar.com'}, 'privacynoreply@inmar.com'))[0],
  '+ in local-part is literal, not a regex quantifier'
);

ok (
  (MAPS::_list_entry_matches ({pattern => 'privacy+noreply', domain => 'inmar.com'}, 'PRIVACY+NOREPLY@inmar.com'))[0],
  'Case-insensitive match with + in local-part'
);

ok (
  (MAPS::_list_entry_matches ({pattern => 'user\\+tag', domain => 'example.com'}, 'user+tag@example.com'))[0],
  'Pre-escaped \\+ in pattern still matches'
);

ok (
  (MAPS::_list_entry_matches ({pattern => '*', domain => 'example.com'}, 'anyone@example.com'))[0],
  'Leading * wildcard matches'
);

ok (
  (MAPS::_list_entry_matches ({pattern => '', domain => 'ti.com'}, 'user@ti.com'))[0],
  'Domain-only rule matches exact domain'
);

ok (
  !(MAPS::_list_entry_matches ({pattern => '', domain => 'ti.com'}, 'user@tixcom.com'))[0],
  'Domain-only rule does not match different domain'
);

ok (
  (MAPS::_list_entry_matches ({pattern => 'mailer-daemon', domain => undef}, 'mailer-daemon@example.com'))[0],
  'Pattern without domain terminates at @'
);
