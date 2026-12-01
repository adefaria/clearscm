#################################################################################
#
# File:         $RCSfile: MAPSWeb.pm,v $
# Revision:     $Revision: 1.1 $
# Description:  Routines for generating portions of MAPSWeb
# Author:       Andrew@DeFaria.com
# Created:      Fri Nov 29 14:17:21  2002
# Modified:     $Date: 2013/06/12 14:05:47 $
# Language:     perl
#
# (c) Copyright 2000-2006, Andrew@DeFaria.com, all rights reserved.
#
################################################################################
package MAPSWeb;

use strict;
use warnings;

use base qw(Exporter);

use DateUtils;

use MIME::Parser;
use MIME::Words qw(:all);

use MAPS;
use MAPSLog;
use Encode;

use CGI
  qw(:standard *table start_Tr end_Tr start_div end_div start_table end_table escape);

our @EXPORT = qw(
  DebugWeb
  DisplayError
  Footing
  Heading
  MakeButtons
  GetMessageDisplay
  NavigationBar
  DisplayPopup
);

our $HeaderPrinted = 0;

sub ParseEmail(@) {
  my (@header) = @_;

  my %header;

  # First output the header information. Note we'll skip uninteresting stuff
  for (@header) {
    last if ($_ eq '' || $_ eq "\cM");

    # Escape "<" and ">"
    s/\</\&lt\;/;
    s/\>/\&gt\;/;

    if (/^from:\s*(.*)/i) {
      $header{From} = $1;
    } elsif (/^subject:\s*(.*)/i) {
      $header{Subject} = $1;
    } elsif (/^date:\s*(.*)/i) {
      $header{date} = $1;
    } elsif (/^To:\s*(.*)/i) {
      $header{to} = $1;
    } elsif (/^X-MAPS-Spoof-Check:\s*((?:FAIL|WARN).*)/i) {
      $header{Spoof} = $1;
    } elsif (/^Content-Transfer-Encoding: base64/) {
      $header{base64} = 1;
    }    # if
  }    # for

  return %header;
}    # ParseEmail

