/* Where you stand — every lot you have bid on.

   Built on my_positions(), which answers "am I winning" without naming anyone
   else or revealing what they bid. Your own maximum is shown here because it
   is yours; nobody else can read it, in this page or anywhere. */
(function () {
  'use strict';

  var API  = window.HLA_API;
  var AUTH = window.HLA_AUTH;
  var host = document.getElementById('posHost');
  var lotsByNo = {};
  var standing = null;   /* my_standing(): paid lots, walk-aways, fees due (0014) */
  var fees = [];         /* my_fees(): each fee and the lot it is for */
  var returns = {};      /* my_returns(), keyed by lot_no */
  function money2(c) { return '$' + (c / 100).toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 }); }

  function money(c) { return '$' + Math.round(c / 100).toLocaleString('en-US'); }
  function pad(n) { return n < 10 ? '0' + n : '' + n; }
  function left(ms) {
    if (ms <= 0) return 'closed';
    var s = Math.floor(ms / 1000), d = Math.floor(s / 86400); s -= d * 86400;
    var h = Math.floor(s / 3600); s -= h * 3600;
    var m = Math.floor(s / 60); s -= m * 60;
    return d > 0 ? d + 'd ' + pad(h) + 'h ' + pad(m) + 'm' : pad(h) + ':' + pad(m) + ':' + pad(s);
  }
  function esc(v) {
    return String(v == null ? '' : v).replace(/&/g, '&amp;').replace(/</g, '&lt;')
      .replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }

  /* What a winner owes, and by when. The deadline is the lot's own settle_by,
     not a number this page invents. */
  function settlementLine(l, owed, won) {
    if (!won) return '';
    if (l.settled_at)  return '<span class="pos__settle is-done">Collected</span>' + returnLine(l);
    if (l.declined_at) return '<span class="pos__settle is-back">Handed back &mdash; relisting</span>';
    if (l.forfeited_at) return '<span class="pos__settle is-back">Not collected &mdash; relisted</span>';
    if (!l.settle_by)  return '';
    var by = new Date(l.settle_by);
    var hrs = (by.getTime() - API.serverNow().getTime()) / 3600000;
    var when = by.toLocaleString('en-US', { weekday: 'long', month: 'short', day: 'numeric',
                                            hour: 'numeric', minute: '2-digit' });
    var t = API.totalCents(l.current_price_cents, false);
    return '<span class="pos__settle' + (hrs < 24 ? ' is-urgent' : '') + '">' +
             (hrs <= 0 ? 'Past the pickup window' : 'Pay and pick up by ' + when) +
           '</span>' +
           '<span class="pos__settle">' + money2(t.total) + ' with premium and tax</span>' +
           '<button type="button" class="linkbtn pos__decline" data-decline="' + l.lot_no + '">' +
             'I no longer want this' + '</button>';
  }

  /* A collected lot: where its seven-day return stands. my_returns() answers
     for the caller only; the return columns are not public on the lot. */
  function returnLine(l) {
    var r = returns[l.lot_no];
    if (!r) return '';
    if (r.returned_at)       return '<span class="pos__settle is-back">Returned and refunded</span>';
    if (r.return_refused_at) return '<span class="pos__settle is-back">Return not accepted</span>';
    if (r.return_requested_at) {
      return '<span class="pos__settle is-urgent">Return started &mdash; bring it to the dock</span>';
    }
    if (l.grade === 'd') return '<span class="pos__settle is-back">Final sale</span>';
    var by = new Date(r.return_by);
    if (by.getTime() <= API.serverNow().getTime()) return '';
    var when = by.toLocaleString('en-US', { weekday: 'long', month: 'short', day: 'numeric' });
    return '<span class="pos__settle">Returnable until ' + when + '</span>' +
           '<button type="button" class="linkbtn pos__decline" data-return="' + l.lot_no + '">' +
             'Return this</button>';
  }

  /* Paid lots and fees. The database counts; this page only reports. */
  function paintStanding() {
    var el = document.getElementById('posStanding');
    if (!el) return;
    if (!standing) { el.innerHTML = ''; return; }
    var st = standing;
    var open = fees.filter(function (f) { return !f.paid_at && !f.waived_at; });
    var html = '';
    if (st.suspended) {
      html += '<p class="standing is-suspended"><b>This paddle is suspended.</b> You can still pay ' +
        'for and collect lots you have won. Contact us to have bidding restored.</p>';
    }
    if (st.fees_due_cents > 0) {
      html += '<div class="standing is-suspended">' +
        '<p><b>' + money2(st.fees_due_cents) + ' in fees is due</b>, and this paddle cannot bid ' +
        'until it is paid. Contact us to settle it. <a href="terms.html#default">How fees work</a></p>' +
        '<ul class="standing__fees">' + open.map(function (f) {
          return '<li>' + money2(f.amount_cents) + ' &middot; ' +
            (f.kind === 'relist' ? 'not collected' : 'handed back') + ' &middot; ' +
            '<a href="lot.html?lot=' + f.lot_no + '">' + esc(f.title) + '</a></li>';
        }).join('') + '</ul></div>';
    } else if (!st.suspended) {
      html += '<p class="standing"><b>In good standing.</b> ' +
        st.paid_lots + (st.paid_lots === 1 ? ' lot' : ' lots') + ' paid for and collected' +
        (st.walked_lots ? ' &middot; ' + st.walked_lots + ' handed back or not collected' : '') +
        ' &middot; no fees due</p>';
    }
    el.innerHTML = html;
  }

  function loadStanding() {
    if (!API.myStanding) return;
    Promise.all([API.myStanding(), API.myFees(), API.myReturns()]).then(function (got) {
      var before = JSON.stringify([standing, fees, returns]);
      standing = got[0];
      fees = got[1] || [];
      returns = {};
      (got[2] || []).forEach(function (r) { returns[r.lot_no] = r; });
      paintStanding();
      if (JSON.stringify([standing, fees, returns]) !== before) render(true);
    });
  }

  function render(fromStanding) {
    var s = AUTH.session;

    if (!s.signedIn) {
      standing = null;
      paintStanding();
      host.innerHTML = '<p class="lots__empty">Sign in to see your lots. ' +
        '<button class="linkbtn" id="goIn">Sign in</button></p>';
      document.getElementById('goIn').addEventListener('click', function () {
        AUTH.open(function () { render(); });
      });
      return;
    }

    document.getElementById('paddleEyebrow').textContent = 'Paddle ' + s.paddle;

    /* Account controls. Without a way to change it, a reset leaves someone
       stuck with whatever password was set for them. */
    var acct = document.getElementById('posAccount');
    if (acct) {
      acct.innerHTML =
        '<p class="acct">Signed in as <b>' + esc(s.email || '') + '</b>' +
        ' &middot; <button class="linkbtn" id="acctPw">Change your password</button></p>';
      document.getElementById('acctPw').addEventListener('click', function () {
        AUTH.openPassword();
      });
    }
    if (!fromStanding) loadStanding();

    var rows = (s.positions || []).slice().sort(function (a, b) {
      /* losing first — those are the ones that need you */
      if (a.is_leading !== b.is_leading) return a.is_leading ? 1 : -1;
      return new Date(a.ends_at) - new Date(b.ends_at);
    });

    if (!rows.length) {
      host.innerHTML = '<p class="lots__empty">You have not bid on anything yet. ' +
        '<a href="index.html#lots">See the open lots</a>.</p>';
      return;
    }

    var losing = rows.filter(function (r) { return !r.is_leading; }).length;

    host.innerHTML =
      '<p class="pos__summary">' +
        rows.length + (rows.length === 1 ? ' lot' : ' lots') + ' in play. ' +
        (losing
          ? '<b class="pos__losing">' + losing + ' where you have been outbid.</b>'
          : 'You are holding every one of them.') +
      '</p>' +
      '<table class="pos">' +
        '<caption>Only you can see this. Your maximums never leave the server.</caption>' +
        '<thead><tr>' +
          '<th scope="col">Lot</th><th scope="col">Standing</th>' +
          '<th scope="col">Current</th><th scope="col">Your max</th>' +
          '<th scope="col">Closes</th>' +
        '</tr></thead><tbody>' +
        rows.map(function (r) {
          var l = lotsByNo[r.lot_no] || {};
          var ms = new Date(r.ends_at).getTime() - API.serverNow().getTime();
          var done = ms <= 0;
          var won  = done && r.is_leading && l.sold;
          /* settle_by, settled_at and declined_at are public columns on the
             lot; my_positions() says whether the lot is yours. */
          var owed = won && !l.settled_at && !l.declined_at && !l.forfeited_at;
          return '<tr class="' + (r.is_leading ? 'is-leading' : 'is-outbid') +
                   (owed ? ' is-owed' : '') + '">' +
            '<td><a href="lot.html?lot=' + r.lot_no + '">' +
              (l.title ? esc(l.title) : 'Lot ' + r.lot_no) + '</a>' +
              '<span class="pos__no">Lot ' + r.lot_no + '</span>' +
              settlementLine(l, owed, won) + '</td>' +
            '<td><span class="pos__flag">' +
              (l.settled_at ? 'Collected'
                : l.declined_at ? 'Handed back'
                : (won && l.forfeited_at) ? 'Not collected'
                : won ? 'Won'
                : done ? 'Lost'
                : r.is_leading ? 'Holding' : 'Outbid') +
              '</span></td>' +
            '<td class="pos__num">' + money(r.price_cents) + '</td>' +
            '<td class="pos__num">' + money(r.my_max_cents) + '</td>' +
            '<td class="pos__num" data-ends="' + esc(r.ends_at) + '">' + left(ms) + '</td>' +
          '</tr>';
        }).join('') +
      '</tbody></table>';
  }

  function tick() {
    var cells = document.querySelectorAll('[data-ends]');
    for (var i = 0; i < cells.length; i++) {
      cells[i].textContent = left(new Date(cells[i].dataset.ends).getTime() - API.serverNow().getTime());
    }
  }

  function reloadAll() {
    return API.lots()
      .then(function (rows) {
        rows.forEach(function (l) { lotsByNo[l.lot_no] = l; });
        return AUTH.refresh();
      })
      .then(function () { render(); });
  }

  document.addEventListener('click', function (e) {
    var r = e.target.closest('[data-return]');
    if (r) {
      var rNo = Number(r.dataset.return);
      var why = prompt('Return lot ' + rNo + '?\n\nTell us what is wrong with it, or why it is ' +
                       'coming back. Then bring the same piece to the pickup dock, in the ' +
                       'condition you collected it, for a full refund.');
      if (why === null) return;
      r.disabled = true;
      API.requestReturn(rNo, why)
        .then(reloadAll)
        .catch(function (err) { alert(err.message || 'That did not go through.'); r.disabled = false; });
      return;
    }

    var b = e.target.closest('[data-decline]');
    if (!b) return;
    var lotNo = Number(b.dataset.decline);
    var l = lotsByNo[lotNo] || {};
    var fee = API.relistFeeCents(l.current_price_cents || 0);
    if (!confirm('Hand lot ' + lotNo + ' back?\n\nIt goes straight back into the auction. A ' +
                 'cancellation fee of ' + money2(fee) + ' (' + API.relistFeeRate + '% of the hammer) ' +
                 'goes on your paddle, and you cannot bid until it is paid. This cannot be undone.')) return;
    b.disabled = true;
    API.declineLot(lotNo)
      .then(reloadAll)
      .catch(function (err) { alert(err.message || 'That did not go through.'); b.disabled = false; });
  });

  AUTH.bindPaddle();
  AUTH.onChange(render);

  API.init()
    .then(function (state) {
      state.lots.forEach(function (l) { lotsByNo[l.lot_no] = l; });
      if (API.canSignIn) return AUTH.refresh();
    })
    .then(function () {
      render();
      setInterval(tick, 1000);
      /* someone else bidding changes where you stand, so re-check */
      setInterval(function () { if (AUTH.session.signedIn) AUTH.refresh(); }, 15000);
      API.subscribe(function () { if (AUTH.session.signedIn) AUTH.refresh(); });
    })
    .catch(function (err) {
      host.innerHTML = '<p class="lots__empty">Could not load your lots. ' + esc(err.message || '') + '</p>';
    });
})();
