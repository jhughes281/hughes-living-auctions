/* The office view.

   Answers the questions you actually have on a Sunday night: what closed, who
   won it, what do I collect, and what got no bids and needs relisting.

   Winner identities come from staff_lots(), which checks is_staff in the
   database and raises otherwise. This page cannot show what the server will
   not send, so a non-staff paddle sees a refusal rather than an empty table. */
(function () {
  'use strict';

  var API  = window.HLA_API;
  var AUTH = window.HLA_AUTH;
  var host = document.getElementById('staffHost');
  var sumHost = document.getElementById('staffSummary');

  function money(c) { return '$' + Math.round((c || 0) / 100).toLocaleString('en-US'); }
  function pad(n) { return n < 10 ? '0' + n : '' + n; }
  function left(ms) {
    if (ms <= 0) return 'closed';
    var s = Math.floor(ms / 1000), d = Math.floor(s / 86400); s -= d * 86400;
    var h = Math.floor(s / 3600); s -= h * 3600;
    var m = Math.floor(s / 60); s -= m * 60;
    return d > 0 ? d + 'd ' + pad(h) + 'h' : pad(h) + ':' + pad(m) + ':' + pad(s);
  }
  function esc(v) {
    return String(v == null ? '' : v).replace(/&/g, '&amp;').replace(/</g, '&lt;')
      .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  function summary(s) {
    if (!s) return '';
    var margin = s.hammer_total && s.retail_total
      ? Math.round((s.hammer_total / s.retail_total) * 100) : null;
    var cells = [
      ['Open now',        s.open_lots],
      ['Closing in 24h',  s.closing_24h],
      ['Awaiting pickup', s.awaiting_pickup],
      ['Due at counter',  money(s.due_total_cents)],
      ['Past window',     s.overdue],
      ['Closed unsold',   s.closed_unsold],
      ['Hammer total',    money(s.hammer_total)],
      ['Paddles issued',  s.bidders_total]
    ];
    return '<div class="office__stats">' + cells.map(function (c) {
      return '<div class="office__stat"><span class="k">' + c[0] + '</span>' +
             '<span class="v">' + c[1] + '</span></div>';
    }).join('') +
    (margin !== null
      ? '<div class="office__stat"><span class="k">Hammer vs retail</span>' +
        '<span class="v">' + margin + '%</span></div>'
      : '') +
    '</div>';
  }

  /* Where a won lot stands, and the one button that stops its clock. */
  function settleCell(r) {
    if (r.settled_at)  return '<span class="office__ok">collected</span>';
    if (r.forfeited_at) return '<span class="office__none">forfeited &middot; relisted</span>';
    if (r.declined_at) return '<span class="office__no-reserve">handed back &middot; relisting</span>';
    if (!r.settle_by)  return '<span class="office__none">&mdash;</span>';
    var by  = new Date(r.settle_by);
    var hrs = (by.getTime() - API.serverNow().getTime()) / 3600000;
    var when = by.toLocaleString('en-US', { weekday: 'short', month: 'short', day: 'numeric' });
    return '<span class="' + (hrs <= 0 ? 'office__no-reserve' : hrs < 24 ? 'office__soon' : '') + '">' +
             (hrs <= 0 ? 'past window' : 'by ' + when) + '</span>' +
           '<button type="button" class="linkbtn office__settle" data-settle="' + r.lot_no + '">' +
             'Mark collected</button>';
  }

  function table(title, rows, kind) {
    if (!rows.length) return '';
    var isWon = kind === 'won';
    return '' +
    '<section class="office__group">' +
      '<h2 class="office__h">' + title + ' <span>' + rows.length + '</span></h2>' +
      '<table class="office">' +
        '<thead><tr>' +
          '<th scope="col">Lot</th>' +
          (isWon ? '<th scope="col">Winner</th><th scope="col">Contact</th>' : '') +
          '<th scope="col">' + (isWon ? 'Hammer' : 'Bid') + '</th>' +
          '<th scope="col">' + (isWon ? 'Due at counter' : 'Bidders') + '</th>' +
          '<th scope="col">' + (isWon ? 'Settlement' : 'Closes') + '</th>' +
        '</tr></thead><tbody>' +
        rows.map(function (r) {
          var ms = new Date(r.ends_at).getTime() - API.serverNow().getTime();
          return '<tr>' +
            '<td><a href="lot.html?lot=' + r.lot_no + '">' + esc(r.title) + '</a>' +
              '<span class="office__no">Lot ' + r.lot_no + ' &middot; ' +
              esc(String(r.grade).toUpperCase()) +
              (r.pallet ? ' &middot; Pallet ' + esc(r.pallet) : '') + '</span></td>' +
            (isWon
              ? '<td>' + (r.winner_paddle
                  ? '<b>' + r.winner_paddle + '</b><span class="office__no">' +
                    esc(r.winner_name || '') + '</span>'
                  : '<span class="office__none">no bids</span>') + '</td>' +
                '<td>' + (r.winner_email
                  ? '<a href="mailto:' + esc(r.winner_email) + '">' + esc(r.winner_email) + '</a>'
                  : '&mdash;') + '</td>'
              : '') +
            '<td class="office__num">' + money(r.current_price_cents) +
              (r.retail_cents ? '<span class="office__no">retail ' + money(r.retail_cents) + '</span>' : '') +
            '</td>' +
            (isWon
              ? '<td class="office__num">' + money(r.due_cents) +
                  '<span class="office__no">' +
                    (r.protection ? 'inc. protection ' + money(r.protection_cents) + ' &middot; ' : '') +
                    'tax ' + money(r.tax_cents) + '</span></td>' +
                '<td>' + settleCell(r) + '</td>'
              : '<td class="office__num">' + r.bidder_count + '</td>' +
                '<td class="office__num" data-ends="' + esc(r.ends_at) + '">' + left(ms) + '</td>') +
          '</tr>';
        }).join('') +
      '</tbody></table>' +
    '</section>';
  }

  function money2(c) { return '$' + (c / 100).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 }); }
  function contact(r) {
    return (r.email ? '<a href="mailto:' + esc(r.email) + '">' + esc(r.email) + '</a>' : '&mdash;') +
           (r.phone ? '<span class="office__no">' + esc(r.phone) + '</span>' : '');
  }
  function day(iso) {
    return iso ? new Date(iso).toLocaleString('en-US', { month: 'short', day: 'numeric' }) : '';
  }

  /* Fees owed for lots handed back or not collected (0014). A paddle on this
     list cannot bid until its fee is marked paid or waived. */
  function feesTable(rows) {
    if (!rows || !rows.length) return '';
    return '' +
    '<section class="office__group">' +
      '<h2 class="office__h">Fees due <span>' + rows.length + '</span></h2>' +
      '<table class="office office--susp">' +
        '<thead><tr>' +
          '<th scope="col">Paddle</th><th scope="col">Contact</th>' +
          '<th scope="col">Lot</th><th scope="col">Fee</th><th scope="col"></th>' +
        '</tr></thead><tbody>' +
        rows.map(function (r) {
          return '<tr>' +
            '<td><b>' + r.paddle + '</b><span class="office__no">' + esc(r.display_name || '') + '</span></td>' +
            '<td>' + contact(r) + '</td>' +
            '<td><a href="lot.html?lot=' + r.lot_no + '">' + esc(r.title) + '</a>' +
              '<span class="office__no">Lot ' + r.lot_no + ' &middot; ' +
              (r.kind === 'relist' ? 'not collected' : 'handed back') + ' ' + day(r.created_at) + '</span></td>' +
            '<td class="office__num">' + money2(r.amount_cents) + '</td>' +
            '<td><button type="button" class="linkbtn office__settle" data-fee-paid="' + r.fee_id + '">Mark paid</button> ' +
                '<button type="button" class="linkbtn office__settle" data-fee-waive="' + r.fee_id + '">Waive</button></td>' +
          '</tr>';
        }).join('') +
      '</tbody></table>' +
    '</section>';
  }

  /* Returns the buyer has started and the office has not yet looked at. */
  function returnsTable(rows) {
    if (!rows || !rows.length) return '';
    return '' +
    '<section class="office__group">' +
      '<h2 class="office__h">Returns to check <span>' + rows.length + '</span></h2>' +
      '<table class="office office--susp">' +
        '<thead><tr>' +
          '<th scope="col">Lot</th><th scope="col">Buyer</th>' +
          '<th scope="col">Reason</th><th scope="col">Hammer</th><th scope="col"></th>' +
        '</tr></thead><tbody>' +
        rows.map(function (r) {
          return '<tr>' +
            '<td><a href="lot.html?lot=' + r.lot_no + '">' + esc(r.title) + '</a>' +
              '<span class="office__no">Lot ' + r.lot_no + ' &middot; collected ' + day(r.settled_at) + '</span></td>' +
            '<td><b>' + r.paddle + '</b><span class="office__no">' + esc(r.display_name || '') + '</span>' + contact(r) + '</td>' +
            '<td>' + esc(r.return_reason || '') +
              '<span class="office__no">asked ' + day(r.return_requested_at) + '</span></td>' +
            '<td class="office__num">' + money2(r.price_cents) + '</td>' +
            '<td><button type="button" class="linkbtn office__settle" data-return-accept="' + r.lot_no + '">Accept and refund</button> ' +
                '<button type="button" class="linkbtn office__settle" data-return-refuse="' + r.lot_no + '">Refuse</button></td>' +
          '</tr>';
        }).join('') +
      '</tbody></table>' +
    '</section>';
  }

  /* Suspended paddles, with the reason recorded and the record behind it.
     Since 0014 nobody is suspended automatically; the office does it by hand.
     Restoring lifts the block only: any fee they owe still has to be paid. */
  function suspendedTable(rows) {
    if (!rows || !rows.length) return '';
    return '' +
    '<section class="office__group">' +
      '<h2 class="office__h">Suspended paddles <span>' + rows.length + '</span></h2>' +
      '<table class="office office--susp">' +
        '<thead><tr>' +
          '<th scope="col">Paddle</th><th scope="col">Contact</th>' +
          '<th scope="col">Why</th><th scope="col">Record</th><th scope="col"></th>' +
        '</tr></thead><tbody>' +
        rows.map(function (r) {
          var when = r.suspended_at
            ? new Date(r.suspended_at).toLocaleString('en-US', { month: 'short', day: 'numeric' })
            : '';
          return '<tr>' +
            '<td><b>' + r.paddle + '</b><span class="office__no">' + esc(r.display_name || '') + '</span></td>' +
            '<td>' + (r.email
              ? '<a href="mailto:' + esc(r.email) + '">' + esc(r.email) + '</a>' : '&mdash;') + '</td>' +
            '<td>' + esc(r.suspended_reason || 'Suspended by hand') +
              '<span class="office__no">' + (when ? 'since ' + when : '') +
              (r.restored_before ? (when ? ' &middot; ' : '') + 'suspended before' : '') + '</span></td>' +
            '<td class="office__num">' + r.paid_lots + ' paid' +
              '<span class="office__no">' + r.walked_lots + ' walked away' +
              (r.fees_due_cents ? ' &middot; ' + money2(r.fees_due_cents) + ' due' : '') + '</span></td>' +
            '<td><button type="button" class="linkbtn office__settle" data-restore="' + r.paddle + '">' +
              'Restore bidding</button></td>' +
          '</tr>';
        }).join('') +
      '</tbody></table>' +
    '</section>';
  }

  function render(lots, sum, suspended, fees, returns) {
    document.getElementById('staffEyebrow').textContent =
      'Office · paddle ' + AUTH.session.paddle;
    sumHost.innerHTML = summary(sum);

    var now = API.serverNow().getTime();
    var closed  = lots.filter(function (l) { return l.status !== 'open'; });
    var won     = closed.filter(function (l) { return l.winner_paddle; });
    var unsold  = closed.filter(function (l) { return !l.winner_paddle && !l.relist_of_lot_no; });
    /* "To collect" has to mean still outstanding, or it fills up with finished
       business and stops being a work list. */
    var owed    = won.filter(function (l) {
      return l.sold && !l.settled_at && !l.declined_at && !l.forfeited_at;
    });
    var overdue = owed.filter(function (l) {
      return l.settle_by && new Date(l.settle_by).getTime() <= now;
    });
    var current = owed.filter(function (l) { return overdue.indexOf(l) === -1; });
    var done    = won.filter(function (l) { return owed.indexOf(l) === -1; });
    var soon    = lots.filter(function (l) {
      return l.status === 'open' && new Date(l.ends_at).getTime() - now < 24 * 3600e3;
    });
    var later   = lots.filter(function (l) {
      return l.status === 'open' && new Date(l.ends_at).getTime() - now >= 24 * 3600e3;
    });

    var html =
      returnsTable(returns) +
      feesTable(fees) +
      table('Past the window &mdash; relisting', overdue, 'won') +
      table('To collect', current, 'won') +
      table('Closing within a day', soon, 'open') +
      table('Open, later', later, 'open') +
      table('Closed with no bids &mdash; relist', unsold, 'won') +
      table('Settled and handed back', done, 'won') +
      suspendedTable(suspended);

    host.innerHTML = html || '<p class="lots__empty">Nothing listed yet.</p>';
  }

  function tick() {
    var cells = document.querySelectorAll('[data-ends]');
    for (var i = 0; i < cells.length; i++) {
      cells[i].textContent = left(new Date(cells[i].dataset.ends).getTime() - API.serverNow().getTime());
    }
  }

  function load() {
    if (!AUTH.session.signedIn) {
      sumHost.innerHTML = '';
      host.innerHTML = '<p class="lots__empty">Sign in with an office paddle. ' +
        '<button class="linkbtn" id="goIn">Sign in</button></p>';
      document.getElementById('goIn').addEventListener('click', function () { AUTH.open(load); });
      return;
    }
    Promise.all([API.staffLots(), API.staffSummary(),
                 /* A database without 0013 should cost this one table, not the
                    whole office view. */
                 API.staffSuspended
                   ? API.staffSuspended().catch(function (err) {
                       if (err.code === 'NOTSTAFF') throw err;
                       console.warn('suspended list unavailable (' + err.message + ')');
                       return [];
                     })
                   : [],
                 /* Likewise a database without 0014. */
                 API.staffFees
                   ? API.staffFees().catch(function (err) {
                       console.warn('fee list unavailable (' + err.message + ')'); return [];
                     })
                   : [],
                 API.staffReturns
                   ? API.staffReturns().catch(function (err) {
                       console.warn('returns queue unavailable (' + err.message + ')'); return [];
                     })
                   : []])
      .then(function (r) { render(r[0], r[1], r[2], r[3], r[4]); })
      .catch(function (err) {
        sumHost.innerHTML = '';
        host.innerHTML = err.code === 'NOTSTAFF'
          ? '<p class="lots__empty">Paddle ' + AUTH.session.paddle +
            ' does not have office access. Set <code>is_staff</code> on this ' +
            'bidder in the database to grant it.</p>'
          : '<p class="lots__empty">Could not load the office view. ' + esc(err.message || '') + '</p>';
      });
  }

  /* Fees and returns. Each asks first, because each is a record of money. */
  document.addEventListener('click', function (e) {
    var t = e.target.closest('[data-fee-paid],[data-fee-waive],[data-return-accept],[data-return-refuse]');
    if (!t) return;
    var d = t.dataset, run;
    if (d.feePaid) {
      if (!confirm('Mark this fee as paid?\n\nThe paddle can bid again once it owes nothing.')) return;
      run = API.closeFee(Number(d.feePaid), false);
    } else if (d.feeWaive) {
      if (!confirm('Waive this fee?\n\nIt is recorded as waived, not paid.')) return;
      run = API.closeFee(Number(d.feeWaive), true);
    } else if (d.returnAccept) {
      if (!confirm('Accept the return on lot ' + d.returnAccept + '?\n\nOnly after the piece is back ' +
                   'on the dock and checked against its tag. The refund itself is issued ' +
                   'separately, to the card the buyer paid with.')) return;
      run = API.resolveReturn(Number(d.returnAccept), true);
    } else {
      if (!confirm('Refuse the return on lot ' + d.returnRefuse + '?\n\nTell the buyer why.')) return;
      run = API.resolveReturn(Number(d.returnRefuse), false);
    }
    t.disabled = true;
    run.then(load).catch(function (err) { alert(err.message || 'That did not go through.'); t.disabled = false; });
  });

  document.addEventListener('click', function (e) {
    var b = e.target.closest('[data-restore]');
    if (!b) return;
    var paddle = Number(b.dataset.restore);
    if (!confirm('Restore bidding for paddle ' + paddle + '?\n\nAny fee they owe still has to be paid ' +
                 'before they can bid.')) return;
    b.disabled = true;
    API.restoreBidder(paddle)
      .then(load)
      .catch(function (err) { alert(err.message || 'That did not go through.'); b.disabled = false; });
  });

  document.addEventListener('click', function (e) {
    var b = e.target.closest('[data-settle]');
    if (!b) return;
    var lotNo = Number(b.dataset.settle);
    if (!confirm('Mark lot ' + lotNo + ' collected?\n\nThis stops its settlement clock so it ' +
                 'will not relist.')) return;
    b.disabled = true;
    API.settleLot(lotNo)
      .then(load)
      .catch(function (err) { alert(err.message || 'That did not go through.'); b.disabled = false; });
  });

  AUTH.bindPaddle();
  AUTH.onChange(load);

  API.init()
    .then(function () { if (API.canSignIn) return AUTH.refresh(); })
    .then(function () {
      load();
      setInterval(tick, 1000);
      setInterval(function () { if (AUTH.session.signedIn) load(); }, 30000);
      API.subscribe(function () { if (AUTH.session.signedIn) load(); });
    })
    .catch(function (err) {
      host.innerHTML = '<p class="lots__empty">' + esc(err.message || 'Could not start.') + '</p>';
    });
})();