sub GetMessageDisplay(%) {
  my (%params) = @_;

  my $userid       = $params{userid};
  my $sender       = $params{sender};
  my $msg_date     = $params{msg_date};
  my $table_name   = $params{table_name}   || 'message';
  my $header_color = $params{header_color} || '#4285f4';
  my $report_type  = $params{type}         || 'returned';

  # Find unique message using $date
  my ($err, $msg) = MAPS::FindEmail (
    userid    => $userid,
    sender    => $sender,
    timestamp => $msg_date,
  );

  my $rec = MAPS::GetEmail;

  unless ($rec && defined $rec->{data}) {
    return p ({-class => 'msg-error', -style => 'color: #ff4444; font-size: 16px; text-align: center; padding: 20px; font-weight: bold;'}, "No message content available for this entry.");
  }

  my $parser = MIME::Parser->new ();

  # For some strange reason MIME::Parser has started having some problems
  # with writing out tmp files...
  $parser->output_to_core (1);
  $parser->tmp_to_core    (1);

  my $entity = $parser->parse_data ($rec->{data});

  my %header = ParseEmail @{($entity->header)[0]};

  my $html = p . "\n";
  $html .= start_table ({
      -align       => "center",
      -id          => $table_name,
      -border      => 0,
      -cellspacing => 0,
      -cellpadding => 0,
      -width       => "100%"
    }
  );
  $html .= start_table ({
      -align       => "center",
      -border      => 0,
      -cellspacing => 1,
      -cellpadding => 0,
      -width       => "100%"
    }
  ) . "\n";
  $html .= "<tbody><tr><td>\n";
  $html .= start_table ({
      -align       => "center",
      -border      => 0,
      -cellspacing => 0,
      -cellpadding => 2,
      -class       => 'msg-table-inner',
      -width       => "100%"
    }
  ) . "\n";

  for (keys (%header)) {
    next if /base64/;

    my $str = '';
    for my $part (decode_mimewords ($header{$_})) {
      my ($text, $charset) = @$part;

      if ($charset) {
        eval {$text = decode ($charset, $text)};
      } else {

        # Try UTF-8 decoding for raw words
        eval {$text = decode ('UTF-8', $text, Encode::FB_CROAK);};
      }
      $str .= $text;
    } ## end for my $part (decode_mimewords...)

    if ($_ =~ /^(To|From|Cc)$/i) {
      $str =~
s/([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,6})/<a href="mailto:$1" style="text-decoration: underline;">$1<\/a>/g;
      
      if ($_ =~ /^From$/i) {
        my $js_sender = $sender;
        $js_sender =~ s/'/\\'/g;
        $str .= qq{ &nbsp;<button id="report-phishing-btn" onclick="confirmReportPhishing('$js_sender')" class="modal-btn" style="background-color: #4285f4; color: white; border: none; margin: 0 0 0 10px; padding: 4px 12px; border-radius: 5px; font-size: 0.85em; font-weight: bold; box-shadow: 0 2px 4px rgba(0,0,0,0.2);">Report Phishing</button>};
      }
    } elsif ($_ =~ /^(?:X-MAPS-Spoof-Check|Spoof)$/i) {
      my $safe_str = $str;
      if ($str =~ /^\s*FAIL/i) {
        $str = qq{<span style="background:#fce8e6; color:#a50e0e; padding:2px 8px; border-radius:4px; font-weight:bold;">&#9888; $safe_str</span>};
      } elsif ($str =~ /^\s*WARN/i) {
        $str = qq{<span style="background:#fef7e0; color:#b06000; padding:2px 8px; border-radius:4px; font-weight:bold;">&#9888; $safe_str</span>};
      }
    }

    $html .= Tr ([
        th ({
            -align => 'right',
            -class => 'tableheader',
            -width => "8%",
          },
          ucfirst "$_:"
          )
          . "\n"
          . td ({-class => 'tabledata'}, $str)
      ]
    );
  }    # for

  $html .= end_table;
  $html .= "</td></tr>";
  $html .= end_table;

  my $safe_sender = escape ($sender);
  my $safe_date   = escape ($msg_date);

  $html .= qq{<iframe id="msg_frame"
                   src="display.cgi?sender=$safe_sender;msg_date=$safe_date;view=body"
                   width="100%"
                   height="600"
                   frameborder="0"
                   class="iframe-body"
                   sandbox="allow-same-origin allow-scripts">
           </iframe>
<script>
(function() {
    function init() {
        try {
            var iframe = document.getElementById('msg_frame');
            if (!iframe) return;

            function attachListener() {
                try {
                    var doc = iframe.contentDocument || iframe.contentWindow.document;
                    if (!doc || !doc.body) return;

                    if (doc.body.getAttribute('data-listener-attached')) return;
                    
                    doc.addEventListener('click', function(e) {
                        var target = e.target.closest('a');
                        if (target && target.hasAttribute('title') && !target.hasAttribute('href')) {
                             e.preventDefault();
                             e.stopPropagation();
                             var url = target.getAttribute('title');

                             // Calculate absolute position
                             var rect = iframe.getBoundingClientRect();
                             var x = rect.left + e.clientX;
                             var y = rect.top + e.clientY;
                             
                             if (navigator.clipboard) {
                                 navigator.clipboard.writeText(url).then(function() {
                                     showToast('Link copied', false, x, y);
                                 }, function(err) {
                                     fallbackCopy(url, x, y);
                                 });
                             } else {
                                 fallbackCopy(url, x, y);
                             }
                        }
                    }, true); 
                    
                    doc.body.setAttribute('data-listener-attached', 'true');
                } catch(e) {
                    console.error('Cannot access iframe content', e);
                }
            }

            // Attempt immediately
            attachListener();

            // Re-attach on iframe load (navigation)
            iframe.addEventListener('load', function() {
                setTimeout(attachListener, 200);
            });
            
        } catch(e) {
            console.error("Init failed", e);
        }
    }

    if (document.readyState === 'complete' || document.readyState === 'interactive') {
        init();
    } else {
        window.addEventListener('load', init);
    }
    
    // Theme synchronization
    var observer = new MutationObserver(function(mutations) {
        mutations.forEach(function(mutation) {
            if (mutation.type === "attributes" && mutation.attributeName === "data-theme") {
                var theme = document.documentElement.getAttribute('data-theme');
                var iframe = document.getElementById('msg_frame');
                if (iframe) {
                     try {
                         var doc = iframe.contentDocument || iframe.contentWindow.document;
                         if (doc && doc.documentElement) {
                             if (theme) {
                                 doc.documentElement.setAttribute('data-theme', theme);
                             } else {
                                 doc.documentElement.removeAttribute('data-theme');
                             }
                         }
                     } catch(e) { /* ignore */ }
                }
            }
        });
    });
    
    observer.observe(document.documentElement, {
        attributes: true,
        attributeFilter: ['data-theme']
    });
})();

function fallbackCopy(text, x, y) {
  var textArea = document.createElement("textarea");
  textArea.value = text;
  textArea.style.position = "fixed";
  textArea.style.left = "-9999px";
  document.body.appendChild(textArea);
  textArea.focus();
  textArea.select();
  try {
    var successful = document.execCommand('copy');
    if (successful) {
      showToast('Link copied', false, x, y);
    } else {
      showToast('Unable to copy/paste link', true, x, y);
    }
  } catch (err) {
    showToast('Unable to copy link', true, x, y);
  }
  document.body.removeChild(textArea);
}

function showToast(message, isError, x, y) {
  // Styles for the toast
  var style = document.getElementById('toast-style');
  if (!style) {
      style = document.createElement('style');
      style.id = 'toast-style';
      style.innerHTML = `
        #toast {
          visibility: hidden;
          min-width: 150px; /* Smaller width for cursor popup */
          margin-left: 0; 
          background-color: #4CAF50; /* Green Default */
          color: #fff;
          text-align: center;
          border-radius: 4px;
          padding: 8px 12px; /* Smaller padding */
          position: fixed;
          z-index: 1000;
          font-size: 14px; /* Smaller font */
          opacity: 0;
          transition: opacity 0.3s; 
          box-shadow: 0 4px 8px rgba(0,0,0,0.2);
          pointer-events: none; /* Click-through */
        }
        #toast.error {
            background-color: #F44336;
        }
        #toast.show {
          visibility: visible;
          opacity: 1;
        }
      `;
      document.head.appendChild(style);
  }

  var toast = document.getElementById("toast");
  if (!toast) {
      toast = document.createElement("div");
      toast.id = "toast";
      document.body.appendChild(toast);
  }
  
  // Reset classes and styles
  toast.className = "";
  toast.style.left = "";
  toast.style.top = "";
  toast.style.bottom = "";
  toast.style.transform = "";

  if (x !== undefined && y !== undefined) {
      // Position at cursor
      // Simple logic: position above and centered to the cursor
      // x is clientX, y is clientY
      toast.style.left = x + 'px';
      toast.style.top = (y - 50) + 'px'; // 50px above cursor
      toast.style.transform = "translateX(-50%)";
  } else {
      // Default center bottom
      toast.style.left = "50%";
      toast.style.bottom = "50px";
      toast.style.transform = "translateX(-50%)";
  }

  if (isError) {
      toast.classList.add("error");
  }
  
  toast.classList.add("show");
  toast.innerText = message;
  
  setTimeout(function(){ 
      toast.classList.remove("show"); 
  }, 2000); // Shorter duration for cursor toast
}
</script>};

  $html .= qq{
<script>
function confirmReportPhishing(sender) {
    var overlay = document.createElement('div');
    overlay.className = 'modal-overlay';
    overlay.style.cssText = 'position: fixed; top: 0; left: 0; width: 100%; height: 100%; background: rgba(0,0,0,0.5); z-index: 1000; display: flex; align-items: center; justify-content: center;';
    
    var content = '<div class="modal-content" style="background: white; padding: 20px; border-radius: 8px; max-width: 90%; text-align: center;"><p style="color: black; margin-bottom: 15px;">Are you sure you want to report ' + sender + ' for phishing? This will add the domain to the Null List.</p>';
    content += '<div style="margin-bottom: 20px; text-align: left; display: inline-block;"><label style="color: black; font-size: 14px; cursor: pointer; user-select: none;"><input type="checkbox" id="spamcop_cb" checked style="margin-right: 8px; vertical-align: middle;">Submit report to SpamCop</label></div><br>';
    content += '<button class="modal-btn" style="background-color: #4285f4; color: white; border: none; padding: 8px 16px; border-radius: 5px; font-weight: bold; margin-right: 10px;" onclick="var sc = document.getElementById(\\'spamcop_cb\\') ? (document.getElementById(\\'spamcop_cb\\').checked ? 1 : 0) : 1; this.parentNode.parentNode.remove(); reportPhishing(\\'' + sender + '\\', sc);">Yes</button> ';
    content += '<button class="modal-btn" style="background-color: #555; color: white; border: none; padding: 8px 16px; border-radius: 5px; font-weight: bold; margin-left: 10px;" onclick="this.parentNode.parentNode.remove();">No</button></div>';
    
    overlay.innerHTML = content;
    document.body.appendChild(overlay);
}

function showPhishingErrorModal(htmlMessage, onOkClick) {
    var overlay = document.createElement('div');
    overlay.className = 'modal-overlay';
    overlay.style.cssText = 'position: fixed; top: 0; left: 0; width: 100%; height: 100%; background: rgba(0,0,0,0.5); z-index: 1000; display: flex; align-items: center; justify-content: center;';

    var modal = document.createElement('div');
    modal.className = 'modal-content';
    modal.style.cssText = 'background: white; padding: 20px; border-radius: 8px; max-width: 90%; text-align: center;';

    var p = document.createElement('p');
    p.style.cssText = 'color: black; margin-bottom: 20px;';
    p.innerHTML = htmlMessage;

    var btn = document.createElement('button');
    btn.className = 'modal-btn';
    btn.style.cssText = 'background-color: #d9534f; color: white; border: none; padding: 8px 16px; border-radius: 5px; font-weight: bold;';
    btn.textContent = 'OK';
    btn.onclick = onOkClick;

    modal.appendChild(p);
    modal.appendChild(btn);
    overlay.appendChild(modal);
    document.body.appendChild(overlay);
}

function reportPhishing(sender, includeSpamcop) {
    if (typeof includeSpamcop === 'undefined') { includeSpamcop = 1; }
    var btn = document.getElementById('report-phishing-btn');
    if (btn) {
        btn.disabled = true;
        btn.textContent = 'Reporting...';
        btn.style.opacity = '0.7';
        btn.style.cursor = 'wait';
    }

    var date_only = '$msg_date'.substring(0, 10);
    var report_type = '$report_type';
    var isMobile = navigator.userAgent.match(/(Mobile|Android|iPhone|iPad|iPod)/i);
    var returnUrl = isMobile ? 'maps://view?type=' + report_type + '&date=' + date_only : 'detail.cgi?type=' + report_type + ';date=' + date_only;

    fetch('api.cgi', {
        method: 'POST',
        headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
        body: 'action=report_phishing&userid=' + encodeURIComponent('$userid') + '&sender=' + encodeURIComponent(sender) + '&include_spamcop=' + encodeURIComponent(includeSpamcop)
    })
    .then(function(r) {
        if (!r.ok) {
            throw new Error('HTTP ' + r.status + ' ' + r.statusText);
        }
        return r.json();
    })
    .then(function(data) {
        if (window.MAPSQuickStats && typeof window.MAPSQuickStats.refresh === 'function') {
            window.MAPSQuickStats.refresh();
        }
        var hasProblem = (data.status !== 'success') ||
            (data.stats && (
                (data.stats.mta_status && /^Failed/i.test(data.stats.mta_status)) ||
                (data.stats.dispatch_status && /^Failed/i.test(data.stats.dispatch_status)) ||
                data.stats.spamcop_error
            ));

        if (!hasProblem) {
            window.location.href = returnUrl;
            return;
        }

        var errText = data.message
            ? String(data.message).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/\\n/g, '<br>')
            : 'Unknown error reporting phishing.';
        var processed = data.stats && data.stats.processed > 0;
        if (!processed && btn) {
            btn.disabled = false;
            btn.textContent = 'Report Phishing';
            btn.style.opacity = '';
            btn.style.cursor = '';
        }

        showPhishingErrorModal('<b>Error reporting phishing:</b><br><br>' + errText, function() {
            if (processed) {
                window.location.href = returnUrl;
            } else if (this.parentNode && this.parentNode.parentNode) {
                this.parentNode.parentNode.remove();
            }
        });
    })
    .catch(function(e) {
        if (btn) {
            btn.disabled = false;
            btn.textContent = 'Report Phishing';
            btn.style.opacity = '';
            btn.style.cursor = '';
        }
        var errText = String(e).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
        showPhishingErrorModal('<b>Error reporting phishing:</b><br><br>' + errText, function() {
            if (this.parentNode && this.parentNode.parentNode) {
                this.parentNode.parentNode.remove();
            }
        });
    });
}
</script>
};

  $html .= end_table;

  return $html;
}    # GetMessageDisplay

sub getquickstats(%) {
  my (%params) = @_;

  my %dates = GetStats (
    userid => $params{userid},
    days   => 1,
    date   => $params{date},
  );

  my $date = $params{date};

  for (@Types) {
    $dates{$date}{processed} += $dates{$date}{$_};
  }    # for

  return %dates;
}    # getquickstats

sub displayquickstats($) {
  my ($userid) = @_;

  # Quick stats are today only
  my $today = Today2SQLDatetime;
  my $time  = substr $today, 11;
  my $date  = substr $today, 0, 10;
  my %dates = getquickstats (
    userid => $userid,
    date   => $date
  );

  print start_div {-class => 'quickstats'};
  print h4 {
    -class => 'todaysactivity',
    -align => 'center'
    },
    'Today\'s Activity';

  print p {-id => 'quickstats-asof', -align => 'center', -style => 'font-weight: 400 !important;'},
    'as of ' . FormatTime ($time);

  print start_div {-id => 'quickstats', 'data-date' => $date, 'data-userid' => $userid};

  print start_table {
    -cellspacing => 0,
    -border      => 0,
    -align       => 'center',
    -cellpadding => 2,
  };
  print start_Tr {-align => 'right'};
  print td {
    -class            => 'smalllabel',
    -align            => 'right',
    'data-stat-label' => 'processed',
    },
    'Processed';
  print td {
    -class      => 'smallnumber',
    -align      => 'right',
    'data-stat' => 'processed',
    },
    $dates{$date}{'processed'};
  print td {
    -class          => 'smallnumber',
    -align          => 'right',
    'data-stat-pct' => 'processed',
    },
    'n/a';
  print end_Tr;

  for (@Types) {
    print start_Tr {-align => 'right'};

    my $foo   = $_;
    my $value = $dates{$date}{$_};
    my $percent;

    if ($_ eq 'registered') {
      $percent = 'n/a';
    } else {
      $percent =
        $dates{$date}{processed} == 0
        ? 0
        : $dates{$date}{$_} / $dates{$date}{processed} * 100;
      $percent = sprintf '%5.1f%s', $percent, '%';
    }    # if

    my $report = ucfirst $_;
    $report =~ s/list$//;
    $report =~ s/_/ /g;
    $report = join('&nbsp;', map {ucfirst lc $_} split /\s+/, $report);

    $report = a {-href => "detail.cgi?type=$_;date=$date"}, $report if $value;

    print td ({-class => 'link', 'data-stat-label' => $_}, $report),
      td ({-class => 'smallnumber', 'data-stat' => $_},     $value),
      td ({-class => 'smallnumber', 'data-stat-pct' => $_}, $percent);

    print end_Tr;
  }    # for

  print end_table;
  print end_div;
  print end_div;

  return;
}    # displayquickstats

sub MakeButtons {
  my (%params) = @_;

  my $script = $params{script};
  my $next   = $params{next};
  my $prev   = $params{prev};
  my $lines  = $params{lines};
  my $total  = $params{total};
  my $type   = $params{type};
  my $extra  = $params{extra} || '';

  my $prev_button =
    $prev >= 0
    ? qq(<a href="$script?$extra;next=$prev" accesskey="p" title="Previous" class="nav-button">&lt;</a>)
    : '';

  my $next_button =
    ($next + $lines) < $total
    ? qq(<a href="$script?$extra;next=)
    . ($next + $lines)
    . qq(" accesskey="n" title="Next" class="nav-button">&gt;</a>)
    : '';

  my $buttons = $prev_button;

  my $show_white = (!defined $type || $type ne 'whitelist');
  my $show_black = (!defined $type || $type ne 'blacklist');
  my $show_null  = (!defined $type || $type ne 'nulllist');

  $buttons .=
'<button class="maps-button" type="submit" name="action" value="Whitelist" onClick="return CheckAtLeast1Checked (document.detail);">White</button>&nbsp;'
    if $show_white;
  $buttons .=
'<button class="maps-button" type="submit" name="action" value="Blacklist" onClick="return CheckAtLeast1Checked (document.detail);">Black</button>&nbsp;'
    if $show_black;
  $buttons .=
'<button class="maps-button" type="submit" name="action" value="Nulllist" onClick="return CheckAtLeast1Checked (document.detail);">Null</button>&nbsp;'
    if $show_null;

  $buttons .=
qq(<input class="maps-button" type="submit" name="action" value="Reset" onClick="return ClearAll (document.detail);">);

  return qq(<div align="center" class="toolbar">$buttons$next_button</div>);
}    # MakeButtons

sub Footing(;$) {
  my ($table_name) = @_;

  # General footing (copyright). Note we calculate the current year
  # so that the copyright automatically extends itself.
  my $year = substr ((scalar (localtime)), 20, 4);

  print end_div;    # This div ends "content" which was started in Heading
  print
"<script language='JavaScript1.2'>AdjustTableWidth (\"$table_name\");</script>"
    if $table_name;
  print end_html;

  return;
}    # Footing

sub DebugWeb($) {
  my ($msg) = @_;

  print br, font ({-class => 'error'}, 'DEBUG: '), $msg;

  return;
}    # Debug

sub DisplayPopup($;$) {
  my ($msg, $goback) = @_;

  $msg = escapeHTML ($msg);
  $msg =~ s/\n/<br>/g;

  # Robust back action: Try referrer first, then history
  my $onclick =
    $goback
    ? "if (document.referrer) { window.location.href = document.referrer; } else { history.back(); }"
    : "this.parentNode.parentNode.style.display='none'";

  # Use class-based styles for theming
  print <<EOF;
<div class="modal-overlay">
  <div class="modal-content">
    <p>$msg</p>
    <button class="modal-btn" onclick="$onclick">OK</button>
  </div>
</div>
EOF
  return;
}    # DisplayPopup

sub DisplayError($) {
  my ($errmsg) = @_;

  if (!$HeaderPrinted) {
    print header();
    $HeaderPrinted = 1;
  }

  DisplayPopup ("ERROR: $errmsg", 1);
  print end_html;
  exit 1;
}    # DisplayError

# This subroutine puts out the header for web pages. It is called by
# various cgi scripts thus has a few parameters.
sub Heading($$$$;$$@) {
  my (
    $action,        # One of getcookie, setcookie, unsetcookie
    $userid,        # User id (if setting a cookie)
    $title,         # Title string
    $h1,            # H1 header
    $h2,            # H2 header (optional)
    $table_name,    # Name of table in page, if any
    @scripts
  ) = @_;           # Array of JavaScript scripts to include

  my @java_scripts;
  my $cookie;

  my $css_ver = (stat('/opt/clearscm/maps/css/MAPSStyle.css'))[9] || time;
  my $js_ver  = (stat('/opt/clearscm/maps/JavaScript/QuickStats.js'))[9] || time;

  # Since CheckAddress appears on all pages (well except for the login
  # page) include it by default along with MAPSUtils.js and QuickStats.js
  push @java_scripts, [{
      -language => 'JavaScript1.2',
      -src      => '/maps/JavaScript/MAPSUtils.js'
    }, {
      -language => 'JavaScript1.2',
      -src      => '/maps/JavaScript/CheckAddress.js'
    }, {
      -type     => 'text/javascript',
      -src      => "/maps/JavaScript/QuickStats.js?v=$js_ver"
    }
    ];

  # Add on any additional JavaScripts that the caller wants. Note the
  # odd single element array of hashes but that's what CGI requires!
  # Build up scripts from array
  for (@scripts) {
    push @{$java_scripts[0]}, {
      -language => 'JavaScript1.2',
      -src      => "/maps/JavaScript/$_"
      };
  }    # foreach

  # Add embedded mode detection script
  push @{$java_scripts[0]}, {
    -type => 'text/javascript',
    -code => q{
    (function() {
        var isStandalone = (window === window.top);
        if (isStandalone) {
             var currentUrl = window.location.pathname + window.location.search;
             window.location.href = '/?url=' + encodeURIComponent(currentUrl);
        } else {
            document.documentElement.classList.add('embedded');
            document.addEventListener('DOMContentLoaded', function() {
                document.body.classList.add('embedded');
            });
        }
    })();
      }
  };

  # Add theme support - read from user_theme_override cookie/localStorage
  my $theme = cookie ('user_theme_override') // '';

  # Build the theme init + postMessage listener script
  my $theme_init = $theme ? "'$theme'" : "null";
  push @{$java_scripts[0]}, {
    -type => 'text/javascript',
    -code => qq{
(function () {
    if (window.__mapsThemeLoaded) return;
    window.__mapsThemeLoaded = true;

    var theme = $theme_init;

    // 1. Try localStorage first (more reliable in Brave/Firefox)
    if (!theme) {
        try { theme = localStorage.getItem('user_theme_override'); } catch(e) {}
    }

    // 2. Try cookie
    if (!theme) {
        try {
            var m = document.cookie.match(/(^| )user_theme_override=([^;]+)/);
            if (m) theme = m[2];
        } catch(e) {}
    }

    // 3. Try parent
    if (!theme) {
        try {
            if (window.parent && window.self !== window.top) {
                theme = window.parent.document.documentElement.getAttribute('data-theme');
            }
        } catch(e) {}
    }

    // 4. Fallback to system preference
    if (!theme) {
        try {
            theme = window.matchMedia && window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light';
        } catch(e) {}
    }

    if (theme) {
        try { document.documentElement.setAttribute('data-theme', theme); } catch(e) {}
    }

    // Listen for postMessage theme updates from the parent shell
    window.addEventListener('message', function (event) {
        if (event.data && event.data.type === 'themeChange' && event.data.theme) {
            try { document.documentElement.setAttribute('data-theme', event.data.theme); } catch(e) {}
            if (event.data.save === true) {
                try { localStorage.setItem('user_theme_override', event.data.theme); } catch(e) {}
            } else if (event.data.save === false) {
                try { localStorage.removeItem('user_theme_override'); } catch(e) {}
            }
        }
    });
})();
    }
  };

  # Since Heading is called from various scripts we sometimes need to
  # set a cookie, other times delete a cookie but most times return the
  # cookie.
  if ($action eq 'getcookie') {

    # Get userid from cookie
    $userid = cookie ('MAPSUser');

    if ($userid) {
      $cookie = cookie (
        -name    => 'MAPSUser',
        -value   => $userid,
        -expires => '+30d',
        -path    => '/maps'
      );
    }    # if
  } elsif ($action eq 'setcookie') {
    $cookie = cookie (
      -name    => 'MAPSUser',
      -value   => $userid,
      -expires => '+1y',
      -path    => '/maps'
    );
  } elsif ($action eq 'unsetcookie') {
    $cookie = cookie (
      -name    => 'MAPSUser',
      -value   => '',
      -expires => '-1d',
      -path    => '/maps'
    );
  }    # if

  print header(
    -charset       => 'utf-8',
    -title         => $title,
    -cookie        => $cookie,
    -cache_control => 'no-cache, no-store, must-revalidate',
    -pragma        => 'no-cache',
    -expires       => '0',
  );
  
  $HeaderPrinted = 1;

  if ($table_name) {
    print start_html(
      -title    => $title,
      -author   => 'Andrew\@DeFaria.com',
      -style    => {-src     => "/maps/css/MAPSStyle.css?v=$css_ver"},
      -meta     => {viewport => 'width=device-width, initial-scale=1'},
      -onResize => "AdjustTableWidth (\"$table_name\");",
      -head     => [
        Link ({
            -rel  => 'icon',
            -href => '/maps/MAPS.png',
            -type => 'image/png'
          }
        ),
        Link ({
            -rel  => 'preconnect',
            -href => 'https://fonts.googleapis.com'
          }
        ),
        Link ({
            -rel         => 'preconnect',
            -href        => 'https://fonts.gstatic.com',
            -crossorigin => 'anonymous'
          }
        ),
        Link ({
            -rel  => 'stylesheet',
            -href =>
'https://fonts.googleapis.com/css2?family=Dancing+Script:wght@400;700&family=Inter:wght@400;500;600;700&family=Outfit:wght@500;700&display=swap'
          }
        ),
        Link ({
            -rel  => 'stylesheet',
            -href => '/css/style.css'
          }
        ),
        Link ({
            -rel  => 'shortcut icon',
            -href => '/maps/MAPS.png'
          }
        )
      ],
      -script => @java_scripts
    );
  } else {
    print start_html(
      -title  => $title,
      -author => 'Andrew\@DeFaria.com',
      -style  => {-src     => "/maps/css/MAPSStyle.css?v=$css_ver"},
      -meta   => {viewport => 'width=device-width, initial-scale=1'},
      -head   => [
        Link ({
            -rel  => 'icon',
            -href => '/maps/MAPS.png',
            -type => 'image/png'
          }
        ),
        Link ({
            -rel  => 'preconnect',
            -href => 'https://fonts.googleapis.com'
          }
        ),
        Link ({
            -rel         => 'preconnect',
            -href        => 'https://fonts.gstatic.com',
            -crossorigin => 'anonymous'
          }
        ),
        Link ({
            -rel  => 'stylesheet',
            -href =>
'https://fonts.googleapis.com/css2?family=Dancing+Script:wght@400;700&family=Inter:wght@400;500;600;700&family=Outfit:wght@500;700&display=swap'
          }
        ),
        Link ({
            -rel  => 'stylesheet',
            -href => '/css/style.css'
          }
        ),
        Link ({
            -rel  => 'shortcut icon',
            -href => '/maps/MAPS.png'
          }
        )
      ],
      -script => @java_scripts
    );
  }    # if

  print start_div {class => 'heading'};
  print h2 {
    -align => 'center',
    -class => 'header',
    -style => 'margin-bottom: 0px;'
    },
    escapeHTML ($h1);

  if (defined $h2 && $h2 ne '') {
    print p {
      -align => 'center',
      -style =>
'color: var(--google-red); margin-bottom: 0px; margin-top: 5px; font-weight: normal;'
      },
      escapeHTML ($h2);
  }    # if
  print end_div;

  # Start body content
  print start_div {-class => 'content'};

  return $userid;
}    # Heading

sub NavigationBar($) {
  my ($userid) = @_;

  print start_div {-id => 'leftbar'};

  unless ($userid) {
    print h2({-align => 'center'}, "MAPS $MAPS::VERSION");
    print div ({-class => 'username'}, 'Welcome to MAPS');
    print div (
      {-class => 'menu'},
      (a {-href => '/maps/doc/'},                  'What is MAPS?<br>'),
      (a {-href => '/maps/doc/SPAM.html'},         'What is SPAM?<br>'),
      (a {-href => '/maps/doc/Requirements.html'}, 'Requirements<br>'),
      (a {-href => '/maps/SignupForm.html'},       'Signup<br>'),
      (a {-href => '/maps/doc/Using.html'},        'Using MAPS<br>'),
      (a {-href => '/maps/bin/log.cgi'},           'Logs<br>'),
    );
  } else {
    print h2({-align => 'center'}, "MAPS $MAPS::VERSION");
    print div ({-class => 'username'}, 'Welcome ' . ucfirst $userid);

    print div (
      {-class => 'menu'},
      (a {-href => '/maps/'},                    'Home<br>'),
      (a {-href => '/maps/bin/stats.cgi'},       'Statistics<br>'),
      (a {-href => '/maps/bin/editprofile.cgi'}, 'Profile<br>'),
      (
        a {-href => '/maps/php/ListDomains.php'},
        'Top 20<br>'
      ),
      (a {-href => '/maps/php/list.php?type=white'}, 'White<br>'),
      (a {-href => '/maps/php/list.php?type=black'}, 'Black<br>'),
      (a {-href => '/maps/php/list.php?type=null'},  'Null<br>'),
      (a {-href => '/maps/bin/log.cgi'},             'Logs<br>'),

      (a {-href => '/maps/?logout=yes'}, 'Logout'),
    );

    displayquickstats ($userid);

    print start_div {-class => 'search', -style => 'padding-top: 5px;'};
    print start_form {
      -method => 'get',
      -action => '/maps/bin/search.cgi',
      -name   => 'search'
    };
    print
      qq|    <input type="text" class="searchfield" id="searchfield" name="str"
     size="20" maxlength="255" value="" placeholder="Search Sender/Subject"
     onfocus="this.placeholder = ''"
     onblur="this.placeholder = 'Search Sender/Subject';"
     style="padding-left: 5px;">|;
    print end_form;
    print end_div;

  }    # if

  print end_div;

  return;
}    # NavigationBar

1;
