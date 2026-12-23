/* DropNet web: shared behaviour of the Web Portal and Temporary Share pages.
   Served at /_dropnet/dropnet.js. Presentation only; no API calls here. */
(function () {
  'use strict';

  var root = document.documentElement;
  var STORAGE_KEY = 'dropnet-theme';
  var darkQuery = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;

  function currentTheme() {
    var forced = root.getAttribute('data-theme');
    if (forced === 'light' || forced === 'dark') return forced;
    return darkQuery && darkQuery.matches ? 'dark' : 'light';
  }

  function syncThemeColor() {
    var color = getComputedStyle(root).getPropertyValue('--bg').trim();
    if (!color) return;
    document.querySelectorAll('meta[name="theme-color"]').forEach(function (meta) {
      meta.setAttribute('content', color);
    });
  }

  function applyTheme(theme) {
    root.setAttribute('data-theme', theme);
    try { localStorage.setItem(STORAGE_KEY, theme); } catch (_) {}
    syncThemeColor();
  }

  function toggleTheme(event) {
    var next = currentTheme() === 'dark' ? 'light' : 'dark';
    var reduce = window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches;
    if (!document.startViewTransition || reduce) {
      applyTheme(next);
      return;
    }
    var rect = event.currentTarget.getBoundingClientRect();
    var x = rect.left + rect.width / 2;
    var y = rect.top + rect.height / 2;
    var radius = Math.hypot(Math.max(x, innerWidth - x), Math.max(y, innerHeight - y));
    var transition = document.startViewTransition(function () { applyTheme(next); });
    transition.ready.then(function () {
      root.animate(
        { clipPath: ['circle(0px at ' + x + 'px ' + y + 'px)', 'circle(' + radius + 'px at ' + x + 'px ' + y + 'px)'] },
        { duration: 560, easing: 'cubic-bezier(0.3, 0, 0, 1)', pseudoElement: '::view-transition-new(root)' }
      );
    }).catch(function () {});
  }

  document.querySelectorAll('[data-theme-toggle]').forEach(function (button) {
    button.addEventListener('click', toggleTheme);
  });
  if (darkQuery && darkQuery.addEventListener) {
    darkQuery.addEventListener('change', syncThemeColor);
  }
  if (root.hasAttribute('data-theme')) syncThemeColor();

  // PIN show/hide.
  document.querySelectorAll('[data-pin-reveal]').forEach(function (button) {
    button.addEventListener('click', function () {
      var input = button.parentElement.querySelector('input');
      if (!input) return;
      var show = input.type === 'password';
      input.type = show ? 'text' : 'password';
      button.classList.toggle('is-on', show);
      button.setAttribute('aria-label', show ? 'Hide PIN' : 'Show PIN');
      input.focus();
    });
  });

  // Visual confirmation on direct download links.
  document.addEventListener('click', function (event) {
    var link = event.target.closest ? event.target.closest('[data-download]') : null;
    if (!link) return;
    link.classList.add('is-started');
    clearTimeout(link._dnTimer);
    link._dnTimer = setTimeout(function () { link.classList.remove('is-started'); }, 2600);
  });

  // One-click Download All for Temporary Share.
  document.addEventListener('click', function (event) {
    var btn = event.target.closest ? event.target.closest('[data-download-all]') : null;
    if (!btn || btn.disabled) return;
    var links = Array.prototype.slice.call(document.querySelectorAll('.dn-file-list a[data-download]'));
    if (!links.length) return;

    btn.disabled = true;
    btn.classList.add('is-busy');
    var labelEl = btn.querySelector('.dn-btn-label');
    var originalLabel = labelEl ? labelEl.textContent : 'Download All';
    var total = links.length;
    var index = 0;

    function triggerNext() {
      if (index >= total) {
        btn.disabled = false;
        btn.classList.remove('is-busy');
        if (labelEl) labelEl.textContent = originalLabel;
        toast('Started downloading ' + total + (total === 1 ? ' file' : ' files'), 'ok');
        return;
      }
      var link = links[index];
      var href = link.getAttribute('href');
      if (labelEl) {
        labelEl.textContent = 'Downloading ' + (index + 1) + '/' + total + '...';
      }
      if (href) {
        var anchor = document.createElement('a');
        anchor.href = href;
        anchor.setAttribute('download', '');
        anchor.style.display = 'none';
        document.body.appendChild(anchor);
        anchor.click();
        if (anchor.parentNode) anchor.parentNode.removeChild(anchor);
        link.classList.add('is-started');
        clearTimeout(link._dnTimer);
        link._dnTimer = setTimeout(function () { link.classList.remove('is-started'); }, 2600);
      }
      index += 1;
      setTimeout(triggerNext, 450);
    }

    triggerNext();
  });

  var ICONS = {
    ok: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="m8 12.5 3 3 5-6"/></svg>',
    error: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 7.5v5.5M12 16.5v.01"/></svg>',
    info: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 11v5.5M12 7.5v.01"/></svg>'
  };

  var hasCountdown = false;
  var countdownExpired = false;

  // Expiry countdowns: <dd data-countdown data-expires-at="ms" data-started-at="ms">.
  document.querySelectorAll('[data-countdown]').forEach(function (el) {
    hasCountdown = true;
    var expiresAt = Number(el.getAttribute('data-expires-at'));
    var startedAt = Number(el.getAttribute('data-started-at')) || Date.now();
    var bar = document.querySelector('[data-countdown-bar]');
    var holder = el.closest('div');
    function pad(n) { return String(n).padStart(2, '0'); }
    function tick() {
      var remaining = Math.max(0, Math.round((expiresAt - Date.now()) / 1000));
      var h = Math.floor(remaining / 3600);
      var m = Math.floor((remaining % 3600) / 60);
      var s = remaining % 60;
      el.textContent = remaining === 0 ? 'Expired' : (h > 0 ? h + ':' + pad(m) + ':' + pad(s) : m + ':' + pad(s));
      if (bar) {
        var total = Math.max(1, expiresAt - startedAt);
        bar.style.setProperty('--p', Math.max(0, Math.min(1, (expiresAt - Date.now()) / total)).toFixed(4));
      }
      if (remaining > 0) setTimeout(tick, 1000);
      else {
        countdownExpired = true;
        if (holder) holder.classList.add('dn-expired');
        showConnectionEnded('expired');
      }
    }
    tick();
  });

  // Instant disconnect / expiry popup shared across Web Portal, Temporary Share, and PIN Gate.
  var connectionPopupShown = false;
  var pageUnloading = false;
  var statusCheckInFlight = false;
  var statusConfirmTimer = null;
  var eventSource = null;

  window.addEventListener('beforeunload', function () {
    pageUnloading = true;
    if (statusConfirmTimer) { clearTimeout(statusConfirmTimer); statusConfirmTimer = null; }
  });
  window.addEventListener('pagehide', function () {
    pageUnloading = true;
    if (statusConfirmTimer) { clearTimeout(statusConfirmTimer); statusConfirmTimer = null; }
  });

  function inferDefaultReason() {
    return (hasCountdown && countdownExpired) ? 'expired' : 'closed';
  }

  function showConnectionEnded(reason) {
    if (pageUnloading || connectionPopupShown) return;
    connectionPopupShown = true;
    if (statusConfirmTimer) { clearTimeout(statusConfirmTimer); statusConfirmTimer = null; }
    if (eventSource) {
      try { eventSource.close(); } catch (_) {}
      eventSource = null;
    }

    var isExpired = reason === 'expired';
    var eyebrowText = isExpired ? 'Session ended' : 'Disconnected';
    var titleText = isExpired ? 'Connection expired' : 'Connection closed';
    var primaryText = isExpired ? 'The connection has expired.' : 'The connection has been closed.';
    var detailText = isExpired
      ? 'This link reached its time limit and is no longer active.'
      : 'The host ended this session. You can close this page or reload if a new session starts.';

    var existing = document.getElementById('dnConnectionOverlay');
    if (existing) existing.remove();

    var overlay = document.createElement('div');
    overlay.id = 'dnConnectionOverlay';
    overlay.className = 'dn-overlay dn-overlay--top';
    overlay.setAttribute('role', 'alertdialog');
    overlay.setAttribute('aria-modal', 'true');
    overlay.setAttribute('aria-labelledby', 'dnConnectionTitle');

    var dialog = document.createElement('div');
    dialog.className = 'dn-dialog';

    var head = document.createElement('div');
    head.className = 'dn-dialog-head';

    var icon = document.createElement('span');
    icon.className = 'dn-dialog-icon dn-dialog-icon--danger';
    icon.innerHTML = ICONS.error;

    var headCopy = document.createElement('div');
    var eyebrow = document.createElement('p');
    eyebrow.className = 'dn-eyebrow';
    eyebrow.style.marginBottom = '4px';
    eyebrow.textContent = eyebrowText;
    var title = document.createElement('h2');
    title.className = 'dn-title';
    title.id = 'dnConnectionTitle';
    title.textContent = titleText;
    headCopy.appendChild(eyebrow);
    headCopy.appendChild(title);

    head.appendChild(icon);
    head.appendChild(headCopy);

    var lead = document.createElement('p');
    lead.className = 'dn-lead';
    lead.style.marginBottom = '8px';
    lead.textContent = primaryText;

    var hint = document.createElement('p');
    hint.className = 'dn-muted';
    hint.textContent = detailText;

    var actions = document.createElement('div');
    actions.className = 'dn-actions';

    var dismissBtn = document.createElement('button');
    dismissBtn.type = 'button';
    dismissBtn.className = 'dn-btn dn-btn--outline';
    dismissBtn.textContent = 'Dismiss';
    dismissBtn.addEventListener('click', function () {
      overlay.remove();
    });

    var reloadBtn = document.createElement('button');
    reloadBtn.type = 'button';
    reloadBtn.className = 'dn-btn dn-btn--primary';
    reloadBtn.textContent = 'Reload page';
    reloadBtn.addEventListener('click', function () {
      location.reload();
    });

    actions.appendChild(dismissBtn);
    actions.appendChild(reloadBtn);

    dialog.appendChild(head);
    dialog.appendChild(lead);
    dialog.appendChild(hint);
    dialog.appendChild(actions);
    overlay.appendChild(dialog);
    document.body.appendChild(overlay);
    reloadBtn.focus();

    try {
      window.dispatchEvent(new CustomEvent('dropnet:connection-ended', { detail: { reason: isExpired ? 'expired' : 'closed' } }));
    } catch (_) {}
  }

  function probeConnectionStatus(confirmIfDown) {
    if (pageUnloading || connectionPopupShown || statusCheckInFlight) return;
    statusCheckInFlight = true;
    fetch('/_dropnet/status', { cache: 'no-store' })
      .then(function (res) {
        if (!res.ok) {
          showConnectionEnded(inferDefaultReason());
          return null;
        }
        return res.json();
      })
      .then(function (data) {
        if (data && data.active === false) {
          showConnectionEnded(data.reason === 'expired' ? 'expired' : 'closed');
        }
      })
      .catch(function () {
        if (pageUnloading || connectionPopupShown) return;
        if (!confirmIfDown) {
          showConnectionEnded(inferDefaultReason());
          return;
        }
        statusConfirmTimer = setTimeout(function () {
          statusConfirmTimer = null;
          probeConnectionStatus(false);
        }, 180);
      })
      .finally(function () {
        statusCheckInFlight = false;
      });
  }

  function startConnectionMonitor() {
    if (typeof EventSource === 'undefined') return;
    try {
      eventSource = new EventSource('/_dropnet/events');
    } catch (_) {
      eventSource = null;
      return;
    }
    eventSource.addEventListener('closed', function (event) {
      var reason = inferDefaultReason();
      try {
        var data = JSON.parse(event.data || '{}');
        if (data && (data.reason === 'expired' || data.reason === 'closed')) {
          reason = data.reason;
        }
      } catch (_) {}
      showConnectionEnded(reason);
    });
    eventSource.onerror = function () {
      if (pageUnloading || connectionPopupShown) return;
      probeConnectionStatus(true);
    };
  }

  startConnectionMonitor();

  // Toasts.
  function toast(message, tone) {
    var host = document.getElementById('dnToasts');
    if (!host) return;
    tone = ICONS[tone] ? tone : 'info';
    var item = document.createElement('div');
    item.className = 'dn-toast dn-toast--' + tone;
    item.innerHTML = ICONS[tone];
    var text = document.createElement('span');
    text.textContent = message;
    item.appendChild(text);
    host.appendChild(item);
    while (host.children.length > 3) host.removeChild(host.firstElementChild);
    setTimeout(function () {
      item.classList.add('is-leaving');
      setTimeout(function () { item.remove(); }, 320);
    }, tone === 'error' ? 5200 : 3400);
  }

  window.DropNet = { toast: toast, showConnectionEnded: showConnectionEnded, probeConnectionStatus: probeConnectionStatus };
})();
